package Proc::Background;    # tests only
sub new { my ($class, @argv) = @_; return bless { argv => [@argv], alive => 1 }, $class }
sub alive { return $_[0]{alive} }
sub die { $_[0]{alive} = 0 }
1;
