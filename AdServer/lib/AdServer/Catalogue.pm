package AdServer::Catalogue;
use strict;
use warnings;
use DBI;
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use JSON::PP;
use AdServer::Schema::Result::Ad;

my @tables = (
    [qw(client id code name is_live)],
    [qw(campaign id code name client_id is_live)],
    [qw(ad id code name url image heading body_text hash campaign_id is_live display_url)],
);

sub read_json {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "Open $path: $!\n";
    local $/;
    return decode_json(<$fh>);
}

sub export_catalogue {
    my ($dbh) = @_;
    my %result = (version => 1);
    for my $spec (@tables) {
        my ($table, @columns) = @$spec;
        my $columns = join ', ', @columns;
        $result{$table} = $dbh->selectall_arrayref(
            "SELECT $columns FROM $table ORDER BY id", { Slice => {} });
    }
    return \%result;
}

sub build {
    my ($source, $output, $ddl_path) = @_;
    my $data = read_json($source);
    die "Unsupported catalogue format\n" unless ref $data eq 'HASH' && ($data->{version} // 0) eq '1';
    my ($temp, $path) = tempfile('.catalogue-XXXXXX', DIR => dirname($output), UNLINK => 1);
    close $temp or die "Close temporary catalogue: $!\n";
    my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '',
        { RaiseError => 1, PrintError => 0, sqlite_unicode => 1, sqlite_allow_multiple_statements => 1 });
    $dbh->do('PRAGMA foreign_keys = ON');
    open my $ddl, '<', $ddl_path or die "Open catalogue schema: $!\n";
    my $sql = do { local $/; <$ddl> };
    my $previous;
    if (-e $output) {
        require DBD::SQLite::Constants;
        $previous = DBI->connect("dbi:SQLite:dbname=$output", '', '', {
            RaiseError => 1, PrintError => 0, sqlite_unicode => 1,
            sqlite_open_flags => DBD::SQLite::Constants::SQLITE_OPEN_READONLY(),
        });
    }
    my $ok = eval {
        $dbh->begin_work;
        $dbh->do($sql);
        for my $spec (@tables) {
            my ($table, @columns) = @$spec;
            die "Missing $table records\n" unless ref $data->{$table} eq 'ARRAY';
            my $names = join ', ', @columns;
            my $params = join ', ', ('?') x @columns;
            my $insert = $dbh->prepare("INSERT INTO $table ($names) VALUES ($params)");
            my %ids;
            for my $record (@{ $data->{$table} }) {
                die "Invalid $table record\n" unless ref $record eq 'HASH';
                my %columns = map { $_ => 1 } @columns;
                die "Unexpected $table field\n" if grep { !$columns{$_} } keys %$record;
                die "Invalid $table field\n" if grep { ref $_ || (defined $_ && /\0/) } values %$record;
                my $id = $record->{id};
                die "Invalid $table ID\n" unless defined $id && $id =~ /\A[1-9][0-9]{0,9}\z/ && $id <= 2147483647;
                die "Missing $table code or name\n"
                    unless length($record->{code} // '') && length($record->{name} // '');
                for my $reference (grep { /_id\z/ } @columns) {
                    my $value = $record->{$reference};
                    die "Invalid $table reference\n" if defined $value && $value !~ /\A[1-9][0-9]*\z/;
                }
                if ($table eq 'ad') {
                    die "Invalid hash for ad $id\n" unless ($record->{hash} // '') =~ /\A[0-9a-f]{32}\z/;
                    die "Invalid destination for ad $id\n" unless
                        AdServer::Schema::Result::Ad->has_valid_destination($record->{url});
                }
                $insert->execute(@$record{@columns});
                $ids{$id} = $record;
            }
            if ($previous) {
                my @identity = $table eq 'ad' ? qw(hash campaign_id) : $table eq 'campaign' ? qw(code client_id) : qw(code);
                my $fields = join ', ', 'id', @identity;
                for my $old (@{ $previous->selectall_arrayref("SELECT $fields FROM $table", { Slice => {} }) }) {
                    my $record = $ids{$old->{id}} or die "Retain $table ID $old->{id} and disable it instead\n";
                    die "Identity changed for $table ID $old->{id}\n"
                        if grep { ($old->{$_} // '') ne ($record->{$_} // '') } @identity;
                }
            }
        }
        $dbh->commit;
        1;
    };
    my $error = $@;
    $dbh->rollback unless $ok;
    $dbh->disconnect;
    $previous->disconnect if $previous;
    die $error unless $ok;
    rename $path, $output or die "Install $output: $!\n";
}

1;
