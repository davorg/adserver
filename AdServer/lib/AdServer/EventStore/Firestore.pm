package AdServer::EventStore::Firestore;
use strict;
use warnings;
use HTTP::Tiny;
use JSON::PP;
use Time::HiRes qw(alarm clock_gettime CLOCK_MONOTONIC);
use URI::Escape qw(uri_escape);
use Crypt::URandom qw(urandom);

my $json = JSON::PP->new->utf8->canonical;

sub new {
    my ($class, %args) = @_;
    my $project = $args{project} // '';
    my $database = $args{database} // '(default)';
    die "Set ADSERVER_FIRESTORE_PROJECT to a project ID\n" unless $project =~ /\A[a-z][a-z0-9-]{3,62}\z/;
    die "Invalid Firestore database ID\n" unless $database =~ /\A(?:\(default\)|[a-z][a-z0-9-]{3,62})\z/;
    my $emulator = $args{emulator};
    die "Use a loopback address and port for the Firestore emulator\n"
        if defined $emulator && $emulator !~ /\A(?:localhost|127\.0\.0\.1):[0-9]{1,5}\z/;
    return bless {
        resource => "projects/$project/databases/$database/documents",
        endpoint => $emulator ? "http://$emulator/v1/" : 'https://firestore.googleapis.com/v1/',
        emulator => $emulator,
        deadline => $args{deadline} // 2,
        transport => $args{transport},
        token_provider => $args{token_provider},
    }, $class;
}

sub from_env {
    my ($class, %args) = @_;
    return $class->new(project => $ENV{ADSERVER_FIRESTORE_PROJECT},
        database => $ENV{ADSERVER_FIRESTORE_DATABASE},
        emulator => $ENV{ADSERVER_FIRESTORE_EMULATOR}, %args);
}

sub for_operator {
    my ($class, $use_adc) = @_;
    my %auth;
    if ($use_adc) {
        $auth{token_provider} = sub {
            open my $cmd, '-|', 'gcloud', 'auth', 'application-default', 'print-access-token', '--quiet'
                or die "authentication\n";
            my $token = <$cmd> // '';
            close $cmd or die "authentication\n";
            chomp $token;
            return { access_token => $token, expires_in => 300 };
        };
    }
    die "Use --operator-adc or explicitly select the local emulator\n"
        unless $use_adc || $ENV{ADSERVER_FIRESTORE_EMULATOR};
    return $class->from_env(deadline => 15, %auth);
}

sub _decode {
    my ($response) = @_;
    my $data = eval { $json->decode($response->{content}) };
    die "invalid_response\n" unless ref $data eq 'HASH' || ref $data eq 'ARRAY';
    return $data;
}

sub _http {
    my ($self, $method, $url, $options) = @_;
    return $self->{transport}->($method, $url, $options) if $self->{transport};
    return HTTP::Tiny->new(timeout => 1, verify_SSL => 1, max_redirect => 0,
        http_proxy => undef, https_proxy => undef, proxy => undef)
        ->request($method, $url, $options);
}

sub _token {
    my ($self) = @_;
    my $now = time;
    return $self->{token} if ($self->{token_expiry} // 0) > $now + 60;
    my $data;
    if ($self->{token_provider}) {
        $data = eval { $self->{token_provider}->() };
    } else {
        my $response = $self->_http('GET',
            'http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token',
            { headers => { 'Metadata-Flavor' => 'Google' } });
        $data = _decode($response) if $response->{success};
    }
    die "authentication\n" unless $data && ($data->{access_token} // '') =~ /\A[A-Za-z0-9._~+\/-]+=*\z/
        && ($data->{expires_in} // 0) =~ /\A[0-9]+\z/ && $data->{expires_in} > 0;
    $self->{token_expiry} = $now + $data->{expires_in};
    return $self->{token} = $data->{access_token};
}

sub _within_deadline {
    my ($self, $work) = @_;
    # Bound the full operation, including credential refresh and all retries.
    # HTTP::Tiny can catch an alarm internally, so recheck the budget as well.
    my $end = clock_gettime(CLOCK_MONOTONIC) + $self->{deadline};
    local $self->{end} = $end;
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm($self->{deadline});
    my $result = eval { $work->() };
    my $error = $@;
    alarm(0);
    die $error if length $error;
    $self->_check_deadline;
    return $result;
}

sub _check_deadline {
    my ($self) = @_;
    die "timeout\n" if clock_gettime(CLOCK_MONOTONIC) >= $self->{end};
}

sub _request {
    my ($self, $method, $suffix, $data) = @_;
    my %headers = ('Accept' => 'application/json');
    my $options = { headers => \%headers };
    if (defined $data) {
        $headers{'Content-Type'} = 'application/json';
        $options->{content} = $json->encode($data);
    }
    my $response;
    for my $attempt (0, 1) {
        $self->_check_deadline;
        $headers{Authorization} = 'Bearer ' . $self->_token unless $self->{emulator};
        $self->_check_deadline;
        $response = $self->_http($method, $self->{endpoint} . $self->{resource} . $suffix, $options);
        $self->_check_deadline;
        last unless $response->{status} == 401 && $attempt == 0 && !$self->{emulator};
        delete $self->{token_expiry};
    }
    return $response;
}

sub _error {
    my ($response) = @_;
    my $status = $response->{status};
    return 'quota_exhausted' if $status == 429;
    return 'authentication' if $status == 401 || $status == 403;
    return 'unavailable' if $status >= 500;
    return 'request_failed';
}

sub _get {
    my ($self, $collection, $id) = @_;
    my $response = $self->_request('GET', "/$collection/$id");
    if ($response->{status} == 404) {
        my $error = eval { _decode($response)->{error}{message} } // '';
        die "unavailable\n" if $error =~ /(?:database .* does not exist|database .* not found)/i;
        return undef;
    }
    die _error($response) . "\n" unless $response->{success};
    return _decode($response)->{fields} // die "invalid_response\n";
}

sub _string { return defined $_[0] ? { stringValue => "$_[0]" } : { nullValue => undef }; }
sub _integer { return defined $_[0] ? { integerValue => "$_[0]" } : { nullValue => undef }; }
sub _id { die "invalid_event_id\n" unless ($_[0] // '') =~ /\A[0-9a-f]{32}\z/; return $_[0]; }
sub _bucket {
    my ($ad) = @_;
    return 'unassigned' unless defined $ad;
    die "invalid_ad_id\n" unless $ad =~ /\A[1-9][0-9]*\z/;
    return "$ad";
}

sub _commit {
    my ($self, $collection, $id, $fields, @counters) = @_;
    my $name = "$self->{resource}/$collection/$id";
    my $body = { writes => [
        { update => { name => $name, fields => $fields },
          currentDocument => { exists => JSON::PP::false } },
        @counters,
    ] };
    return $self->_within_deadline(sub {
        my $response;
        for my $attempt (0, 1) {
            $response = $self->_request('POST', ':commit', $body);
            return 1 if $response->{success};
            my $status = $response->{status};
            my $aborted = $status == 409 &&
                (eval { _decode($response)->{error}{status} } // '') eq 'ABORTED';
            last if ($status < 500 && !$aborted) || $attempt;
        }
        # Conflict or an ambiguous transport failure. Compare the stored
        # payload field-by-field. Firestore may normalize timestamp precision.
        if ($response->{status} == 409 || $response->{status} >= 500) {
            my $found = $self->_get($collection, $id);
            if ($found) {
                my %actual = %$found;
                for my $key (keys %$fields) {
                    next unless exists $fields->{$key}{timestampValue} && exists $actual{$key}{timestampValue};
                    $actual{$key} = { timestampValue => _normalized_time($actual{$key}{timestampValue}) };
                }
                return 1 if $json->encode(\%actual) eq $json->encode($fields);
                die "event_id_conflict\n";
            }
        }
        die _error($response) . "\n";
    });
}

sub _normalized_time {
    my ($time) = @_;
    $time =~ s/(\.\d*?[1-9])0+Z\z/${1}Z/;
    $time =~ s/\.0+Z\z/Z/;
    return $time;
}

sub _record {
    my ($self, $collection, $event) = @_;
    my $id = _id($event->{id});
    my $day = substr($event->{timestamp}, 0, 10);
    die "invalid_timestamp\n" unless $event->{timestamp} =~
        /\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z\z/;
    my $ad = _bucket($event->{ad_id});
    my %fields = (
        ad_id => _integer($event->{ad_id}),
        timestamp => { timestampValue => _normalized_time($event->{timestamp}) },
        nonce => _string(unpack('H*', urandom(16))),
        map { $_ => _string($event->{$_}) } qw(referer medium),
    );
    my @extras = $collection eq 'impressions' ? qw(ip_addr user_agent) : qw(impression_token);
    $fields{$_} = _string($event->{$_}) for @extras;
    my $daily_field = 'counts.' . ($ad eq 'unassigned' ? $ad : "ad_$ad") . ".$collection";
    return $self->_commit($collection, $id, \%fields,
        { transform => { document => "$self->{resource}/totals/$ad",
            fieldTransforms => [{ fieldPath => $collection, increment => _integer(1) }] } },
        { transform => { document => "$self->{resource}/days/$day",
            fieldTransforms => [{ fieldPath => $daily_field, increment => _integer(1) }] } },
    );
}

sub record_impression { return $_[0]->_record('impressions', $_[1]); }
sub record_click      { return $_[0]->_record('clicks', $_[1]); }

sub import_impression_lookups {
    my ($self, $rows) = @_;
    die "invalid_batch\n" unless @$rows && @$rows <= 100;
    my %records;
    for my $row (@$rows) {
        my ($token, $ad_id, $referer) = @$row;
        die "invalid_batch\n" unless defined $ad_id;
        _bucket($ad_id);
        my $name = "$self->{resource}/impressions/" . _id($token);
        die "invalid_batch\n" if exists $records{$name};
        $records{$name} = { ad_id => _integer($ad_id), referer => _string($referer),
            legacy => { booleanValue => JSON::PP::true } };
    }
    return $self->_within_deadline(sub {
        for my $attempt (0, 1, 2) {
            my $response = $self->_request('POST', ':commit', { writes => [
                map { { update => { name => $_, fields => $records{$_} },
                        currentDocument => { exists => JSON::PP::false } } } sort keys %records
            ] });
            return 1 if $response->{success};
            my $status = $response->{status};
            die _error($response) . "\n" unless $status == 409 || $status >= 500;
            my $docs = $self->_request('POST', ':batchGet', { documents => [sort keys %records] });
            die _error($docs) . "\n" unless $docs->{success};
            my $data = _decode($docs);
            die "invalid_response\n" unless ref $data eq 'ARRAY' && @$data == keys %records;
            my %seen;
            for my $entry (@$data) {
                my $name = $entry->{found} ? $entry->{found}{name} : $entry->{missing};
                die "invalid_response\n" unless defined $name && exists $records{$name} && !$seen{$name}++;
                next unless $entry->{found};
                die "event_id_conflict\n" unless $json->encode($entry->{found}{fields}) eq $json->encode($records{$name});
                delete $records{$name};
            }
            return 1 unless %records;
        }
        die "unavailable\n";
    });
}

sub live_event_page {
    my ($self, $collection, $page) = @_;
    die "invalid_collection\n" unless $collection eq 'impressions' || $collection eq 'clicks';
    return $self->_within_deadline(sub {
        my $query = '?pageSize=300';
        $query .= '&pageToken=' . uri_escape($page) if defined $page;
        my $response = $self->_request('GET', "/$collection$query");
        die _error($response) . "\n" unless $response->{success};
        my $data = _decode($response);
        my @events;
        for my $doc (@{ $data->{documents} // [] }) {
            my ($id) = $doc->{name} =~ m{/$collection/([0-9a-f]{32})\z};
            die "invalid_response\n" unless defined $id;
            my $fields = $doc->{fields};
            next if $collection eq 'impressions' && $fields->{legacy}{booleanValue};
            push @events, { id => $id, ad_id => $fields->{ad_id}{integerValue},
                timestamp => $fields->{timestamp}{timestampValue},
                map { $_ => $fields->{$_}{stringValue} }
                qw(referer medium ip_addr user_agent impression_token) };
        }
        return { events => \@events, next => $data->{nextPageToken} };
    });
}

sub find_impression {
    my ($self, $token, $ad_id) = @_;
    _id($token);
    return $self->_within_deadline(sub {
        my $fields = $self->_get('impressions', $token);
        return undef unless $fields && defined $fields->{ad_id}{integerValue}
            && $fields->{ad_id}{integerValue} eq "$ad_id";
        return { referer => $fields->{referer}{stringValue} };
    });
}

sub _counts {
    my ($fields) = @_;
    die "invalid_response\n" unless ref $fields eq 'HASH';
    my %counts;
    for my $metric (qw(impressions clicks)) {
        next unless exists $fields->{$metric};
        my $count = $fields->{$metric}{integerValue};
        die "invalid_response\n" unless defined $count && $count =~ /\A[0-9]+\z/;
        $counts{$metric} = 0 + $count;
    }
    return \%counts;
}

sub totals_by_ad {
    my ($self) = @_;
    return $self->_within_deadline(sub {
        my (%totals, $page);
        do {
            my $query = '?pageSize=300';
            $query .= '&pageToken=' . uri_escape($page) if defined $page;
            my $response = $self->_request('GET', "/totals$query");
            die _error($response) . "\n" unless $response->{success};
            my $data = _decode($response);
            for my $doc (@{ $data->{documents} // [] }) {
                my ($bucket) = $doc->{name} =~ m{/totals/(unassigned|[1-9][0-9]*)\z};
                die "invalid_response\n" unless defined $bucket;
                $totals{$bucket} = _counts($doc->{fields});
            }
            $page = $data->{nextPageToken};
        } while (defined $page && length $page);
        return \%totals;
    });
}

sub daily_counts {
    my ($self, $from, $to) = @_;
    return $self->_within_deadline(sub {
        my $query = { structuredQuery => {
            from => [{ collectionId => 'days' }],
            where => { compositeFilter => { op => 'AND', filters => [
                map { { fieldFilter => {
                    field => { fieldPath => '__name__' }, op => $_->[0],
                    value => { referenceValue => "$self->{resource}/days/$_->[1]" },
                } } } (['GREATER_THAN_OR_EQUAL', $from], ['LESS_THAN_OR_EQUAL', $to]),
            ] } },
        } };
        my $response = $self->_request('POST', ':runQuery', $query);
        die _error($response) . "\n" unless $response->{success};
        my $data = _decode($response);
        die "invalid_response\n" unless ref $data eq 'ARRAY';
        my %days;
        for my $entry (@$data) {
            next unless my $doc = $entry->{document};
            my ($day) = $doc->{name} =~ m{/days/([0-9]{4}-[0-9]{2}-[0-9]{2})\z};
            die "invalid_response\n" unless defined $day;
            my $counts = $doc->{fields}{counts}{mapValue}{fields};
            die "invalid_response\n" unless ref $counts eq 'HASH';
            for my $key (keys %$counts) {
                my ($bucket) = $key =~ /\Aad_([1-9][0-9]*)\z/;
                $bucket = 'unassigned' if $key eq 'unassigned';
                die "invalid_response\n" unless defined $bucket;
                $days{$day}{$bucket} = _counts($counts->{$key}{mapValue}{fields});
            }
        }
        return \%days;
    });
}

1;
