# perl -Itests/perl/stubs tests/perl/rules.t - which convert rules a player has, with and without a correction
use strict;
use warnings;
use FindBin;
use Test::More;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use TestEnv;

require "$FindBin::Bin/../../src/RoomEQ/DSP.pm";
Plugins::RoomEQ::DSP::preinit();
my $prefs = preferences('plugin.roomeq');

# the rules: a player without a correction keeps Lyrion's own, the one that lowers the rate included
{
	my ($ct, $cap) = (\%Slim::Player::TranscodingHelper::commandTable, \%Slim::Player::TranscodingHelper::capabilities);
	my ($eq, $no) = ('aa:bb:cc:dd:ee:11', 'aa:bb:cc:dd:ee:12');
	my @was = @clients;
	@clients = map { player($_) } $eq, $no;
	my $held = $prefs->get('dspPlayers');
	$prefs->set('dspPlayers', [$eq]);
	my $dsp = '[flac] | [SqueezeDSP]';
	%$ct = ('flc-flc-*-*' => '-', 'flc-flc-*-*-1' => '[flac] second', 'flc-flc-transcode-*' => '[flac] | [sox] rate', 'flc-mp3-*-*' => '[lame]',
		"flc-flc-*-$eq" => $dsp, "flc-flc-*-$no" => $dsp);
	%$cap = map { $_ => { F => 'noArgs', $ct->{$_} =~ /rate|lame|DSP/ ? (D => 'x') : () } } keys %$ct;

	# the search of TranscodingHelper::getConvertCommand2, for a player that takes flac and mp3
	my $find = sub {
		my ($id, @need) = @_;
		for my $out (qw(flc mp3)) {
			for my $base ("flc-$out-squeezelite-$id", "flc-$out-*-$id", "flc-$out-squeezelite-*", "flc-$out-*-*", $out eq 'flc' ? 'flc-flc-transcode-*' : ()) {
				for (my $n = 0; ; $n++) {
					my $k = $n ? "$base-$n" : $base;
					last unless exists $ct->{$k};
					return $ct->{$k} unless grep { !$cap->{$k}{$_} } @need;
				}
			}
		}
		return undef;
	};
	for my $round (1, 2) {
		Plugins::RoomEQ::DSP::limit();
		is $find->($no), '-', "no correction: the file as it is ($round)";
		is $find->($no, 'D'), '[flac] | [sox] rate', "above its rate: flac at a lower rate, not mp3 ($round)";
		is $find->($eq), $dsp, "a correction: SqueezeDSP ($round)";
		is $find->($eq, 'D'), $dsp, "also above its rate ($round)";
		is_deeply [ sort grep { /\Q$no\E/ } keys %$ct ], [ map { $_ } "flc-flc-*-$no", "flc-flc-*-$no-1", "flc-flc-*-$no-2", "flc-mp3-*-$no" ],
			"every rule once ($round)";
	}
	$prefs->set('dspPlayers', [$eq, $no]);
	Plugins::RoomEQ::DSP::limit();
	is_deeply [ grep { /\Q$no\E/ } keys %$ct ], [], 'a correction switched on: its native rules are gone';
	%$ct = %$cap = ();
	$prefs->set('dspPlayers', $held);
	@clients = @was;
}

done_testing;
