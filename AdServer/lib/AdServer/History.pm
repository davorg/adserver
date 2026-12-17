package AdServer::History;
use strict;
use warnings;
use AdServer::Catalogue;
use Time::Piece;

sub read {
    my ($class, $path) = @_;
    my $data = defined $path ? AdServer::Catalogue::read_json($path) : { version => 1, days => {} };
    die "Invalid historical summary\n" unless ref $data eq 'HASH' &&
        ($data->{version} // 0) eq '1' && ref $data->{days} eq 'HASH';
    my %totals;
    for my $day (keys %{ $data->{days} }) {
        my $date = eval { Time::Piece->strptime($day, '%Y-%m-%d') };
        my $buckets = $data->{days}{$day};
        die "Invalid historical day\n" unless $date && $date->ymd eq $day && ref $buckets eq 'HASH';
        for my $bucket (keys %$buckets) {
            my $counts = $buckets->{$bucket};
            die "Invalid historical bucket\n" unless $bucket =~ /\A(?:unassigned|[1-9][0-9]*)\z/
                && ref $counts eq 'HASH';
            for my $metric (keys %$counts) {
                my $count = $counts->{$metric};
                die "Invalid historical count\n" unless $metric =~ /\A(?:impressions|clicks)\z/
                    && defined $count && !ref $count && $count =~ /\A[0-9]+\z/;
                $totals{$bucket}{$metric} += $count;
            }
        }
    }
    if (defined $data->{live_from}) {
        my $date = eval { Time::Piece->strptime($data->{live_from}, '%Y-%m-%d') };
        die "Invalid historical cutoff day\n" unless $date && $date->ymd eq $data->{live_from};
    }
    return { %$data, totals => \%totals };
}

1;
