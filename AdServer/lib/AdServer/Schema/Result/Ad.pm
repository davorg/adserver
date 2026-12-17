use utf8;
package AdServer::Schema::Result::Ad;

# Created by DBIx::Class::Schema::Loader
# DO NOT MODIFY THE FIRST PART OF THIS FILE

=head1 NAME

AdServer::Schema::Result::Ad

=cut

use strict;
use warnings;

use Moose;
use MooseX::NonMoose;
use MooseX::MarkAsMethods autoclean => 1;
extends 'DBIx::Class::Core';

=head1 COMPONENTS LOADED

=over 4

=item * L<DBIx::Class::InflateColumn::DateTime>

=back

=cut

__PACKAGE__->load_components("InflateColumn::DateTime");

=head1 TABLE: C<ad>

=cut

__PACKAGE__->table("ad");

=head1 ACCESSORS

=head2 id

  data_type: 'integer'
  is_nullable: 0

=head2 code

  data_type: 'varchar'
  is_nullable: 0
  size: 255

=head2 name

  data_type: 'varchar'
  is_nullable: 0
  size: 255

=head2 url

  data_type: 'varchar'
  is_nullable: 0
  size: 2048

=head2 image

  data_type: 'varchar'
  is_nullable: 1
  size: 255

=head2 heading

  data_type: 'varchar'
  is_nullable: 0
  size: 255

=head2 body_text

  data_type: 'text'
  is_nullable: 0

=head2 hash

  data_type: 'char'
  is_nullable: 0
  size: 32

=head2 campaign_id

  data_type: 'integer'
  is_foreign_key: 1
  is_nullable: 1

=head2 is_live

  data_type: 'smallint'
  default_value: 1
  is_nullable: 1

=head2 display_url

  data_type: 'varchar'
  is_nullable: 1
  size: 255

=cut

__PACKAGE__->add_columns(
  "id",
  { data_type => "integer", is_nullable => 0 },
  "code",
  { data_type => "varchar", is_nullable => 0, size => 255 },
  "name",
  { data_type => "varchar", is_nullable => 0, size => 255 },
  "url",
  { data_type => "varchar", is_nullable => 0, size => 2048 },
  "image",
  { data_type => "varchar", is_nullable => 1, size => 255 },
  "heading",
  { data_type => "varchar", is_nullable => 0, size => 255 },
  "body_text",
  { data_type => "text", is_nullable => 0 },
  "hash",
  { data_type => "char", is_nullable => 0, size => 32 },
  "campaign_id",
  { data_type => "integer", is_foreign_key => 1, is_nullable => 1 },
  "is_live",
  { data_type => "smallint", default_value => 1, is_nullable => 1 },
  "display_url",
  { data_type => "varchar", is_nullable => 1, size => 255 },
);

=head1 PRIMARY KEY

=over 4

=item * L</id>

=back

=cut

__PACKAGE__->set_primary_key("id");

=head1 UNIQUE CONSTRAINTS

=head2 C<ad_campaign_id_code_key>

=over 4

=item * L</campaign_id>

=item * L</code>

=back

=cut

__PACKAGE__->add_unique_constraint("ad_campaign_id_code_key", ["campaign_id", "code"]);

=head2 C<ad_hash_key>

=over 4

=item * L</hash>

=back

=cut

__PACKAGE__->add_unique_constraint("ad_hash_key", ["hash"]);

=head1 RELATIONS

=head2 campaign

Type: belongs_to

Related object: L<AdServer::Schema::Result::Campaign>

=cut

__PACKAGE__->belongs_to(
  "campaign",
  "AdServer::Schema::Result::Campaign",
  { id => "campaign_id" },
  {
    is_deferrable => 0,
    join_type     => "LEFT",
    on_delete     => "NO ACTION",
    on_update     => "NO ACTION",
  },
);

=head2 clicks

Type: has_many

Related object: L<AdServer::Schema::Result::Click>

=cut

__PACKAGE__->has_many(
  "clicks",
  "AdServer::Schema::Result::Click",
  { "foreign.ad_id" => "self.id" },
  { cascade_copy => 0, cascade_delete => 0 },
);

=head2 impressions

Type: has_many

Related object: L<AdServer::Schema::Result::Impression>

=cut

__PACKAGE__->has_many(
  "impressions",
  "AdServer::Schema::Result::Impression",
  { "foreign.ad_id" => "self.id" },
  { cascade_copy => 0, cascade_delete => 0 },
);


# Created by DBIx::Class::Schema::Loader v0.07053 @ 2026-12-11 14:18:10
# DO NOT MODIFY THIS OR ANYTHING ABOVE! md5sum:0Th+FtRA39n1RjHCcafJUw

use Data::Printer;
use Digest::MD5 'md5_hex';
use Crypt::URandom qw(urandom);
use URI;

# Schema::Loader does not detect PostgreSQL identity columns as auto-incrementing.
__PACKAGE__->add_columns('+id' => { is_auto_increment => 1 });

around insert => sub {
  warn np @_;

  my $orig = shift;
  my $self = shift;

  die "Ad destination must be an absolute HTTP or HTTPS URL\n"
    unless $self->has_valid_destination;

  unless ($self->hash) {
    my $sch = $self->result_source->schema;
    my $campaign = $sch->resultset('Campaign')->find($self->campaign_id);
    my $client = $campaign->client;

    my $string = $client->code . ':' . $campaign->code . ':' . $self->code;
    $self->hash(md5_hex($string));
  }

  $self->$orig(@_);
};

sub has_valid_destination {
  my ($self, $url) = @_;
  $url = $self->url unless @_ > 1;
  return 0 unless defined $url && $url =~ m{\Ahttps?://}i;
  return 0 if $url =~ /[\x00-\x20\x7f\\]/;
  my $uri = URI->new($url);
  return 0 unless defined $uri->host && length $uri->host;
  return 1;
}

around update => sub {
  my ($orig, $self, $changes, @rest) = @_;
  my $url = $changes && exists $changes->{url} ? $changes->{url} : $self->url;
  die "Ad destination must be an absolute HTTP or HTTPS URL\n"
    unless $self->has_valid_destination($url);
  return defined $changes ? $self->$orig($changes, @rest) : $self->$orig;
};

sub redirect_url {
  my ($self, $referer) = @_;
  my $uri = URI->new($self->url);
  my %existing = $uri->query_form;
  my $source = 'adserver';
  if (defined $referer && $referer =~ m{\Ahttps?://}i) {
    my $host = URI->new($referer)->host;
    if (defined $host && $host =~ /\A[a-z0-9-]+(?:\.[a-z0-9-]+)*\.?\z/i) {
      $source = lc $host;
      $source =~ s/\.\z//;
      $source =~ s/\Awww\.//;
    }
  }
  my @tags = (
    [utm_source => $source],
    [utm_medium => 'display'],
  );
  my $campaign = $self->campaign;
  if ($campaign) {
    my $client = $campaign->client;
    my $code = $client ? $client->code . '-' . $campaign->code : $campaign->code;
    push @tags, [utm_campaign => $code];
  }
  push @tags, [utm_content => $self->code];

  my @missing = map { @$_ } grep { !exists $existing{$_->[0]} } @tags;
  return $self->url unless @missing;

  # Encode the new tags separately to preserve the existing query as written.
  my $added = URI->new('');
  $added->query_form(@missing);
  $uri->query(join '&', grep { defined && length } ($uri->query, $added->query));
  return $uri->as_string;
}

sub effective_display_url {
  my $self = shift;

  my $override = $self->display_url;
  return $override if defined $override && $override =~ /\S/;

  my $display_url = $self->url;

  # Remove https://
  $display_url =~ s|^https?://||;
  # Remove trailing fragment
  $display_url =~ s|#[-\w]+$||;
  # Remove trailing slash
  $display_url =~ s|/$||;

  return $display_url;
}

sub serve {
  my $self = shift;
  my ($request, $record_impression) = @_;

  my $token = unpack('H*', urandom(16));
  my $metadata = {
    ip_addr    => ($request->remote_address // 'Unknown address'),
    user_agent => ($request->user_agent // 'Unknown UA'),
    referer    => ($request->referer // 'Unknown referer'),
  };
  if ($record_impression) {
    $record_impression->($token, $self->id, $metadata);
  } else {
    $self->add_to_impressions({ token => $token, %$metadata });
  }

  return [
    'standard',
    {
      request => $request,
      ad      => $self,
      impression_token => $token,
    },
    {
      layout => undef
    },
  ]
}

# You can replace this text with custom code or comments, and it will be preserved on regeneration
__PACKAGE__->meta->make_immutable;
1;
