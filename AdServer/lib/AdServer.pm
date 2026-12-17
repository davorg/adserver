package AdServer;
use Dancer2;
use FindBin '$RealBin';

use Sys::Hostname;
use POSIX qw(strftime);
use Time::HiRes qw(gettimeofday);
use Crypt::URandom qw(urandom);

use AdServer::Model;

our $VERSION = '0.8.0';

my $model = AdServer::Model->new;
my $sch = $model->schema;
my $events = $model->event_store;
my %tracking_failures;

sub event_timestamp {
  my ($seconds, $micros) = gettimeofday;
  return strftime('%Y-%m-%dT%H:%M:%S', gmtime($seconds)) . sprintf('.%06dZ', $micros);
}

sub tracking_failure {
  my ($operation, $error) = @_;
  my ($kind) = $error =~ /\A(timeout|quota_exhausted|authentication|unavailable|event_id_conflict|request_failed|invalid_response)\n\z/;
  $kind //= 'unexpected_error';
  my $count = ++$tracking_failures{$operation}{$kind};
  warning "event_store operation=$operation outcome=$kind worker=$$ count=$count";
}

my $record_impression = $events ? sub {
  my ($id, $ad_id, $metadata) = @_;
  eval { $events->record_impression({
    %$metadata, id => $id, ad_id => $ad_id, timestamp => event_timestamp(),
  }); 1 } or tracking_failure('record_impression', $@);
} : undef;

get '/dashboard' => sub {
  response_header 'Cache-Control' => 'no-store';
  # Use only the mount path: TLS may terminate at a proxy before this request.
  my $dashboard_base = request->base->path;
  $dashboard_base =~ s{/$}{};
  my $stats = eval { $model->dashboard_stats };
  if (!$stats) {
    die $@ unless $@ eq "report_unavailable\n";
    send_error('Dashboard activity data is temporarily unavailable.', 503);
  }
  return template 'dashboard', { stats => $stats, version => $VERSION,
    dashboard_base => $dashboard_base },
    { layout => undef };
};

get '/dashboard/graph' => sub {
  content_type 'application/json';
  response_header 'Cache-Control' => 'no-store';
  my %args = map { $_ => query_parameters->get($_) } qw(metric scope from to);
  my $graph = eval { $model->dashboard_graph(%args) };
  unless ($graph) {
    if ($@ eq "report_unavailable\n") {
      status 503;
      return encode_json({ error => 'Dashboard activity data is temporarily unavailable.' });
    }
    status 400;
    return encode_json({ error => 'Choose a valid filter, metric, and date range of 1 to 366 days.' });
  }
  return encode_json($graph);
};

get '/' => sub {
  content_type 'application/json';
  return encode_json({
    app  => 'AdServer',
    ver  => $VERSION,
    host => hostname,
    (exists $ENV{K_SERVICE}  ? (service  => $ENV{K_SERVICE})  : ()),
    (exists $ENV{K_REVISION} ? (revision => $ENV{K_REVISION}) : ()),
  });
};

get '/client/:client_code/campaign/:campaign_code/ad/:ad_code' => sub {

  my $client_code = route_parameters->get('client_code');
  my $campaign_code = route_parameters->get('campaign_code');
  my $ad_code = route_parameters->get('ad_code');

  my $client = $model->get_client_from_code($client_code);

  send_error("Can't find client $client_code", 404) unless $client;

  my $campaign = $model->get_client_campaign_from_code($client, $campaign_code, 1);

  send_error("Can't find campaign $campaign_code for $client_code", 404) unless $campaign;

  my $ad = $model->get_ad_from_code($campaign, $ad_code);

  send_error("Can't find ad $ad_code in campaign $campaign_code for client $client_code", 404) unless $ad;

  return template @{ $ad->serve(request, $record_impression) };
};

get '/client/:client_code/campaign/:campaign_code' => sub {

  my $client_code = route_parameters->get('client_code');
  my $campaign_code = route_parameters->get('campaign_code');

  my $client = $model->get_client_from_code($client_code);

  send_error("Can't find client $client_code", 404) unless $client;

  my $campaign = $model->get_client_campaign_from_code($client, $campaign_code, 1);

  send_error("Can't find campaign $campaign_code for $client_code", 404) unless $campaign;

  my @ads = $campaign->ads->search_live;

  send_error("Can't find any ads in campaign $campaign_code for client $client_code", 404)
    unless @ads;

  my $ad = @ads > 1 ? $ads[rand @ads] : $ads[0];

  return template @{ $ad->serve(request, $record_impression) };
};

get '/client/:client_code' => sub {
  my $client_code = route_parameters->get('client_code');
  my $client = $model->get_client_from_code($client_code, 1);

  send_error("Can't find client $client_code", 404) unless $client;

  my @ads = map { $_->ads->search_live } $client->campaigns->search_live;

  send_error("Can't find any ads for client $client_code", 404)
    unless @ads;

  my $ad = @ads > 1 ? $ads[rand @ads] : $ads[0];

  return template @{ $ad->serve(request, $record_impression) };
};

get '/client' => sub {
  content_type 'application/json';

  return encode_json({
    clients => [ $model->get_clients ],
  });
};

get '/ad/:hash' => sub {
  my $ad_hash = route_parameters->get('hash');
  my $referer = query_parameters->get('referer');
  my $ad = $model->get_ad_from_hash($ad_hash);

  unless ($ad) {
    warning 'ad_lookup outcome=missing' if $events;
    send_error("Can't find ad $ad_hash", 404);
  }

  send_error('Invalid ad destination', 422) unless $ad->has_valid_destination;

  my $token = query_parameters->get('impression');
  if ($events) {
    my $impression;
    if (defined $token && $token =~ /\A[0-9a-f]{32}\z/) {
      my $ok = eval { $impression = $events->find_impression($token, $ad->id); 1 };
      tracking_failure('find_impression', $@) unless $ok;
      warning 'event_store operation=find_impression outcome=missing_or_wrong_ad'
        if $ok && !$impression;
    }
    my $click_referer = $impression ? $impression->{referer}
                      : defined $token ? undef : $referer;
    eval { $events->record_click({
      id => unpack('H*', urandom(16)), timestamp => event_timestamp(),
      ad_id => $ad->id, impression_token => $impression ? $token : undef,
      referer => $click_referer,
    }); 1 } or tracking_failure('record_click', $@);
    return redirect $ad->redirect_url($click_referer);
  }

  my $impression;
  if (defined $token && $token =~ /\A[0-9a-f]{32}\z/) {
    # Another ad's impression must not supply attribution for this click.
    $impression = $ad->impressions->find({ token => $token });
  }

  my $click_referer = $impression ? $impression->referer
                    : defined $token ? undef : $referer;
  $ad->add_to_clicks({
    impression_id => $impression ? $impression->id : undef,
    referer => $click_referer,
  });

  return redirect $ad->redirect_url($click_referer);
};

true;
