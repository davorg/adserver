use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestDatabase;
use Test::More;
use Plack::Util;
use Plack::Test;
use HTTP::Request::Common;

# Exercise the deployed PSGI stack, including its explicit static middleware.
chdir "$FindBin::Bin/../.." or die "Cannot enter repository root: $!";
my $app = Plack::Util::load_psgi('AdServer/bin/app.psgi');
my $test = Plack::Test->create($app);
my $schema = TestDatabase->schema;
my @before = map { $schema->resultset($_)->count } qw(Impression Click);
my $res = $test->request(GET '/robots.txt');
is($res->code, 200, 'robots.txt available through deployed middleware');
like($res->header('Content-Type'), qr{^text/plain(?:;|$)}, 'Plain-text response');
is($res->decoded_content, "User-agent: *\nDisallow: /\n", 'All crawlers asked to avoid all paths');
is_deeply([map { $schema->resultset($_)->count } qw(Impression Click)],
    \@before, 'Robots requests record no impressions or clicks');
is($test->request(GET '/javascripts/dashboard.js')->code, 200,
    'Existing static assets remain available');
done_testing;
