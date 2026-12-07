package Plugins::RoomEQ::Plugin;

# RoomEQ F1: plays a sweep on a player and records it with a measurement microphone on the server.
# All analysis is done by the web page (plugins/RoomEQ/index.html); here only play, record, store.
# CLI: roomeq status | measure channel:L|R level:<dB> label:<text> | delete id:<id> | device device:<hw>
#      | calset text:<cal file> | calget | stop

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use File::Spec::Functions qw(catdir catfile);
use JSON::PP ();
use MIME::Base64 ();
use POSIX ();
use Proc::Background;
use Time::HiRes ();

use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Player::Playlist;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::OSDetect;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::RoomEQ::Devices;
use Plugins::RoomEQ::Sweep;
use Plugins::RoomEQ::Web;

our $VERSION = '0.1.0';

use constant MARGIN_S  => 5;      # recording longer than the file: LMS start delay + room decay
use constant POLL_S    => 0.5;
use constant PLAY_WAIT => 0.6;    # s between starting arecord and starting playback

my $prefs = preferences('plugin.roomeq');
my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.roomeq',
	defaultLevel => 'INFO',
	description  => 'PLUGIN_ROOMEQ',
});

my %RUN = (state => 'idle');

sub getDisplayName { 'PLUGIN_ROOMEQ' }

sub data_dir {
	my $d = catdir(preferences('server')->get('cachedir'), 'RoomEQ');
	for my $x ($d, catdir($d, 'rec'), catdir($d, 'sweep')) { mkdir $x unless -d $x }
	return $d;
}

sub cal_file { catfile(Slim::Utils::OSDetect::dirsFor('prefs'), 'roomeq-cal.txt') }

sub rec_file { catfile(data_dir(), 'rec', "$_[0].wav") }

# Sweep file for channel L/R and attenuation (positive dB); made once.
sub sweep_file {
	my ($ch, $att) = @_;
	my $f = catfile(data_dir(), 'sweep', "$ch-$att.wav");
	return $f if -s $f;
	open my $fh, '>:raw', "$f.tmp" or return undef;
	print $fh Plugins::RoomEQ::Sweep::wav(channel => $ch, level => -$att);
	close $fh or return undef;
	rename "$f.tmp", $f or return undef;
	return $f;
}

sub _json { JSON::PP->new->utf8->canonical }

sub measurements {
	my $dir = catdir(data_dir(), 'rec');
	opendir my $dh, $dir or return [];
	my @m;
	for my $f (sort grep { /^\d{8}-\d{6}\.json\z/ } readdir $dh) {
		open my $fh, '<:raw', catfile($dir, $f) or next;
		local $/;
		my $m = eval { _json()->decode(<$fh>) };
		close $fh;
		push @m, $m if $m && -f rec_file($m->{id});
	}
	closedir $dh;
	return \@m;
}

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);
	$prefs->init({ device => '', level => 20, room => '', modes => 1 });

	my %cmd = (
		status => [ 0, 1, 1, \&_cli_status ],
		measure => [ 1, 0, 1, \&_cli_measure ],
		stop    => [ 0, 0, 1, \&_cli_stop ],
		delete  => [ 0, 0, 1, \&_cli_delete ],
		device  => [ 0, 0, 1, \&_cli_device ],
		room    => [ 0, 0, 1, \&_cli_room ],
		calset  => [ 0, 0, 1, \&_cli_calset ],
		calget  => [ 0, 1, 1, \&_cli_calget ],
	);
	Slim::Control::Request::addDispatch([ 'roomeq', $_ ], $cmd{$_}) for keys %cmd;
	Plugins::RoomEQ::Web->init(rec_file => \&rec_file, sweep_file => \&sweep_file);
	$log->info("RoomEQ $VERSION, data in " . data_dir());
	return;
}

sub shutdownPlugin {
	_finish('stopped') if $RUN{state} eq 'measuring';
	return;
}

sub _done {
	my ($request, $err, %extra) = @_;
	if ($err) { $request->addResult(error => $err) }
	else { $request->addResult(ok => 1) }
	$request->addResult($_ => $extra{$_}) for grep { defined $extra{$_} } sort keys %extra;
	$request->setStatusDone;
	return;
}

sub _param {
	my ($request, $name) = @_;
	my $v = $request->getParam($name);
	return defined $v && length $v ? $v : undef;
}

sub _cli_status {
	my ($request) = @_;
	my $devs = Plugins::RoomEQ::Devices::list();
	my $dev = Plugins::RoomEQ::Devices::pick($devs, $prefs->get('device'));
	my @players = map { { id => $_->id, name => $_->name } }
		sort { lc($a->name) cmp lc($b->name) } Slim::Player::Client::clients();
	_done($request, undef,
		state        => $RUN{state},
		measuring    => $RUN{id},
		channel      => $RUN{channel},
		elapsed      => $RUN{started} ? sprintf('%.1f', Time::HiRes::time() - $RUN{started}) : undef,
		total        => sprintf('%.1f', Plugins::RoomEQ::Sweep::file_seconds() + MARGIN_S),
		last         => $RUN{last},
		last_error   => $RUN{last_error},
		devices      => $devs,
		device       => $dev ? $dev->{device} : undef,
		level        => $prefs->get('level'),
		players      => \@players,
		measurements => measurements(),
		calibrated   => (-s cal_file()) ? 1 : 0,
		room         => $prefs->get('room'),
		modes        => $prefs->get('modes') ? 1 : 0,
		version      => $VERSION,
	);
}

sub _cli_device {
	my ($request) = @_;
	my $d = _param($request, 'device') // '';
	return _done($request, 'bad_device') unless $d eq '' || $d =~ /^hw:CARD=[\w-]+,DEV=\d+\z/;
	$prefs->set('device', $d);
	_done($request);
}

# Room size in meters "LxWxH" (length x width x height), each 1..50; empty clears it. modes:0|1 shows markers.
sub _cli_room {
	my ($request) = @_;
	my $dims = _param($request, 'dims');
	if (defined $dims) {
		$dims =~ tr/,/./;
		my @d = split /x/i, $dims;
		return _done($request, 'bad_room')
			unless $dims eq '-' || (@d == 3 && !grep { !/^\d+(?:\.\d+)?\z/ || $_ < 1 || $_ > 50 } @d);
		$prefs->set('room', $dims eq '-' ? '' : join('x', map { $_ + 0 } @d));
	}
	my $modes = _param($request, 'modes');
	$prefs->set('modes', $modes ? 1 : 0) if defined $modes;
	_done($request, undef, room => $prefs->get('room'));
}

sub _cli_measure {
	my ($request) = @_;
	my $client = $request->client or return _done($request, 'no_player');
	return _done($request, 'busy') if $RUN{state} eq 'measuring';
	my $ch = uc(_param($request, 'channel') // 'L');
	return _done($request, 'bad_channel') unless $ch =~ /^[LR]\z/;
	my $att = _param($request, 'level') // $prefs->get('level') // 20;
	$att = abs($att);
	return _done($request, 'bad_level') unless $att =~ /^\d+\z/ && $att >= 3 && $att <= 60;
	$prefs->set('level', $att);
	my $label = _param($request, 'label') // '';
	$label = substr($label, 0, 40);

	my $dev = Plugins::RoomEQ::Devices::pick(Plugins::RoomEQ::Devices::list(), $prefs->get('device'))
		or return _done($request, 'no_mic');
	my $sweep = sweep_file($ch, $att) or return _done($request, 'no_sweep');

	my $id = POSIX::strftime('%Y%m%d-%H%M%S', localtime);
	my $part = rec_file($id) . '.part';
	my $secs = POSIX::ceil(Plugins::RoomEQ::Sweep::file_seconds() + MARGIN_S);
	my @argv = ('arecord', '-q', '-D', $dev->{device}, '-f', 'S24_3LE', '-r', Plugins::RoomEQ::Sweep::RATE,
		'-c', Plugins::RoomEQ::Devices::channels_for($dev), '-d', $secs, $part);
	my $proc = eval { Proc::Background->new(@argv) };
	return _done($request, 'arecord_failed') unless $proc;
	$log->info("measure $id: " . $client->name . " $ch -$att dBFS, " . join(' ', @argv));

	my $url = Slim::Utils::Misc::fileURLFromPath($sweep);
	%RUN = (
		state => 'measuring', id => $id, channel => $ch, proc => $proc, part => $part,
		client => $client->id, url => $url, started => Time::HiRes::time(), secs => $secs,
		meta => {
			id => $id, time => time, player => $client->id, player_name => $client->name,
			channel => $ch, level => -$att, label => $label, device => $dev->{device},
			device_name => $dev->{name}, rate => Plugins::RoomEQ::Sweep::RATE + 0,
			channels => Plugins::RoomEQ::Devices::channels_for($dev) + 0,
			sweep => "$ch-$att", pre => Plugins::RoomEQ::Sweep::PRE_S, sweep_s => Plugins::RoomEQ::Sweep::SWEEP_S,
		},
		last => $RUN{last},
	);
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + PLAY_WAIT, sub {
		return unless $RUN{state} eq 'measuring' && $RUN{id} eq $id;
		return _finish('mic_failed') unless $proc->alive;
		$client->execute([ 'power', 1 ]) unless $client->power;
		$client->execute([ 'playlist', 'preview', "url:$url", 'title:RoomEQ sweep' ]);
		$RUN{playing} = 1;
	});
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + POLL_S, \&_poll);
	_done($request, undef, id => $id, seconds => $secs);
}

sub _poll {
	return unless $RUN{state} eq 'measuring';
	my $p = $RUN{proc};
	if ($p && $p->alive) {
		if (Time::HiRes::time() - $RUN{started} > $RUN{secs} + 10) {
			$p->die;
			return _finish('timeout');
		}
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + POLL_S, \&_poll);
		return;
	}
	_finish();
}

# Ends the measurement: stops the sweep, restores the queue, keeps the recording if it is complete.
sub _finish {
	my ($err) = @_;
	my $p = $RUN{proc};
	$p->die if $p && $p->alive;
	if ($RUN{playing} && (my $client = Slim::Player::Client::getClient($RUN{client}))) {
		my $cur = eval { Slim::Player::Playlist::url($client) } // '';
		$client->execute([ 'playlist', 'preview', 'cmd:stop' ]) if $cur eq $RUN{url};
	}
	my $part = $RUN{part};
	my $want = 44 + $RUN{secs} * Plugins::RoomEQ::Sweep::RATE * 3 * ($RUN{meta}{channels} || 2);
	if (!$err && !(-s $part && -s $part >= $want * 0.95)) { $err = 'short_recording' }
	if ($err) {
		unlink $part;
		$log->warn("measure $RUN{id}: $err");
		%RUN = (state => 'idle', last => $RUN{last}, last_error => $err);
		return;
	}
	my $id = $RUN{id};
	rename $part, rec_file($id);
	if (open my $fh, '>:raw', catfile(data_dir(), 'rec', "$id.json")) {
		print $fh _json()->encode($RUN{meta});
		close $fh;
	}
	$log->info("measure $id: done");
	%RUN = (state => 'idle', last => $id);
	return;
}

sub _cli_stop {
	my ($request) = @_;
	_finish('stopped') if $RUN{state} eq 'measuring';
	_done($request);
}

sub _cli_delete {
	my ($request) = @_;
	my @ids = grep { /^\d{8}-\d{6}\z/ } split /,/, (_param($request, 'id') // '');
	return _done($request, 'bad_id') unless @ids;
	for my $id (@ids) {
		unlink rec_file($id), catfile(data_dir(), 'rec', "$id.json");
	}
	_done($request, undef, deleted => scalar @ids);
}

# Calibration file in the miniDSP text format: an optional header line, then "freq dB [phase]" lines.
sub _cli_calset {
	my ($request) = @_;
	# b64: (the page) - LMS cuts a tagged value at the first line break; text: for one-line use (clear)
	my $b64 = _param($request, 'b64');
	my $text = defined $b64 ? MIME::Base64::decode_base64($b64) : (_param($request, 'text') // '');
	if ($text eq '') { unlink cal_file(); return _done($request) }
	my $n = grep { /^\s*\d+(?:\.\d+)?\s+[-+]?\d+(?:\.\d+)?/ } split /\r?\n/, $text;
	return _done($request, 'bad_cal') if $n < 10 || length($text) > 200_000;
	open my $fh, '>:raw', cal_file() or return _done($request, 'write_failed');
	print $fh $text;
	close $fh;
	_done($request, undef, points => $n);
}

sub _cli_calget {
	my ($request) = @_;
	my $text = '';
	if (open my $fh, '<:raw', cal_file()) { local $/; $text = <$fh>; close $fh }
	_done($request, undef, text => $text);
}

1;
