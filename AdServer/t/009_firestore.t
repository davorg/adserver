use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use Crypt::URandom qw(urandom);
use AdServer::EventStore::Firestore;

sub event {
    return { id => 'a' x 32, ad_id => 3, timestamp => '2026-12-17T10:20:30.123456Z',
        referer => 'https://publisher.example', @_ };
}

my (@bodies, $document);
my $store = AdServer::EventStore::Firestore->new(project => 'demo-adserver', emulator => '127.0.0.1:8924',
    transport => sub {
        my ($method, $url, $options) = @_;
        if ($url =~ /:commit\z/) {
            push @bodies, $options->{content};
            if (@bodies == 1) {
                $document = decode_json($bodies[-1])->{writes}[0]{update};
                return { status => 599 };
            }
            return { status => 409 };
        }
        return { status => 200, success => 1, content => encode_json($document) };
    });
ok($store->record_impression(event()), 'ambiguous commit verifies the stored event');
is($bodies[0], $bodies[1], 'retries send identical writes');
my $writes = decode_json($bodies[0])->{writes};
is(scalar @$writes, 3, 'event and both counters are one commit');
is($writes->[0]{currentDocument}{exists}, JSON::PP::false, 'event create is conditional');
is($writes->[2]{transform}{fieldTransforms}[0]{fieldPath}, 'counts.ad_3.impressions', 'daily field path is safe');
eval { $store->record_impression(event(referer => 'https://different.example')) };
is($@, "event_id_conflict\n", 'conflicting document is reported without counting again');
is($store->find_impression('a' x 32, 4), undef, 'wrong ad cannot read attribution');

my $tokens = 0;
my @headers;
my $oauth = AdServer::EventStore::Firestore->new(project => 'demo-adserver',
    token_provider => sub { return { access_token => 'token' . ++$tokens, expires_in => 3600 }; },
    transport => sub {
        my ($method, $url, $options) = @_;
        push @headers, $options->{headers}{Authorization};
        return { status => 401 } if @headers == 1;
        return { status => 429 } if @headers == 2;
        return { status => 200, success => 1, content => '{}' };
    });
eval { $oauth->totals_by_ad };
is($@, "quota_exhausted\n", 'quota failure is visible to callers');
is_deeply($oauth->totals_by_ad, {}, 'empty collection is valid');
is_deeply(\@headers, ['Bearer token1', 'Bearer token2', 'Bearer token2'],
    'OAuth refreshes once and the refreshed token is reused');

SKIP: {
    my $host = $ENV{ADSERVER_TEST_FIRESTORE_EMULATOR};
    skip 'Set ADSERVER_TEST_FIRESTORE_EMULATOR for the local REST round-trip', 24 unless $host;
    my $suffix = unpack('H*', urandom(4));
    my $rest = AdServer::EventStore::Firestore->new(project => "demo-adserver-$suffix", emulator => $host, deadline => 8);
    my $impression = event();
    ok($rest->record_impression($impression), 'REST creates impression and counters');
    is_deeply($rest->find_impression($impression->{id}, 3), { referer => $impression->{referer} },
        'new token is immediately readable');
    ok($rest->record_click(event(id => 'b' x 32, impression_token => $impression->{id})), 'REST records click');
    ok($rest->record_click(event(id => 'c' x 32, impression_token => $impression->{id})), 'repeated click counts');
    eval { $rest->record_click(event(id => 'c' x 32)) };
    is($@, "event_id_conflict\n", 'duplicate ID cannot increment the counters');
    is_deeply($rest->totals_by_ad, { 3 => { impressions => 1, clicks => 2 } }, 'totals reflect distinct events');
    is_deeply($rest->daily_counts('2026-12-16', '2026-12-18'),
        { '2026-12-17' => { 3 => { impressions => 1, clicks => 2 } } }, 'one daily document contains both counters');
    ok($rest->import_impression_lookups([['d' x 32, 3, undef]]), 'imports legacy token');
    ok($rest->import_impression_lookups([['d' x 32, 3, undef]]), 'legacy replay verifies the stored document');
    eval { $rest->record_impression(event(id => 'd' x 32)) };
    is($@, "event_id_conflict\n", 'a legacy token cannot collide with a fresh event');
    is_deeply($rest->find_impression('d' x 32, 3), { referer => undef }, 'legacy null is preserved');
    is($rest->find_impression('d' x 32, 4), undef, 'wrong legacy ad cannot read attribution');
    is_deeply($rest->totals_by_ad, { 3 => { impressions => 1, clicks => 2 } }, 'historical token import leaves totals intact');
    my $batch = [['e' x 32, 3, 'https://legacy.example'], ['f' x 32, 4, undef]];
    ok($rest->import_impression_lookups($batch), 'batch import succeeds');
    ok($rest->import_impression_lookups($batch), 'atomic batch can be restarted after a lost checkpoint');
    ok($rest->import_impression_lookups([$batch->[0], ['0' x 32, 3, undef]]), 'mixed replay creates only absent documents');
    eval { $rest->import_impression_lookups([['e' x 32, 3, 'https://conflict.example']]) };
    is($@, "event_id_conflict\n", 'batch conflict is distinguished');
    is(scalar @{ $rest->live_event_page('impressions')->{events} }, 1, 'rollback export excludes legacy token lookups');

    my $dir = tempdir(CLEANUP => 1);
    my $input = "$dir/tokens.ndjson";
    open my $fh, '>:raw', $input or die $!;
    print {$fh} encode_json($_) . "\n" for (['4' x 32, 3, undef], ['5' x 32, 3, 'https://legacy.example']);
    close $fh or die $!;
    local $ENV{ADSERVER_FIRESTORE_PROJECT} = "demo-adserver-$suffix";
    local $ENV{ADSERVER_FIRESTORE_EMULATOR} = $host;
    local $ENV{ADSERVER_FIRESTORE_DATABASE} = '(default)';
    my @import = ('bin/import-impression-lookups', '--input', $input, '--checkpoint', "$dir/state", '--write-budget', '1');
    is(system(@import) >> 8, 2, 'import exits resumably after its write budget');
    is(system(@import) >> 8, 0, 'import resumes and completes');
    is(system(@import) >> 8, 0, 'completed import can be rerun');
    is_deeply($rest->find_impression('5' x 32, 3), { referer => 'https://legacy.example' },
        'resumed import token is available for old links');

    my @children;
    for my $n (1 .. 5) {
        my $pid = fork;
        die "fork: $!" unless defined $pid;
        if ($pid == 0) {
            require POSIX;
            my $ok = eval { $rest->record_impression(event(id => sprintf('%032x', $n), ad_id => 3)); 1 };
            POSIX::_exit($ok ? 0 : 1);
        }
        push @children, $pid;
    }
    my @status = map { waitpid($_, 0); $? } @children;
    is_deeply(\@status, [0, 0, 0, 0, 0], 'concurrent commits succeeded');
    is_deeply($rest->totals_by_ad, { 3 => { impressions => 6, clicks => 2 } }, 'concurrent increments are preserved');

}

done_testing;
