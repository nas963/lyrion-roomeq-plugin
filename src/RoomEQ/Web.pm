package Plugins::RoomEQ::Web;

# The measurement page and the WAV downloads it needs:
#   plugins/RoomEQ/index.html
#   plugins/RoomEQ/rec/<id>.wav       recording
#   plugins/RoomEQ/rec/<id>.s<v>.spec  its analysis (power spectrum) as the page made it, analysis version v
#   plugins/RoomEQ/sweep/<L|R>-<att>.wav   the test signal that was played

use strict;
use warnings;

use File::Basename ();
use File::Spec ();

use constant PAGE     => 'plugins/RoomEQ/index.html';
use constant REC_RE   => qr{^plugins/RoomEQ/rec/(\d{8}-\d{6})\.wav\z};
use constant SPEC_RE  => qr{^plugins/RoomEQ/rec/(\d{8}-\d{6})\.s(\d{1,3})\.spec\z};
use constant SWEEP_RE => qr{^plugins/RoomEQ/sweep/([LR])-(\d{1,2})\.wav\z};

my $DIR = File::Basename::dirname(__FILE__);

sub _stamp {
	my $m = 0;
	for my $f (qw(roomeq.js roomeq.css peq.js)) {
		my $t = (stat File::Spec->catfile($DIR, 'HTML', 'EN', 'plugins', 'RoomEQ', $f))[9];
		$m = $t if $t && $t > $m;
	}
	return $m;
}

sub init {
	my ($class, %a) = @_;
	require Slim::Web::HTTP;
	require Slim::Web::Pages;

	Slim::Web::Pages->addPageFunction(PAGE, sub {
		my ($client, $params) = @_;
		$params->{roomeqPlayer} = $client ? $client->id : '';
		$params->{roomeqStamp} = _stamp();
		return Slim::Web::HTTP::filltemplatefile(PAGE, $params);
	});
	my $path = sub { (my $p = $_[0] // '') =~ s{^/+}{}; $p };
	Slim::Web::Pages->addRawDownload(REC_RE, sub {
		my ($id) = $path->($_[0]) =~ REC_RE;
		my $f = $id ? $a{rec_file}->($id) : undef;
		return $f && -f $f ? $f : undef;
	}, 'audio/wav');
	Slim::Web::Pages->addRawDownload(SPEC_RE, sub {
		my ($id, $v) = $path->($_[0]) =~ SPEC_RE;
		my $f = $id ? $a{spec_file}->($id, $v) : undef;
		return $f && -f $f ? $f : undef;
	}, 'application/octet-stream');
	Slim::Web::Pages->addRawDownload(SWEEP_RE, sub {
		my ($ch, $att) = $path->($_[0]) =~ SWEEP_RE;
		return undef unless $ch && $att >= 3 && $att <= 60;
		return $a{sweep_file}->($ch, $att + 0);
	}, 'audio/wav');
	Slim::Web::Pages->addPageLinks('plugins', { PLUGIN_ROOMEQ => PAGE });
	return;
}

1;
