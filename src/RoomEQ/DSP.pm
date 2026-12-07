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
#   - never touches DSD (dsf, dff): it stays native on every player, DSDPlayer's rules included.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Prefs;

my $log   = logger('plugin.roomeq');
my $prefs = preferences('plugin.roomeq');

# inputs SqueezeDSP takes over (its own list), without DSD
my %PCM_IN = map { $_ => 1 } qw(aac aif alc alcx ape flc hls mov mp3 mp4 mp4x mpc ogg ogf ops spt wav wma wmal wmap wvp);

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
	return $p =~ /^([^-]+)-([^-]+)-([^-]+)-(.+)\z/ ? ($1, $2, $3, lc $4) : ();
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
			# SqueezeDSP's own rule: only for the players with an EQ
			if ($id ne '*' && !$eq->{$id}) { delete $ct->{$profile}; delete $cap->{$profile}; $gone++ }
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

	# every player without an EQ gets the native rules back as its own
	for my $profile (keys %STASH) {
		my ($in, $out, $type) = _split($profile) or next;
		for my $id (@clients) {
			next if $eq->{$id};
			my $mine = "$in-$out-$type-$id";
			next if exists $ct->{$mine};
			$ct->{$mine} = $STASH{$profile}[0];
			$cap->{$mine} = $STASH{$profile}[1] if $STASH{$profile}[1];
			$copies++;
		}
	}
	$log->info(sprintf('SqueezeDSP limited to %d player(s): %d of its rules off, %d native rules kept per player',
		scalar keys %$eq, $gone, $copies));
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
	Slim::Player::TranscodingHelper::loadConversionTables();
	for my $profile (keys %keep) {
		next if exists $ct->{$profile};
		$ct->{$profile} = $keep{$profile}[0];
		$cap->{$profile} = $keep{$profile}[1] if $keep{$profile}[1];
	}
	limit();
	return;
}

1;
