use utf8;
package AdServer::Schema;

# Created by DBIx::Class::Schema::Loader
# DO NOT MODIFY THE FIRST PART OF THIS FILE

use Moose;
use MooseX::MarkAsMethods autoclean => 1;
extends 'DBIx::Class::Schema';

__PACKAGE__->load_namespaces;


# Created by DBIx::Class::Schema::Loader v0.07051 @ 2023-11-27 16:03:38
# DO NOT MODIFY THIS OR ANYTHING ABOVE! md5sum:CIK1fdgHpO6iBswgZvQqBw

sub get_schema {
  if (($ENV{ADSERVER_STORAGE} // '') eq 'sqlite-firestore') {
    return shift->open_catalogue($ENV{ADSERVER_CATALOGUE});
  }
  die "Unsupported ADSERVER_STORAGE\n" if length($ENV{ADSERVER_STORAGE} // '');

  my @errors;
  foreach (qw[ADSERVER_DB_HOST ADSERVER_DB_NAME ADSERVER_DB_USER ADSERVER_DB_PASS]) {
    push @errors, $_ unless defined $ENV{$_};
  }

  if (@errors) {
    die 'Please set the following environment variables: ',
        join(', ', @errors), "\n";
  }

  my $driver = $ENV{ADSERVER_DB_DRIVER} // 'mysql';
  die "Unsupported ADSERVER_DB_DRIVER: $driver\n"
    unless $driver eq 'mysql' || $driver eq 'Pg';

  my $dsn = "dbi:$driver:host=$ENV{ADSERVER_DB_HOST};database=$ENV{ADSERVER_DB_NAME}";
  if ($ENV{ADSERVER_DB_PORT}) {
    $dsn .= ";port=$ENV{ADSERVER_DB_PORT}";
  }

  my $attrs = $driver eq 'Pg'
    ? { quote_char => '"', on_connect_do => ["SET TIME ZONE 'UTC'"] }
    : { mysql_enable_utf8 => 1, quote_char => '`' };

  if ($driver eq 'Pg') {
    my $sslmode = $ENV{PGSSLMODE} // 'verify-full';
    die "Unsupported PGSSLMODE for AdServer\n"
      unless $sslmode =~ /\A(?:require|verify-full|verify-ca)\z/;
    $dsn .= ";sslmode=$sslmode";
  }

  my $sch = __PACKAGE__->connect(
    $dsn, $ENV{ADSERVER_DB_USER}, $ENV{ADSERVER_DB_PASS}, $attrs,
  );

  # For caching.
  $DBIx::Class::ResultSourceHandle::thaw_schema = $sch;

  return $sch;
}

sub open_catalogue {
  my ($class, $path) = @_;
  die "Set ADSERVER_CATALOGUE to an existing SQLite catalogue\n"
    unless defined $path && -f $path;
  require DBD::SQLite::Constants;
  return $class->connect("dbi:SQLite:dbname=$path", '', '', {
    quote_char => '"',
    sqlite_unicode => 1,
    sqlite_open_flags => DBD::SQLite::Constants::SQLITE_OPEN_READONLY(),
  });
}

# You can replace this text with custom code or comments, and it will be preserved on regeneration
__PACKAGE__->meta->make_immutable(inline_constructor => 0);
1;
