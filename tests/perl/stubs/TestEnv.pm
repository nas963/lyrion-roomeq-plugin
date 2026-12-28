# tests only: a Lyrion with players and a SqueezeDSP that keeps its settings in temp folders
package TestEnv;
use strict;
use warnings;
use Exporter 'import';
use File::Temp qw(tempdir);
use JSON::PP ();
use Slim::Control::Request;

our @EXPORT = qw(player settings store gob @saved @clients $root);
our $root = tempdir(CLEANUP => 1);
our (@saved, @clients, %BY_ID);
mkdir "$root/$_" or die for qw(Settings Impulses Temp);

package FakeClient;
sub id { return $_[0]{id} }
sub name { return "player $_[0]{id}" }
sub formats { return qw(flc pcm) }
sub power { return 1 }
sub execute { push @{ $_[0]{executed} }, $_[1]; return $_[0]{on_execute} && $_[0]{on_execute}->($_[1]) }

package TestEnv;

sub player {
	my ($id) = @_;
	my $c = bless { id => $id, executed => [] }, 'FakeClient';
	push @clients, $c;
	return $BY_ID{$id} = $c;
}

{
	no warnings 'once';
	*Slim::Player::Client::clients = sub { return @clients };
	*Slim::Player::Client::getClient = sub { my ($id) = @_; return (grep { $_->{id} eq $id } @clients)[0] };
	*Slim::Player::Playlist::url = sub { return $_[0]{url} };
	*Slim::Player::TranscodingHelper::loadConversionTables = sub {};
	*Slim::Player::TranscodingHelper::enabledFormat = sub { return 1 };

	$Plugins::SqueezeDSP::Plugin::pluginImpulsesDataDir = "$root/Impulses";
	$Plugins::SqueezeDSP::Plugin::pluginTempDataDir = "$root/Temp";
	*Plugins::SqueezeDSP::Configuration::removeNativeConversion = sub {};
	*Plugins::SqueezeDSP::Utils::getPrefFile = sub {
		return "$root/Settings/" . join('_', split /:/, $_[0]->id) . '.settings.json';
	};
	*Plugins::SqueezeDSP::Utils::LoadJSONFile = sub {
		open my $fh, '<:raw', $_[0] or return undef;
		local $/;
		return JSON::PP->new->utf8->decode(<$fh>);
	};
	*Plugins::SqueezeDSP::Utils::SaveJSONFile = sub {
		my ($data, $file) = @_;
		open my $fh, '>:raw', $file or die "$file: $!";
		print $fh JSON::PP->new->utf8->canonical->encode($data);
		close $fh;
		return;
	};
}

# squeezedsp.saveall: writes the player's file; records whether the player was routed through SqueezeDSP by then
$Slim::Control::Request::HANDLER = sub {
	my ($client, $cmd) = @_;
	my ($json) = $cmd->[1] =~ /^val:(.*)\z/s;
	Plugins::SqueezeDSP::Utils::SaveJSONFile(JSON::PP->new->utf8->decode($json), Plugins::SqueezeDSP::Utils::getPrefFile($client));
	push @saved, { id => $client->id, routed => Plugins::RoomEQ::DSP::players()->{ lc $client->id } ? 1 : 0 };
	return;
};

# the Client part of a player's settings file, and writing one
sub settings {
	my $s = Plugins::SqueezeDSP::Utils::LoadJSONFile(Plugins::SqueezeDSP::Utils::getPrefFile($_[0]));
	return $s ? $s->{Client} : {};
}

sub store {
	my ($p, $client) = @_;
	Plugins::SqueezeDSP::Utils::SaveJSONFile({ Client => $client }, Plugins::SqueezeDSP::Utils::getPrefFile($p));
	return;
}

# the engine's cached filter of a player, made fresh
sub gob {
	my ($p) = @_;
	my $f = "$root/Temp/filter_" . join('_', split /:/, $p->id) . '_48000.gob';
	open my $fh, '>', $f or die "$f: $!";
	close $fh;
	return $f;
}

1;
