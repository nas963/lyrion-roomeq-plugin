package Plugins::RoomEQ::Sweep;

# Test signal for room measurement: exponential sine sweep (Farina) in one channel of a stereo
# 24-bit WAV. Pure Perl, no LMS dependencies, so it can be tested on its own.
# The browser deconvolves the recording with exactly this file (it downloads it), so the formula
# does not have to be repeated in JS.

use strict;
use warnings;

use constant {
	RATE     => 48000,
	F1       => 20,
	F2       => 20000,
	SWEEP_S  => 8,
	PRE_S    => 0.5,
	POST_S   => 2,
	FADE_IN  => 0.05,    # s, half-Hann at the start (20 Hz)
	FADE_OUT => 0.01,    # s, half-Hann at the end (20 kHz)
};

use constant PI => 4 * atan2(1, 1);

# Length of the whole file in seconds.
sub file_seconds { PRE_S + SWEEP_S + POST_S }

# Samples of the sweep alone (floats, -amp..amp).
sub sweep_samples {
	my ($amp) = @_;
	my $n = int(SWEEP_S * RATE);
	my $L = log(F2 / F1);
	my $k = 2 * PI * F1 * SWEEP_S / $L;
	my $fi = int(FADE_IN * RATE);
	my $fo = int(FADE_OUT * RATE);
	my @s;
	$#s = $n - 1;
	for my $i (0 .. $n - 1) {
		my $t = $i / RATE;
		my $v = $amp * sin($k * (exp($t * $L / SWEEP_S) - 1));
		if ($i < $fi) { $v *= 0.5 * (1 - cos(PI * $i / $fi)) }
		elsif ($i >= $n - $fo) { $v *= 0.5 * (1 - cos(PI * ($n - 1 - $i) / $fo)) }
		$s[$i] = $v;
	}
	return \@s;
}

sub _wav_header {
	my ($frames, $channels) = @_;
	my $bytes = $frames * $channels * 3;
	return 'RIFF' . pack('V', 36 + $bytes) . 'WAVE'
		. 'fmt ' . pack('VvvVVvv', 16, 1, $channels, RATE, RATE * $channels * 3, $channels * 3, 24)
		. 'data' . pack('V', $bytes);
}

# channel: 'L' or 'R'; level: dBFS (negative). Returns the whole WAV as a byte string.
sub wav {
	my (%a) = @_;
	my $ch = ($a{channel} // 'L') eq 'R' ? 1 : 0;
	my $amp = 10 ** (($a{level} // -20) / 20);
	my $s = sweep_samples($amp);
	my $pre = int(PRE_S * RATE);
	my $post = int(POST_S * RATE);
	my $frames = $pre + @$s + $post;
	my $zero = "\0\0\0";
	my $silence = $zero x 2;
	my $out = _wav_header($frames, 2) . ($silence x $pre);
	my @buf;
	for my $v (@$s) {
		my $x = substr(pack('l<', int($v * 8388607 + ($v < 0 ? -0.5 : 0.5))), 0, 3);
		push @buf, $ch ? $zero . $x : $x . $zero;
	}
	$out .= join('', @buf) . ($silence x $post);
	return $out;
}

1;
