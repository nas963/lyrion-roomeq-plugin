package Plugins::RoomEQ::DSP;

# Keeps SqueezeDSP to the players that use a room correction.
#
# SqueezeDSP writes a conversion rule for every player ("flc flc * <mac>" through its own binary) and then
# deletes Lyrion's native rules ("flc flc * *" = play the file as it is, and the like), so every player,
# also one that never uses an EQ, plays through it, and DSD becomes PCM. Lyrion looks for a rule of the
# player first and the general one after it, per format, so a rule of the player always wins.
#
# Here SqueezeDSP's removeNativeConversion is replaced (in preinitPlugin, before SqueezeDSP's initPlugin
# runs it) with one that
#   - removes SqueezeDSP's rules of the players that do not use an EQ,
#   - removes the native rules of PCM formats like SqueezeDSP does, but gives every player without an EQ
#     its own copy of them, so for that player nothing changes,
#   - never lets DSD (dsf, dff) through SqueezeDSP: it stays native on every player, DSDPlayer's rules included.

use strict;
use warnings;

use JSON::XS ();
use Time::HiRes ();
use Slim::Utils::Timers;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

my $log   = logger('plugin.roomeq');
my $prefs = preferences('plugin.roomeq');

# inputs SqueezeDSP takes over (its own list), without DSD
my %PCM_IN = map { $_ => 1 } qw(aac aif alc alcx ape flc hls mov mp3 mp4 mp4x mpc ogg ogf ops spt wav wma wmal wmap wvp);

# DSD stays with Lyrion or DSDPlayer on every player: SqueezeDSP's DSD rules go through ffmpeg (Audio$OS has
# none), and they would take the place of DSDPlayer's rule of the same name
my %DSD = map { $_ => 1 } qw(dsf dff wvpx);

my %STASH;          # general native rules taken away: profile => [command, capabilities]
my $PATCHED = 0;

sub installed { return defined &Plugins::SqueezeDSP::Configuration::removeNativeConversion }

# players (ids) that play through SqueezeDSP
sub players { return { map { lc($_) => 1 } @{ $prefs->get('dspPlayers') || [] } } }

# preinitPlugin: SqueezeDSP's modules are loaded by now, its initPlugin has not run yet
sub preinit {
	return unless installed();
	no warnings 'redefine';
	*Plugins::SqueezeDSP::Configuration::removeNativeConversion = \&limit;
	$PATCHED = 1;
	$log->info('SqueezeDSP found: it is kept to the players with a room correction');
	return;
}

sub _split {
	my ($p) = @_;
	# a rule found twice gets "-<n>" after it
	return $p =~ /^([^-]+)-([^-]+)-([^-]+)-([^-]+?)(?:-\d+)?\z/ ? ($1, $2, $3, lc $4) : ();
}

sub _ours { return ($_[0] // '') =~ /\[SqueezeDSP\]/ }

sub limit {
	return unless $PATCHED;
	my $eq = players();
	my $ct = \%Slim::Player::TranscodingHelper::commandTable;
	my $cap = \%Slim::Player::TranscodingHelper::capabilities;
	my @clients = map { lc $_->id } Slim::Player::Client::clients();
	my ($gone, $copies) = (0, 0);

	for my $profile (keys %$ct) {
		my ($in, $out, $type, $id) = _split($profile) or next;
		my $cmd = $ct->{$profile};
		if (_ours($cmd)) {
			# SqueezeDSP's own rule: only for the players with an EQ, and never for DSD
			if ($id ne '*' && (!$eq->{$id} || $DSD{$in})) { delete $ct->{$profile}; delete $cap->{$profile}; $gone++ }
			next;
		}
		next unless $PCM_IN{$in};
		next unless $cmd eq '-' || $out eq 'flc' || $out eq 'mp3' || $out eq 'wav';
		next unless Slim::Player::TranscodingHelper::enabledFormat($profile);
		if ($id eq '*') {
			$STASH{$profile} = [ $cmd, $cap->{$profile} ];
			delete $ct->{$profile}; delete $cap->{$profile};
		} elsif ($eq->{$id}) {
			delete $ct->{$profile}; delete $cap->{$profile};
		}
	}

	# every player without an EQ gets the native rules back as its own. Lyrion looks for its "transcode" rules
	# (flac at a lower rate) only under the name for all players, where they would also take a corrected player
	# past SqueezeDSP; so they come as one more rule of the player ("...-1"), tried when the ones before do not do
	for my $profile (sort keys %STASH) {
		my ($in, $out, $type) = _split($profile) or next;
		my $cmd = $STASH{$profile}[0];
		$type = '*' if $type eq 'transcode';
		for my $id (@clients) {
			next if $eq->{$id};
			my ($mine, $n) = ("$in-$out-$type-$id", 0);
			my $slot = $mine;
			$slot = "$mine-" . ++$n while exists $ct->{$slot} && $ct->{$slot} ne $cmd;
			next if exists $ct->{$slot};
			$ct->{$slot} = $cmd;
			$cap->{$slot} = $STASH{$profile}[1] if $STASH{$profile}[1];
			$copies++;
		}
	}
	# AudioIn's live input (format "ain": raw 24-bit stereo PCM from audioin-tap) is not a file SqueezeDSP knows;
	# a player with a correction gets its own rule that puts the PCM through SqueezeDSP instead of flac
	my $ain = $ct->{'ain-flc-*-*'};
	if ($ain && $ain =~ /^(\[audioin-tap\]\s+\$URL\$)\s*\|/) {
		my $tap = $1;
		for my $id (keys %$eq) {
			$ct->{"ain-flc-*-$id"} = "$tap | [SqueezeDSP] --bitsin=24 --samplerate=\$SAMPLERATE\$ --channels=2 --formatin=PCM"
				. " --trackURL=\$URL\$ --Clientid=\"$id\" --bitsout=24 --formatout=FLC";
			$cap->{"ain-flc-*-$id"} = $cap->{'ain-flc-*-*'} if $cap->{'ain-flc-*-*'};
		}
	}
	$log->info(sprintf('SqueezeDSP limited to %d player(s): %d of its rules off, %d native rules kept per player',
		scalar keys %$eq, $gone, $copies));
	return;
}

# After Lyrion has started: SqueezeDSP's rules of the players with a correction are read again from its
# file (they are not always in the table after a restart), so the correction is on without a visit to the page.
sub started {
	return unless $PATCHED && @{ $prefs->get('dspPlayers') || [] };
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 15, sub { reload() });
	return;
}

# The players with an EQ changed: SqueezeDSP's rules come back from its file (Lyrion reads them again),
# and the rules other plugins set from code (DSDPlayer) are put back as they were.
sub reload {
	return unless $PATCHED;
	my $ct = \%Slim::Player::TranscodingHelper::commandTable;
	my $cap = \%Slim::Player::TranscodingHelper::capabilities;
	my %keep;
	for my $profile (keys %$ct) {
		my ($in, $out, $type, $id) = _split($profile) or next;
		next if $id eq '*' || _ours($ct->{$profile}) || exists $STASH{"$in-$out-$type-*"};
		$keep{$profile} = [ $ct->{$profile}, $cap->{$profile} ];
	}
	# Lyrion's loader does not clear the table: a rule already there would come back as a second copy
	# ("...-1"), so the table is emptied first and read again whole
	%$ct = ();
	%$cap = ();
	%STASH = ();
	Slim::Player::TranscodingHelper::loadConversionTables();
	for my $profile (keys %keep) {
		my ($in) = _split($profile);
		# a DSD rule of another plugin (DSDPlayer) wins over SqueezeDSP's rule of the same name
		next if exists $ct->{$profile} && !($DSD{$in} && _ours($ct->{$profile}));
		$ct->{$profile} = $keep{$profile}[0];
		$cap->{$profile} = $keep{$profile}[1] if $keep{$profile}[1];
	}
	limit();
	# limit() took SqueezeDSP's DSD rules out; DSDPlayer sets its own again (a rule of the same name was lost)
	if (defined &Plugins::DSDPlayer::Plugin::setupTranscoder) {
		for my $client (Slim::Player::Client::clients()) {
			eval { Plugins::DSDPlayer::Plugin::setupTranscoder($client); 1 } or $log->warn("DSDPlayer: $@");
		}
	}
	return;
}

# ---------- the correction of a player ----------
#
# SqueezeDSP's PEQ filters act on both channels alike, so a correction with its own filters per channel goes
# in as an FIR file: a stereo WAV with the impulse response of each channel's filters. SqueezeDSP keeps a
# resampled copy of an FIR named after the file, so every new correction gets a new file name.

sub _dirs {
	no warnings 'once';
	return ($Plugins::SqueezeDSP::Plugin::pluginImpulsesDataDir, $Plugins::SqueezeDSP::Plugin::pluginTempDataDir);
}

sub _clean_id { (my $c = lc $_[0]) =~ s/[^0-9a-z]+/_/g; return $c }

# our FIR files of a player, in the impulse folder and SqueezeDSP's temp folder
sub _remove_files {
	my ($id) = @_;
	my $pre = 'RoomEQ_' . _clean_id($id) . '_';
	for my $dir (grep { defined && -d } _dirs()) {
		opendir my $dh, $dir or next;
		unlink map { "$dir/$_" } grep { index($_, $pre) == 0 && /\.wav\z/ } readdir $dh;
		closedir $dh;
	}
	return;
}

sub _settings_file { return Plugins::SqueezeDSP::Utils::getPrefFile($_[0]) }

sub _load_settings {
	my ($client) = @_;
	my $s = -s _settings_file($client) ? Plugins::SqueezeDSP::Utils::LoadJSONFile(_settings_file($client)) : undef;
	$s = {} unless ref $s eq 'HASH';
	$s->{Client} = {} unless ref $s->{Client} eq 'HASH';
	$s->{ClientName} //= $client->name;
	$s->{Revision} //= 0;
	return $s;
}

# saveall writes the file and makes a playing track pick the new settings up
sub _save_settings {
	my ($client, $s) = @_;
	my $json = JSON::XS->new->utf8->canonical->encode($s);
	Slim::Control::Request::executeRequest($client, [ 'squeezedsp.saveall', "val:$json" ]);
	return;
}

sub _set_player {
	my ($id, $on) = @_;
	my %p = map { lc($_) => 1 } @{ $prefs->get('dspPlayers') || [] };
	if ($on) { $p{ lc $id } = 1 } else { delete $p{ lc $id } }
	$prefs->set('dspPlayers', [ sort keys %p ]);
	reload();
	return;
}

# apply($client, $wav_bytes, $preamp_db, $info) -> error or undef
sub apply {
	my ($client, $wav, $preamp, $info) = @_;
	return 'no_squeezedsp' unless $PATCHED;
	my ($imp) = _dirs();
	return 'no_squeezedsp' unless $imp && -d $imp;
	_remove_files($client->id);
	my $file = "$imp/RoomEQ_" . _clean_id($client->id) . '_' . time() . '.wav';
	open my $fh, '>:raw', $file or return 'write_failed';
	print $fh $wav;
	close $fh;
	my $s = _load_settings($client);
	my $c = $s->{Client};
	$c->{Bypass} = 0;
	$c->{FIRWavFile} = $file;
	$c->{FIRStrength} = 100;
	$c->{Filters} = [];     # the whole correction is in the FIR
	$c->{Preamp} = $preamp + 0;
	_save_settings($client, $s);
	my %applied = %{ $prefs->get('dspApplied') || {} };
	$applied{ lc $client->id } = { %{ $info || {} }, file => $file, time => time() };
	$prefs->set('dspApplied', \%applied);
	_set_player($client->id, 1);
	$log->info('correction applied to ' . $client->name . ": $file, preamp $preamp dB");
	return undef;
}

# off($client): the player plays natively again, SqueezeDSP's settings of it go back to bypass
sub off {
	my ($client) = @_;
	return 'no_squeezedsp' unless $PATCHED;
	my $s = _load_settings($client);
	if (($s->{Client}{FIRWavFile} // '') =~ m{/RoomEQ_[^/]*\.wav\z}) {
		$s->{Client}{FIRWavFile} = '-';
		$s->{Client}{Preamp} = 0;
	}
	$s->{Client}{Bypass} = 1;
	_save_settings($client, $s);
	_remove_files($client->id);
	my %applied = %{ $prefs->get('dspApplied') || {} };
	delete $applied{ lc $client->id };
	$prefs->set('dspApplied', \%applied);
	_set_player($client->id, 0);
	$log->info('correction off for ' . $client->name);
	return undef;
}

# The correction a sweep on this player plays through now: { time, target, room, left, right } or undef
# (no correction, or DSP switched off in SqueezeDSP's settings)
sub measured_with {
	my ($client) = @_;
	return undef unless $PATCHED && players()->{ lc $client->id };
	my $s = eval { _load_settings($client) };
	return undef if !$s || ($s->{Client}{Bypass} && $s->{Client}{Bypass} ne '0');
	my $a = ($prefs->get('dspApplied') || {})->{ lc $client->id } || {};
	return { map { defined $a->{$_} ? ($_ => $a->{$_}) : () } qw(time target room left right fmax boost) };
}

# For each connected player: the rule Lyrion would use first for a FLAC and a DSF file (the format of the
# same name first, prioritizeNative), as "native", "SqueezeDSP" or the command.
sub summary {
	my $ct = \%Slim::Player::TranscodingHelper::commandTable;
	my $eq = players();
	my $applied = $prefs->get('dspApplied') || {};
	my @out;
	for my $c (Slim::Player::Client::clients()) {
		my $id = lc $c->id;
		my %r = (id => $c->id, name => $c->name, eq => $eq->{$id} ? 1 : 0, %{ $applied->{$id} || {} });
		delete $r{file};
		# DSP switched off in SqueezeDSP's own settings: the player still goes through it, unprocessed
		if ($r{eq} && $PATCHED) {
			my $s = eval { _load_settings($c) };
			$r{paused} = $s && $s->{Client}{Bypass} && $s->{Client}{Bypass} ne '0' ? 1 : 0;
		}
		for my $in (qw(flc dsf ain)) {
			# the player's own format first (prioritizeNative), then its formats in order, as Lyrion goes
			my @f = $c->formats;
			my ($cmd) = grep { defined } map { $ct->{"$in-$_-*-$id"} // $ct->{"$in-$_-*-*"} } ((grep { $_ eq $in } @f), @f);
			$r{$in} = !defined $cmd ? "none" : $cmd eq q{-} ? "native" : _ours($cmd) ? "SqueezeDSP"
				: $cmd =~ /\[dsdplay\]/ ? "DSDPlayer" : $cmd =~ /^\[audioin-tap\]/ ? "direct" : $cmd =~ /^\[(\w+)\]/ ? $1 : substr($cmd, 0, 60);
		}
		# for a look at what Lyrion can choose from: the player's formats and the DSD rules it could use
		$r{formats} = join ' ', $c->formats;
		$r{dsd_rules} = join ' | ', map { "$_ = " . substr($ct->{$_}, 0, 50) }
			sort grep { /^(?:dsf|dff)-/ && (/-\*\z/ || /-\Q$id\E\z/) } keys %$ct;
		push @out, \%r;
	}
	my @rules = sort grep { _ours($ct->{$_}) } keys %$ct;
	return { installed => installed() ? 1 : 0, active => $PATCHED, dsp_rules => scalar @rules,
		dsp_rule_names => join(' ', @rules[0 .. ($#rules < 59 ? $#rules : 59)]), players => \@out };
}

1;
