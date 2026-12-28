package Slim::Utils::Prefs;    # tests only: prefs in memory
my %NS;
sub import { no strict 'refs'; *{ caller() . '::preferences' } = \&preferences }
sub preferences { return $NS{ $_[0] } //= bless {}, __PACKAGE__ }
sub get { return $_[0]{ $_[1] } }
sub set { return $_[0]{ $_[1] } = $_[2] }
sub init { my ($s, $d) = @_; $s->{$_} //= $d->{$_} for keys %$d }
1;
