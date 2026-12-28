package Slim::Control::Request;    # tests only
our $HANDLER;
sub executeRequest { return $HANDLER->(@_) }
sub addDispatch {}
1;
