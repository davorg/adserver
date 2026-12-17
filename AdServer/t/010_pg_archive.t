use strict;
use warnings;
use Test::More;
use DBI;
use Digest::SHA qw();
use File::Temp qw(tempdir);
use JSON::PP;
use AdServer::Catalogue;
use AdServer::EventStore::Memory;
use AdServer::History;
use AdServer::Model;

plan skip_all => 'Set ADSERVER_TEST_POSTGRES to run the disposable PostgreSQL archive rehearsal'
    unless $ENV{ADSERVER_TEST_POSTGRES};

my $dir = tempdir(CLEANUP => 1);
my $started;
END {
    if ($started) {
        system('pg_ctl', '-D', "$dir/data", '-m', 'immediate', '-w', 'stop');
    }
}
sub capture {
    open my $fh, '-|', @_ or die "Run $_[0]: $!";
    my $output = do { local $/; <$fh> };
    return (close $fh, $output);
}
sub pg_connect {
    return DBI->connect('dbi:Pg:', $ENV{PGUSER}, '', { RaiseError => 1, PrintError => 0, pg_enable_utf8 => 1 });
}
sub write_lines {
    my ($path, @lines) = @_;
    open my $fh, '>:raw', $path or die "$path: $!";
    print {$fh} @lines;
    close $fh or die $!;
}
ok((capture('initdb', '-D', "$dir/data", '--no-locale', '--encoding=UTF8', '--auth=trust',
    '--username=adserver_fixture'))[0], 'initialize disposable PostgreSQL') or BAIL_OUT('initdb failed');
$started = (capture('pg_ctl', '-D', "$dir/data", '-l', "$dir/server.log", '-o',
    "-k $dir -c listen_addresses=''", '-w', 'start'))[0];
ok($started, 'start isolated PostgreSQL') or BAIL_OUT('pg_ctl failed');
local %ENV = %ENV;
delete @ENV{grep { /^PG/ } keys %ENV};
@ENV{qw(PGHOST PGUSER PGDATABASE PGSSLMODE)} = ($dir, 'adserver_fixture', 'postgres', 'disable');
ok((capture('psql', '-X', '-v', 'ON_ERROR_STOP=1', '-f', 'db/adserver.pg.sql'))[0], 'seed schema');
my $dbh = pg_connect();
$dbh->do("INSERT INTO client(id,code,name) VALUES (1,'client','Example')");
$dbh->do("INSERT INTO campaign(id,code,name,client_id,is_live) VALUES (1,'campaign','Example',1,0)");
$dbh->do("INSERT INTO ad(id,code,name,url,heading,body_text,hash,campaign_id) VALUES (1,'ad','Example','https://example.org/','Example','Example',repeat('a',32),1)");
$dbh->do(q{INSERT INTO impression(id,ad_id,referer,timestamp,token) VALUES
    (10,1,'https://legacy.example','2026-12-16 23:59:59',repeat('b',32))});
mkdir "$dir/failure" or die $!;
write_lines("$dir/failure/pg_dump", "#!/bin/sh\nexit 1\n");
chmod 0700, "$dir/failure/pg_dump" or die $!;
{
    local $ENV{PATH} = "$dir/failure:$ENV{PATH}";
    ok(!(capture('bin/archive-pg', '--output', "$dir/interrupted"))[0], 'interrupted export fails');
    ok(!-e "$dir/interrupted", 'interruption leaves no published partial archive');
}
ok((capture('bin/archive-pg', '--output', "$dir/initial"))[0], 'create initial snapshot');
# Simulate later commits that cannot be identified by a MAX(id) watermark.
$dbh->do(q{INSERT INTO impression(id,ad_id,referer,timestamp,token) VALUES
    (1,1,NULL,'2026-12-17 00:00:00',repeat('c',32)),
    (2,NULL,NULL,'2026-12-17 02:00:00',NULL)});
$dbh->do(q{INSERT INTO click(ad_id,referer,timestamp,impression_id) VALUES
    (1,'https://legacy.example','2026-12-17 01:00:00',10),
    (1,'https://legacy.example','2026-12-17 01:00:00',10)});
ok((capture('bin/archive-pg', '--output', "$dir/final", '--live-from', '2026-12-17'))[0], 'reconcile final snapshot');
my ($delta_ok, $delta) = capture('bin/reconcile-impression-lookups',
    "$dir/initial/impression-lookups.ndjson", "$dir/final/impression-lookups.ndjson");
ok($delta_ok, 'matches initial tokens to final snapshot');
is_deeply(decode_json($delta), ['c' x 32, 1, undef], 'preserves null and picks up a lower ID committed later');

my $summary = AdServer::History->read("$dir/final/history.json");
is_deeply($summary->{totals}, { 1 => { clicks => 2, impressions => 2 }, unassigned => { impressions => 1 } },
    'verified history preserves repeated clicks and unassigned history');
ok((capture('bin/archive-pg', '--summary-only', '--output', "$dir/summary", '--live-from', '2026-12-17'))[0],
    'cutover can capture a catalogue and history without downloading raw events');
is_deeply(AdServer::History->read("$dir/summary/history.json"), $summary, 'summary mode matches full archive history');
ok(!-e "$dir/summary/database.sql" && !-e "$dir/summary/impression-lookups.ndjson",
    'summary mode leaves raw data and token export behind');

ok((capture('createdb', 'restore_fixture'))[0], 'create isolated restore target');
local $ENV{PGDATABASE} = 'restore_fixture';
ok((capture('psql', '-X', '--single-transaction', '-v', 'ON_ERROR_STOP=1', '-f', "$dir/final/database.sql"))[0],
    'portable dump restores into standard PostgreSQL');
my $restore = pg_connect();
is($restore->selectrow_array('SELECT count(*) FROM click JOIN impression ON impression.id=click.impression_id'),
    2, 'restored clicks retain their links');

my $catalogue = "$dir/catalogue.sqlite";
AdServer::Catalogue::build("$dir/final/catalogue.json", $catalogue, 'db/catalogue.sql');
my $sql = AdServer::Model->new(schema => AdServer::Schema->connect('dbi:Pg:', $ENV{PGUSER}, '', { pg_enable_utf8 => 1 }));
my $split = AdServer::Model->new(schema => AdServer::Schema->open_catalogue($catalogue),
    history => $summary, event_store => AdServer::EventStore::Memory->new);
is_deeply($split->dashboard_stats, $sql->dashboard_stats, 'all-time dashboard parity including inactive ad');
for my $scope ('all', 'client:1', 'campaign:1', 'ad:1') {
    my %range = (from => '2026-12-16', to => '2026-12-18', scope => $scope);
    is_deeply($split->dashboard_graph(%range), $sql->dashboard_graph(%range), "daily graph parity for $scope");
}

# Advance the sequence like the production snapshot, which allocates these IDs.
$restore->do(q{SELECT setval('impression_id_seq', (SELECT max(id) FROM impression))});
my $events = "$dir/live.ndjson";
my @records = (
    { collection => 'impressions', event => { id => 'd'x32, ad_id => 1, timestamp => '2026-12-17T11:00:00Z',
        referer => 'https://new.example', ip_addr => '127.0.0.1' } },
    { collection => 'clicks', event => { id => '1'x32, ad_id => 1, timestamp => '2026-12-17T11:01:00Z',
        referer => 'https://legacy.example', impression_token => 'b'x32 } },
    { collection => 'clicks', event => { id => '2'x32, ad_id => 1, timestamp => '2026-12-17T11:02:00Z',
        referer => 'https://new.example', impression_token => 'd'x32 } },
    { counts => { impressions => 1, clicks => 2 }, project => 'demo-adserver', database => '(default)' },
);
write_lines($events, map { encode_json($_) . "\n" } @records);
for (1..2) {
    ok((capture('bin/replay-firestore-events', '--input', $events, '--confirm-target', 'restore_fixture'))[0],
        "replay Firestore events, attempt $_");
}
is($restore->selectrow_array('SELECT count(*) FROM impression'), 4, 'impressions remain idempotent across replay');
is($restore->selectrow_array('SELECT count(*) FROM click'), 4, 'distinct repeated clicks are preserved without replay duplicates');
is($restore->selectrow_array(q{SELECT count(*) FROM click JOIN impression ON impression.id=click.impression_id
    WHERE click.timestamp >= '2026-12-17 11:00:00'}), 2, 'new clicks link to both old and new tokens');

done_testing;
