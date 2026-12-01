# Install the same application dependencies from the repository root.
use File::Basename qw(dirname);
use File::Spec;
my $file = File::Spec->rel2abs(File::Spec->catfile(dirname(__FILE__), 'AdServer', 'cpanfile'));
do $file or die "Cannot load $file: " . ($@ || $!);
