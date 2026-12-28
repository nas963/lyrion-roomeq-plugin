package JSON::XS;    # tests only: Lyrion ships JSON::XS, a plain Perl may not
use JSON::PP ();
sub new { return JSON::PP->new }
1;
