use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use HTTP::Request::Common qw(GET);
use JSON::PP;
use Plack::Test;
use Plack::Util;
use POSIX qw(strftime);
use AdServer::Catalogue;
use AdServer::EventStore::Memory;
use AdServer::Model;

my $dir = tempdir(CLEANUP => 1);
my $source = "$dir/catalogue.json";
my $catalogue = "$dir/catalogue.sqlite";
my $today = strftime('%Y-%m-%d', gmtime);
my $fixture = {
    version => 1,
    client => [
        { id => 1, code => 'publisher', name => 'Publishér', is_live => 1 },
        { id => 2, code => 'off', name => 'Disabled', is_live => 0 },
    ],
    campaign => [
        { id => 1, client_id => 1, code => 'main', name => 'Main', is_live => 1 },
        { id => 2, client_id => 2, code => 'main', name => 'Disabled parent', is_live => 1 },
    ],
    ad => [
        map {
            {
                id => $_, code => "ad$_", campaign_id => $_ == 3 ? 2 : 1,
                name => "Ad $_", url => 'https://advert.example/?existing=yes#fragment',
                heading => 'Café', body_text => 'Crème & company', hash => "$_" x 32,
                is_live => $_ == 4 ? 0 : 1,
            }
        } 1 .. 4
    ],
};
sub json_file {
    my ($path, $content) = @_;
    open my $fh, '>:raw', $path or die $!;
    print {$fh} encode_json($content);
    close $fh or die $!;
}
sub checksum {
    open my $fh, '<:raw', $catalogue or die $!;
    local $/;
    return sha256_hex(<$fh>);
}
json_file($source, $fixture);
AdServer::Catalogue::build($source, $catalogue, 'db/catalogue.sql');
my $digest = checksum();
my $db = AdServer::Schema->open_catalogue($catalogue)->storage->dbh;
$db->{PrintError} = 0;
ok(!eval { $db->do('UPDATE ad SET name = name'); 1 }, 'SQLite open flags reject writes');
is_deeply($db->selectcol_arrayref("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"),
    [qw(ad campaign client)], 'catalogue contains only standing data');
$fixture->{ad}[0]{url} = 'file:///tmp/example';
json_file($source, $fixture);
ok(!eval { AdServer::Catalogue::build($source, $catalogue, 'db/catalogue.sql'); 1 },
    'invalid destination rejected');
is(checksum(), $digest, 'failed build leaves previous SQLite intact');
$fixture->{ad}[0]{url} = 'https://advert.example/?existing=yes#fragment';
pop @{ $fixture->{ad} };
json_file($source, $fixture);
ok(!eval { AdServer::Catalogue::build($source, $catalogue, 'db/catalogue.sql'); 1 },
    'old catalogue IDs must be retained');

local %ENV = %ENV;
delete @ENV{grep { /^ADSERVER_DB_/ } keys %ENV};
$ENV{DANCER_ENVIRONMENT} = 'cloud_run';
$ENV{ADSERVER_STORAGE} = 'sqlite-firestore';
$ENV{ADSERVER_CATALOGUE} = $catalogue;
$ENV{ADSERVER_HISTORY_BASELINE} = "$dir/history.json";
json_file($ENV{ADSERVER_HISTORY_BASELINE}, {
    version => 1, live_from => $today,
    days => { $today => { 1 => { impressions => 2, clicks => 8 }, unassigned => { impressions => 1 } } },
});

my $store = AdServer::EventStore::Memory->new;
my $app;
{
    no warnings 'redefine';
    local *AdServer::Model::_build_event_store = sub { $store };
    $app = Plack::Util::load_psgi('AdServer/bin/app.psgi');
}
test_psgi $app, sub {
    my ($get) = @_;
    my $ad = '/client/publisher/campaign/main/ad/ad1';
    my $result = $get->(GET $ad, Referer => 'https://www.publisher.example/article');
    is($result->code, 200, 'explicit ad serves');
    like($result->decoded_content, qr/Café/, 'Unicode survived catalogue build');
    my ($token) = $result->content =~ /impression=([a-f0-9]{32})/;
    ok($token, 'served live impression has a token');
    my $click = '/ad/' . ('1' x 32);
    my $click_url = "$click?impression=$token";
    for (1..2) {
        my $redirect = $get->(GET $click_url);
        is($redirect->code, 302, 'immediate or repeated click redirects');
        like($redirect->header('Location'), qr/utm_source=publisher\.example.*#fragment\z/,
            'uses verified impression referer and preserves fragment');
    }
    my $old_token = 'f' x 32;
    my $old_link = $get->(GET "$click?impression=$old_token");
    is($old_link->code, 302, 'an unimported pre-cutover token still redirects');
    like($old_link->header('Location'), qr/utm_source=adserver/, 'an old link uses the attribution fallback');
    is($store->totals_by_ad->{1}{clicks}, 3, 'an old link still records a click');
    my $wrong_ad = $get->(GET '/ad/' . ('2' x 32) . "?impression=$token&referer=https://bad.example");
    like($wrong_ad->header('Location'), qr/utm_source=adserver/, 'wrong-ad impressions ignore the query referer');
    for my $path ('/client/publisher', '/client/publisher/campaign/main') {
        my $random = $get->(GET $path);
        is($random->code, 200, 'random selection serves');
        like($random->content, qr{/ad/(?:1{32}|2{32})\?impression=}, 'eligible membership');
    }
    is($get->(GET '/client/off')->code, 404, 'disabled parent blocks serving');
    is($get->(GET '/ad/' . ('3' x 32))->code, 302, 'disabled parent permits existing redirect');
    is($get->(GET '/ad/' . ('4' x 32))->code, 404, 'disabled ad blocks redirect');
    $store->fail_with('record_impression', 'quota_exhausted');
    is($get->(GET $ad)->code, 200, 'quota exhaustion permits serving');
    $store->fail_with('find_impression', 'timeout');
    $store->fail_with('record_click', 'quota_exhausted');
    my $redirect = $get->(GET "$click_url&referer=https://bad.example");
    is($redirect->code, 302, 'lookup timeout and click write failure permit redirect');
    like($redirect->header('Location'), qr/utm_source=adserver/, 'lookup outage ignores query referer');
    my $graph = "/dashboard/graph?from=$today&to=$today";
    $store->fail_with('daily_counts', 'unavailable');
    is($get->(GET $graph)->code, 503, 'graph outage is visible');
    $store->fail_with('daily_counts', undef);
    my $data = decode_json($get->(GET $graph)->content);
    is($data->{total}, 6, 'merges both parts of cutover day, including unassigned');
    $store->fail_with('daily_counts', 'unavailable');
    $data = decode_json($get->(GET "$graph&scope=ad:1&metric=clicks")->content);
    is($data->{total}, 11, 'another filter and metric use the cached date and repeated clicks');
    $store->fail_with('totals_by_ad', 'unavailable');
    is($get->(GET '/dashboard')->code, 503, 'all-time outage is visible');
    $store->fail_with('totals_by_ad', undef);
    is($get->(GET '/dashboard')->code, 200, 'all-time dashboard renders');
};
is(checksum(), $digest, 'serving and reporting leave SQLite untouched');
done_testing;
