package Slim::Utils::Log;    # tests only
sub import { no strict 'refs'; *{ caller() . '::logger' } = \&logger }
sub logger { return bless {}, __PACKAGE__ }
sub addLogCategory { return logger() }
sub info {}
sub warn {}
sub error {}
sub debug {}
1;
