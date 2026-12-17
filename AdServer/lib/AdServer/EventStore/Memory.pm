package AdServer::EventStore::Memory;
use strict;
use warnings;
use Storable qw(dclone);

sub new { return bless { events => {}, totals => {}, days => {}, failures => {} }, shift; }

sub fail_with {
    my ($self, $method, $error) = @_;
    $self->{failures}{$method} = $error;
}

sub _check {
    my ($self, $method) = @_;
    die "$self->{failures}{$method}\n" if $self->{failures}{$method};
}

sub _record {
    my ($self, $metric, $event, $method) = @_;
    $self->_check($method);
    die "event_id_conflict\n" if exists $self->{events}{$metric}{$event->{id}};
    $self->{events}{$metric}{$event->{id}} = dclone($event);
    my $bucket = $event->{ad_id} // 'unassigned';
    ++$self->{totals}{$bucket}{$metric};
    ++$self->{days}{substr($event->{timestamp}, 0, 10)}{$bucket}{$metric};
    return 1;
}

sub record_impression { return $_[0]->_record('impressions', $_[1], 'record_impression'); }
sub record_click { return $_[0]->_record('clicks', $_[1], 'record_click'); }

sub find_impression {
    my ($self, $token, $ad_id) = @_;
    $self->_check('find_impression');
    my $event = $self->{events}{impressions}{$token};
    return undef unless $event && defined $event->{ad_id} && $event->{ad_id} == $ad_id;
    return { referer => $event->{referer} };
}

sub totals_by_ad {
    my ($self) = @_;
    $self->_check('totals_by_ad');
    return dclone($self->{totals});
}

sub daily_counts {
    my ($self, $from, $to) = @_;
    $self->_check('daily_counts');
    return dclone({ map { $_ => $self->{days}{$_} }
        grep { $_ ge $from && $_ le $to } keys %{ $self->{days} } });
}

1;
