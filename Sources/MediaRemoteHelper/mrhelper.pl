use strict;
use warnings;
use DynaLoader;

my $lib = shift @ARGV;
die "usage: perl mrhelper.pl <libMRRead.bundle>\n" unless defined $lib && length $lib;
my $handle = DynaLoader::dl_load_file($lib, 0) or die "load failed: $lib\n";
my $sym = DynaLoader::dl_find_symbol($handle, "xs_run") or die "symbol not found\n";
DynaLoader::dl_install_xsub("main::run", $sym, $lib);
run();
