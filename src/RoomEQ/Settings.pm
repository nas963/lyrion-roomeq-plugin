package Plugins::RoomEQ::Settings;

# The plugin's entry in Lyrion's plugin settings (like other plugins): it only leads to the Room EQ page,
# where everything is set.

use strict;
use warnings;
use base qw(Slim::Web::Settings);

sub name { return Slim::Web::HTTP::CSRF->protectName('PLUGIN_ROOMEQ') }
sub page { return Slim::Web::HTTP::CSRF->protectURI('plugins/RoomEQ/settings/basic.html') }

1;
