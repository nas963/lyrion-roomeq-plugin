package Plugins::RoomEQ::Devices;

# Capture devices from /proc/asound (Linux). Pure Perl; the root can be changed for tests.

use strict;
use warnings;

# Measurement microphones are preferred as the default device.
use constant MIC_RE => qr/umik|umm-|emm-|minidsp|dayton|measurement/i;

sub _slurp {
	my ($f) = @_;
	open my $fh, '<', $f or return undef;
	local $/;
	my $x = <$fh>;
	close $fh;
	return $x;
}

# Channel counts and rates of the capture side of a USB stream file.
sub parse_stream {
	my ($text) = @_;
	my (%ch, %rates, $in);
	for my $l (split /\n/, $text // '') {
		if ($l =~ /^(Playback|Capture):/) { $in = $1 eq 'Capture'; next }
		next unless $in;
		$ch{$1} = 1 if $l =~ /^\s+Channels:\s*(\d+)/;
		if ($l =~ /^\s+Rates:\s*(.+)/) { $rates{$_} = 1 for grep { /^\d+\z/ } split /[,\s]+/, $1 }
	}
	return { channels => [ sort { $a <=> $b } keys %ch ], rates => [ sort { $a <=> $b } keys %rates ] };
}

# [{ card, id, name, device ('hw:CARD=<id>,DEV=0'), channels, rates, mic }]
sub list {
	my (%a) = @_;
	my $root = $a{root} // '/proc/asound';
	my $cards = _slurp("$root/cards") // '';
	my @out;
	for my $l (split /\n/, $cards) {
		next unless $l =~ /^\s*(\d+)\s+\[(\S+)\s*\]:\s*(.*?)\s*$/;
		my ($n, $id, $desc) = ($1, $2, $3);
		$desc =~ s/^.*?\s-\s+//;    # "USB-Audio - Umik-1  Gain: 18dB" -> "Umik-1  Gain: 18dB"
		next unless -e "$root/card$n/pcm0c";
		my $st = parse_stream(_slurp("$root/card$n/stream0"));
		push @out, {
			card     => $n + 0,
			id       => $id,
			name     => $desc,
			device   => "hw:CARD=$id,DEV=0",
			channels => $st->{channels},
			rates    => $st->{rates},
			mic      => ($desc =~ MIC_RE || $id =~ MIC_RE) ? 1 : 0,
		};
	}
	return \@out;
}

# The device to use: the saved one if it is present, else the first microphone, else the first card.
sub pick {
	my ($list, $want) = @_;
	return undef unless $list && @$list;
	if ($want) {
		my ($d) = grep { $_->{device} eq $want } @$list;
		return $d if $d;
	}
	my ($mic) = grep { $_->{mic} } @$list;
	return $mic // $list->[0];
}

# Channel count for arecord: 1 if the device has it, else the smallest it has (UMIK-1: only 2).
sub channels_for {
	my ($d) = @_;
	my @c = @{ $d->{channels} || [] };
	return 2 unless @c;
	return 1 if grep { $_ == 1 } @c;
	return $c[0];
}

1;
