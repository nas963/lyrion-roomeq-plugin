package Plugins::RoomEQ::Plugin;

# RoomEQ F1: plays a sweep on a player and records it with a measurement microphone on the server.
# All analysis is done by the web page (plugins/RoomEQ/index.html); here only play, record, store.
# CLI: roomeq status | measure channel:L|R level:<dB> label:<text> | delete id:<id> | label id:<id> label:<text> | device device:<hw>
#      | calset text:<cal file> | calget | stop

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use File::Spec ();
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
use Plugins::RoomEQ::DSP;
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
my $HTTPS;    # Proc::Background of Bin/roomeq-https
my %PENDING;  # remote measurements waiting for the page to upload the recording: id => { meta, until }

my $PLUGIN_DIR = do {
	(my $f = File::Spec->rel2abs($INC{'Plugins/RoomEQ/Plugin.pm'} // __FILE__)) =~ s{/Plugin\.pm\z}{};
	$f;
};

# HTTPS front (Bin/roomeq-https): the page needs it for a browser or phone microphone.
sub _start_https {
	my $port = $prefs->get('httpsPort') // 0;
	return unless $port && $port =~ /^\d+\z/ && !main::ISWINDOWS;
	my $up = '127.0.0.1:' . (preferences('server')->get('httpport') || 9000);
	my @argv = ($^X, catfile($PLUGIN_DIR, 'Bin', 'roomeq-https'),
		'--port', $port, '--upstream', $up, '--dir', data_dir());
	$HTTPS = eval { Proc::Background->new(@argv) };
	$log->info($HTTPS ? "HTTPS front on port $port" : "HTTPS front did not start: $@");
	return;
}

sub getDisplayName { 'PLUGIN_ROOMEQ' }

sub data_dir {
	my $d = catdir(preferences('server')->get('cachedir'), 'RoomEQ');
	for my $x ($d, catdir($d, 'rec'), catdir($d, 'sweep')) { mkdir $x unless -d $x }
	return $d;
}

sub cal_file { catfile(Slim::Utils::OSDetect::dirsFor('prefs'), 'roomeq-cal.txt') }

sub rec_file { catfile(data_dir(), 'rec', "$_[0].wav") }
sub spec_file { catfile(data_dir(), 'rec', "$_[0].s" . ($_[1] + 0) . '.spec') }
# a measurement's files: the recording, its meta, its analyses
sub _rec_files { my ($id) = @_; return (rec_file($id), catfile(data_dir(), 'rec', "$id.json"), glob(catfile(data_dir(), 'rec', "$id.s*.spec"))) }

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

# All measurements, oldest first; ones made before rooms existed belong to the first room.
sub measurements {
	my $first = rooms()->[0]{id};
	my $dir = catdir(data_dir(), 'rec');
	opendir my $dh, $dir or return [];
	my @m;
	for my $f (sort grep { /^\d{8}-\d{6}\.json\z/ } readdir $dh) {
		open my $fh, '<:raw', catfile($dir, $f) or next;
		local $/;
		my $m = eval { _json()->decode(<$fh>) };
		close $fh;
		next unless $m && -f rec_file($m->{id});
		$m->{room} //= $first;
		push @m, $m;
	}
	closedir $dh;
	return \@m;
}

# before any initPlugin: SqueezeDSP (if installed) must not take over every player when it starts
sub preinitPlugin {
	$prefs->init({ dspPlayers => [], dspApplied => {} });
	Plugins::RoomEQ::DSP::preinit();
	return;
}

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);
	$prefs->init({ device => '', level => 20, room => '', modes => 1, rooms => [], currentRoom => '', httpsPort => 9443 });

	my %cmd = (
		status => [ 0, 1, 1, \&_cli_status ],
		measure => [ 1, 0, 1, \&_cli_measure ],
		stop    => [ 0, 0, 1, \&_cli_stop ],
		upload  => [ 0, 0, 1, \&_cli_upload ],
		delete  => [ 0, 0, 1, \&_cli_delete ],
		label   => [ 0, 0, 1, \&_cli_label ],
		device  => [ 0, 0, 1, \&_cli_device ],
		room    => [ 0, 0, 1, \&_cli_room ],
		corr    => [ 0, 0, 1, \&_cli_corr ],
		spec    => [ 0, 0, 1, \&_cli_spec ],
		preset  => [ 0, 0, 1, \&_cli_preset ],
		calset  => [ 0, 0, 1, \&_cli_calset ],
		calget  => [ 0, 1, 1, \&_cli_calget ],
		dsp     => [ 0, 1, 1, \&_cli_dsp ],
		dspapply => [ 1, 0, 1, \&_cli_dspapply ],
		dspoff  => [ 1, 0, 1, \&_cli_dspoff ],
	);
	Slim::Control::Request::addDispatch([ 'roomeq', $_ ], $cmd{$_}) for keys %cmd;
	Plugins::RoomEQ::DSP::started();
	Plugins::RoomEQ::Web->init(rec_file => \&rec_file, spec_file => \&spec_file, sweep_file => \&sweep_file);
	if (main::WEBUI) { require Plugins::RoomEQ::Settings; Plugins::RoomEQ::Settings->new }
	$log->info("RoomEQ $VERSION, data in " . data_dir());
	_start_https();
	return;
}

sub shutdownPlugin {
	_finish('stopped') if $RUN{state} eq 'measuring';
	$HTTPS->die if $HTTPS && $HTTPS->alive;
	undef $HTTPS;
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
		awaiting     => $RUN{awaiting},
		last_error   => $RUN{last_error},
		devices      => $devs,
		device       => $dev ? $dev->{device} : undef,
		level        => $prefs->get('level'),
		players      => \@players,
		measurements => measurements(),
		calibrated   => (-s cal_file()) ? 1 : 0,
		rooms        => rooms(),
		room         => current_room()->{id},
		modes        => $prefs->get('modes') ? 1 : 0,
		https_port   => ($HTTPS && $HTTPS->alive) ? $prefs->get('httpsPort') + 0 : undef,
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

# Rooms: [{ id ('r1', 'r2'...), name, dims ("LxWxH" in m or ''), player (last measured) }] + the current one.
# Every measurement belongs to the room that was current when it was made. Before rooms existed there was
# one global size ('room' pref); the first room takes it over, and old measurements belong to the first room.
sub rooms {
	my $list = $prefs->get('rooms');
	unless (ref $list eq 'ARRAY' && @$list) {
		$list = [ { id => 'r1', name => 'Room 1', dims => $prefs->get('room') // '', player => '' } ];
		$prefs->set('rooms', $list);
		$prefs->set('currentRoom', 'r1');
	}
	return $list;
}

sub current_room {
	my $list = rooms();
	my $id = $prefs->get('currentRoom') // '';
	my ($r) = grep { $_->{id} eq $id } @$list;
	return $r // $list->[0];
}

sub _save_rooms { $prefs->set('rooms', [ map { {%$_} } @{ $_[0] } ]) }

sub _dims_ok {
	my ($dims) = @_;
	$dims =~ tr/,/./;
	return '' if $dims eq '-';
	my @d = split /x/i, $dims;
	return undef unless @d == 3 && !grep { !/^\d+(?:\.\d+)?\z/ || $_ < 1 || $_ > 50 } @d;
	return join('x', map { $_ + 0 } @d);
}

# roomeq room [new:<name>] [select:<id>] [delete:<id>] [name:<text>] [dims:LxWxH|-] [modes:0|1]
# new/select/delete first, then name/dims change the (new) current room.
sub _cli_room {
	my ($request) = @_;
	my $list = rooms();
	my $find = sub { my ($id) = @_; (grep { $_->{id} eq ($id // '') } @$list)[0] };

	if (defined(my $name = _param($request, 'new'))) {
		my ($max) = sort { $b <=> $a } map { /^r(\d+)\z/ ? $1 : 0 } map { $_->{id} } @$list;
		my $r = { id => 'r' . (($max // 0) + 1), name => substr($name, 0, 40), dims => '', player => '' };
		push @$list, $r;
		_save_rooms($list);
		$prefs->set('currentRoom', $r->{id});
	}
	if (defined(my $id = _param($request, 'select'))) {
		return _done($request, 'no_room') unless $find->($id);
		$prefs->set('currentRoom', $id);
	}
	if (defined(my $id = _param($request, 'delete'))) {
		return _done($request, 'no_room') unless $find->($id);
		return _done($request, 'last_room') if @$list < 2;
		for my $m (@{ measurements() }) {
			next unless $m->{room} eq $id;
			unlink _rec_files($m->{id});
		}
		$list = [ grep { $_->{id} ne $id } @$list ];
		_save_rooms($list);
		$prefs->set('currentRoom', $list->[0]{id}) if ($prefs->get('currentRoom') // '') eq $id;
	}
	my $name = _param($request, 'name');
	my $dims = _param($request, 'dims');
	if (defined $name || defined $dims) {
		my $ok = defined $dims ? _dims_ok($dims) : undef;
		return _done($request, 'bad_room') if defined $dims && !defined $ok;
		my $cur_id = current_room()->{id};
		my $all = [ map { {%$_} } @{ rooms() } ];
		for my $r (grep { $_->{id} eq $cur_id } @$all) {
			$r->{name} = substr($name, 0, 40) if defined $name && length $name;
			$r->{dims} = $ok if defined $ok;
		}
		_save_rooms($all);
	}
	my $modes = _param($request, 'modes');
	$prefs->set('modes', $modes ? 1 : 0) if defined $modes;
	_done($request, undef, room => current_room()->{id});
}


# roomeq corr room:<id> b64:<base64 JSON> | clear:1 (forget them): the correction settings of a room (target, range, boost, filter count,
# filters edited by hand), kept with the room so every browser shows the same; t is the page's save time (ms)
sub _cli_corr {
	my ($request) = @_;
	my $id = _param($request, 'room') // '';
	if (_param($request, 'clear')) {
		_save_rooms([ map { my %r = %$_; delete $r{corr} if $r{id} eq $id; \%r } @{ rooms() } ]);
		return _done($request);
	}
	my $b64 = _param($request, 'b64') // '';
	return _done($request, 'bad_corr') if length($b64) > 100_000;
	my $c = _corr_clean($b64) or return _done($request, 'bad_corr');
	my $all = [ map { {%$_} } @{ rooms() } ];
	my ($r) = grep { $_->{id} eq $id } @$all;
	return _done($request, 'no_room') unless $r;
	$r->{corr} = $c;
	_save_rooms($all);
	_done($request);
}


# roomeq spec id:<id> v:<analysis version> b64:<data>: the page's analysis of a recording, kept so the next page
# (or another browser) loads it instead of analyzing the recording again
sub _cli_spec {
	my ($request) = @_;
	my $id = _param($request, 'id') // '';
	my $v = _param($request, 'v') // '';
	return _done($request, 'bad_spec') unless $id =~ /^\d{8}-\d{6}\z/ && -f rec_file($id) && $v =~ /^\d{1,3}\z/;
	my $data = MIME::Base64::decode_base64(_param($request, 'b64') // '');
	return _done($request, 'bad_spec') unless length($data) > 16 && length($data) < 2_000_000 && substr($data, 0, 4) eq 'RQS1';
	my $f = spec_file($id, $v);
	open my $fh, '>:raw', "$f.tmp" or return _done($request, 'write_failed');
	print $fh $data;
	close $fh;
	rename "$f.tmp", $f;
	_done($request);
}
# correction settings from the page (base64 JSON), only known fields and sane values; undef if unusable
sub _corr_clean {
	my ($b64) = @_;
	return undef if length($b64) > 100_000;
	my $o = eval { _json()->decode(MIME::Base64::decode_base64($b64)) };
	return undef unless ref $o eq 'HASH';
	my $num = sub { my ($v, $lo, $hi) = @_; defined $v && $v =~ /^-?\d+(?:\.\d+)?\z/ && $v >= $lo && $v <= $hi ? $v + 0 : undef };
	my %c = (
		target   => (($o->{target} // '') =~ /^[\w-]{1,32}\z/ ? $o->{target} : 'harman'),
		fmax     => $num->($o->{fmax}, 50, 20000) // 500,
		maxBoost => $num->($o->{maxBoost}, 0, 24) // 0,
		count    => $num->($o->{count}, 1, 32) // 8,
		t        => $num->($o->{t}, 0, 1e15) // 0,
		manual   => {},
	);
	my $man = ref $o->{manual} eq 'HASH' ? $o->{manual} : {};
	for my $ch (grep { exists $man->{$_} } qw(L R)) {
		my @f;
		for my $x (ref $man->{$ch} eq 'ARRAY' ? @{ $man->{$ch} } : ()) {
			next unless ref $x eq 'HASH';
			my ($f, $g, $q) = ($num->($x->{f}, 10, 30000), $num->($x->{g}, -40, 40), $num->($x->{q}, 0.05, 50));
			push @f, { f => $f, g => $g, q => $q } if defined $f && defined $g && defined $q;
			last if @f >= 32;
		}
		$c{manual}{$ch} = \@f;
	}
	return \%c;
}

# roomeq preset room:<id> save:<name> b64:<base64 JSON> | delete:<name>: named correction settings of a room
# (a room is one player in one place), e.g. "Harman", "Flat", "Night"; saving a name that exists replaces it
sub _cli_preset {
	my ($request) = @_;
	my $id = _param($request, 'room') // '';
	my $all = [ map { {%$_} } @{ rooms() } ];
	my ($r) = grep { $_->{id} eq $id } @$all;
	return _done($request, 'no_room') unless $r;
	my @list = grep { ref $_ eq 'HASH' } @{ ref $r->{presets} eq 'ARRAY' ? $r->{presets} : [] };
	if (defined(my $name = _param($request, 'save'))) {
		$name =~ s/^\s+|\s+\z//g;
		$name = substr($name, 0, 40);
		return _done($request, 'bad_name') unless length $name;
		my $c = _corr_clean(_param($request, 'b64') // '') or return _done($request, 'bad_corr');
		delete $c->{t};
		my $new = !grep { $_->{name} eq $name } @list;
		return _done($request, 'too_many') if $new && @list >= 20;
		@list = $new ? (@list, { name => $name, corr => $c }) : map { $_->{name} eq $name ? { name => $name, corr => $c } : $_ } @list;
	} elsif (defined(my $del = _param($request, 'delete'))) {
		@list = grep { $_->{name} ne $del } @list;
	}
	$r->{presets} = \@list;
	_save_rooms($all);
	_done($request);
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

	# remote:1 - the page records with its own microphone (phone, laptop) and uploads it; the server only plays
	my $remote = _param($request, 'remote') ? 1 : 0;
	my $dev;
	if ($remote) {
		my $mic = substr(_param($request, 'mic') // 'browser microphone', 0, 80);
		$dev = { device => 'browser', name => $mic };
	}
	else {
		$dev = Plugins::RoomEQ::Devices::pick(Plugins::RoomEQ::Devices::list(), $prefs->get('device'))
			or return _done($request, 'no_mic');
	}
	my $sweep = sweep_file($ch, $att) or return _done($request, 'no_sweep');

	my $id = POSIX::strftime('%Y%m%d-%H%M%S', localtime);
	my $part = rec_file($id) . '.part';
	my $secs = POSIX::ceil(Plugins::RoomEQ::Sweep::file_seconds() + MARGIN_S);
	my $proc;
	if ($remote) {
		$log->info("measure $id: " . $client->name . " $ch -$att dBFS, recorded by the page ($dev->{name})");
	}
	else {
		my @argv = ('arecord', '-q', '-D', $dev->{device}, '-f', 'S24_3LE', '-r', Plugins::RoomEQ::Sweep::RATE,
			'-c', Plugins::RoomEQ::Devices::channels_for($dev), '-d', $secs, $part);
		$proc = eval { Proc::Background->new(@argv) };
		return _done($request, 'arecord_failed') unless $proc;
		$log->info("measure $id: " . $client->name . " $ch -$att dBFS, " . join(' ', @argv));
	}

	# the room remembers the player it was measured with (the page picks it when the room is chosen)
	my $room_id = current_room()->{id};
	_save_rooms([ map { $_->{id} eq $room_id ? { %$_, player => $client->id } : {%$_} } @{ rooms() } ]);

	my $url = Slim::Utils::Misc::fileURLFromPath($sweep);
	%RUN = (
		state => 'measuring', id => $id, channel => $ch, proc => $proc, part => $part, remote => $remote,
		client => $client->id, url => $url, started => Time::HiRes::time(), secs => $secs,
		meta => {
			id => $id, time => time, player => $client->id, player_name => $client->name,
			channel => $ch, level => -$att, label => $label, device => $dev->{device}, room => $room_id,
			device_name => $dev->{name}, rate => Plugins::RoomEQ::Sweep::RATE + 0,
			channels => $remote ? 1 : Plugins::RoomEQ::Devices::channels_for($dev) + 0,
			sweep => "$ch-$att", pre => Plugins::RoomEQ::Sweep::PRE_S, sweep_s => Plugins::RoomEQ::Sweep::SWEEP_S,
			# the sweep plays through the player's correction, if it has one: such a measurement checks the
			# correction and is not used to fit one
			(map { (eq => $_) } grep { defined } Plugins::RoomEQ::DSP::measured_with($client)),
		},
		last => $RUN{last},
	);
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + PLAY_WAIT, sub {
		return unless $RUN{state} eq 'measuring' && $RUN{id} eq $id;
		return _finish('mic_failed') unless $remote || $proc->alive;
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
	# remote: nothing to wait for but the sweep and the room decay
	if ($RUN{remote} ? Time::HiRes::time() - $RUN{started} < $RUN{secs} : $p && $p->alive) {
		if ($p && Time::HiRes::time() - $RUN{started} > $RUN{secs} + 10) {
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
	if ($RUN{remote} && !$err) {
		# the page uploads the recording now (roomeq upload); kept for a while
		my $id = $RUN{id};
		$PENDING{$id} = { meta => $RUN{meta}, until => time + 600 };
		delete $PENDING{$_} for grep { $PENDING{$_}{until} < time } keys %PENDING;
		$log->info("measure $id: sweep done, waiting for the upload");
		%RUN = (state => 'idle', last => $RUN{last}, awaiting => $id);
		return;
	}
	my $part = $RUN{part};
	my $want = 44 + $RUN{secs} * Plugins::RoomEQ::Sweep::RATE * 3 * ($RUN{meta}{channels} || 2);
	if (!$err && !(-s $part && -s $part >= $want * 0.95)) { $err = 'short_recording' }
	if ($err) {
		unlink $part if $part;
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

# roomeq upload id:<id> b64:<WAV> - the recording of a remote:1 measurement (mono WAV from the page)
sub _cli_upload {
	my ($request) = @_;
	my $id = _param($request, 'id') // '';
	my $p = $PENDING{$id} or return _done($request, 'no_pending');
	my $wav = MIME::Base64::decode_base64(_param($request, 'b64') // '');
	return _done($request, 'bad_wav') unless length($wav) > 48000 && substr($wav, 0, 4) eq 'RIFF' && substr($wav, 8, 4) eq 'WAVE';
	open my $fh, '>:raw', rec_file($id) or return _done($request, 'write_failed');
	print $fh $wav;
	close $fh;
	my $meta = { %{ $p->{meta} } };
	my $peak = _param($request, 'peak');
	$meta->{peak} = $peak + 0 if defined $peak && $peak =~ /^-?\d+(?:\.\d+)?\z/;
	if (open my $jf, '>:raw', catfile(data_dir(), 'rec', "$id.json")) {
		print $jf _json()->encode($meta);
		close $jf;
	}
	delete $PENDING{$id};
	$RUN{last} = $id if $RUN{state} eq 'idle';
	$log->info("measure $id: uploaded " . length($wav) . ' bytes');
	_done($request, undef, id => $id);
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
		unlink _rec_files($id);
	}
	_done($request, undef, deleted => scalar @ids);
}

# roomeq label id:<id> label:<text> - the position name of a measurement, changed afterwards
sub _cli_label {
	my ($request) = @_;
	my $id = _param($request, 'id') // '';
	return _done($request, 'bad_id') unless $id =~ /^\d{8}-\d{6}\z/;
	my $file = catfile(data_dir(), 'rec', "$id.json");
	open my $in, '<:raw', $file or return _done($request, 'not_found');
	my $m = do { local $/; eval { _json()->decode(<$in>) } };
	close $in;
	return _done($request, 'not_found') unless $m;
	(my $label = _param($request, 'label') // '') =~ s/^\s+|\s+$//g;
	$m->{label} = substr($label, 0, 40);
	open my $out, '>:raw', "$file.tmp" or return _done($request, 'write_failed');
	print $out _json()->encode($m);
	close $out;
	rename "$file.tmp", $file or return _done($request, 'write_failed');
	_done($request, undef, label => $m->{label});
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

# roomeq dsp: is SqueezeDSP there, and for each player what a FLAC and a DSF file play through
sub _cli_dsp {
	my ($request) = @_;
	my $s = Plugins::RoomEQ::DSP::summary();
	_done($request, undef, %$s);
}

# <player> roomeq dspapply wav:<base64 stereo WAV> preamp:<dB> info:<base64 JSON>
sub _cli_dspapply {
	my ($request) = @_;
	my $client = $request->client or return _done($request, 'no_player');
	my $wav = MIME::Base64::decode_base64(_param($request, 'wav') // '');
	return _done($request, 'bad_wav') unless length($wav) > 1000 && substr($wav, 0, 4) eq 'RIFF' && substr($wav, 8, 4) eq 'WAVE';
	my $pre = _param($request, 'preamp') // 0;
	return _done($request, 'bad_preamp') unless $pre =~ /^-?\d+(?:\.\d+)?\z/ && $pre <= 0 && $pre >= -24;
	my $info = eval { _json()->decode(MIME::Base64::decode_base64(_param($request, 'info') // '')) };
	$info = {} unless ref $info eq 'HASH';
	my $err = Plugins::RoomEQ::DSP::apply($client, $wav, $pre, $info);
	_done($request, $err);
}

# <player> roomeq dspoff
sub _cli_dspoff {
	my ($request) = @_;
	my $client = $request->client or return _done($request, 'no_player');
	_done($request, Plugins::RoomEQ::DSP::off($client));
}

sub _cli_calget {
	my ($request) = @_;
	my $text = '';
	if (open my $fh, '<:raw', cal_file()) { local $/; $text = <$fh>; close $fh }
	_done($request, undef, text => $text);
}

1;
