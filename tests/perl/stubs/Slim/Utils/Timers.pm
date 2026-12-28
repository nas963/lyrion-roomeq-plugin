package Slim::Utils::Timers;    # tests only: timers are kept, a test runs them
our @QUEUE;
sub setTimer { push @QUEUE, $_[2]; return }
1;
