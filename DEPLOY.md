# Deploy AdServer to Google Cloud Run

This follows the same local two-script build/deploy interface as
[davorg/api-proxy](https://github.com/davorg/api-proxy).
It intentionally does not yet install GitHub Actions workflows; the initial
migration is a manual deployment.

## Requirements

* Google Cloud project `dave-web-apps`, Artifact Registry `containers` in
  `europe-west1`, Docker, gcloud, Perl, and Git.
* A runtime account named `adserver-run@dave-web-apps.iam.gserviceaccount.com`.
  The account requires `roles/secretmanager.secretAccessor` on the three secrets.
* Secret Manager secrets with numeric versions: `adserver-neon-host`,
  `adserver-neon-user`, `adserver-neon-password`.
  Use the **direct** Neon PostgreSQL host rather than the pooled hostname;
  the password must be rotated after having been disclosed.
* The PostgreSQL database already migrated with `bin/migrate-to-pg`.
* Copy the production images from faith into
  `AdServer/public/images/client/` before building. That directory is
  deliberately Git-ignored. It is included in the Docker build context and
  image; keep it in the checkout on the build machine. Do not commit images.

The image uses Perl 5.42, installs all runtime dependencies from
`AdServer/cpanfile`, runs Starman as a non-root user on `$PORT`, and logs to
Cloud Run stdout/stderr. `DANCER_ENVIRONMENT=cloud_run` selects that configuration.

## Build

```sh
git pull
chmod +x bin/build_container bin/deploy_container
PROJECT_ID=dave-web-apps REGION=europe-west1 bin/build_container
```

Build tags are `VERSION-COMMIT`, using `AdServer/lib/AdServer.pm`'s
`$VERSION`; the build also writes the immutable image digest to
`image_ref.txt`. There is no automatic provisioning of Artifact Registry.

## Deploy

Set up the service account and Secret Manager secret versions first. The
deployment defaults to public access, two Starman workers, concurrency 2,
512 MiB memory, one CPU, zero minimum and three maximum instances.

```sh
PROJECT_ID=dave-web-apps REGION=europe-west1 bin/deploy_container
```

The deploy script reads `image_ref.txt`, deploys the immutable image digest
and writes `service_url.txt`. Override `IMAGE_REF` to roll back to an
existing digest. Optional overrides mirror api-proxy: `AR_REPO`, `IMAGE_NAME`,
`SERVICE_NAME`, `RUNTIME_SERVICE_ACCOUNT`, `WORKERS`, `CONCURRENCY`,
`MEMORY`, `MIN_INSTANCES`, `MAX_INSTANCES`, `ALLOW_UNAUTH`,
`DB_PASSWORD_SECRET`, `DB_PASSWORD_SECRET_VERSION`,
`DB_HOST_SECRET`, `DB_HOST_SECRET_VERSION`,
`DB_USER_SECRET`, `DB_USER_SECRET_VERSION`, `DB_NAME`.

Cloud Run receives `ADSERVER_DB_DRIVER=Pg`, port 5432,
`PGSSLMODE=verify-full` and database credentials via Secret Manager.
No credentials are committed or included in the image.

## Smoke test and cutover

First verify the assigned HTTPS Cloud Run URL and a static client image,
the dashboard and one advert request. The last request **writes** an
impression to Neon. Exercise a click redirect and verify linked IDs.
Do not switch the domain until these tests pass.

At final cutover, stop writes to the old MariaDB service, reconcile
the records added since the initial snapshot (e.g. perform a fresh
migration using a clean Neon schema), and only then point the custom
domain at Cloud Run. Do **not** truncate production Neon tables while a
Cloud Run instance is writing into them.

## Notes

The image build includes only local image assets, not the databases or .env.
If a build from a clean checkout reports missing client images, copy them
over from faith before building. The existing PHP-era dispatchers are
included but not used by the Starman entry point.

The `AdServer/cpanfile` dependency list had previously omitted runtime
modules. This container is the first clean-environment dependency test;
if a module is missing during build, add it to the cpanfile rather than
installing it manually.

## SQLite catalogue and Firestore

Use the opt-in `sqlite-firestore` mode for the new runtime. Cloud Run and
Artifact Registry can stay in `dave-web-apps` while Firestore is in a dedicated
project. Use a Standard edition, Native-mode `(default)` database in
`europe-west1` to match the service region. Confirm its eligibility and actual
usage in the target project. The current free allowance is 20,000 document
writes and 50,000 reads per day, resetting around midnight Pacific time, and
1 GiB of storage. At 2,000 impressions per day, tracking needs about 6,000
writes per day plus three per click. Monitor operation counts, storage, latency
and tracking failure logs. The [Firestore pricing page](https://cloud.google.com/firestore/pricing)
lists the current allowances and regional rates.

Grant `roles/datastore.user` in the Firestore project to the Cloud Run service
account from the Cloud Run project. The application fetches access tokens from
the Cloud Run metadata service and uses HTTPS. After the Firestore project
exists, enable the API, create the database, and grant the runtime identity
access. Keep the Firestore project separate from the Cloud Run project in
these commands.

```sh
export ADSERVER_FIRESTORE_PROJECT=davorg-adserver # use the actual project ID
gcloud services enable firestore.googleapis.com --project "$ADSERVER_FIRESTORE_PROJECT"
gcloud firestore databases create --project "$ADSERVER_FIRESTORE_PROJECT" \
  --database='(default)' --location=europe-west1 --type=firestore-native \
  --edition=standard --delete-protection
gcloud projects add-iam-policy-binding "$ADSERVER_FIRESTORE_PROJECT" \
  --member='serviceAccount:adserver-run@dave-web-apps.iam.gserviceaccount.com' \
  --role=roles/datastore.user

for collection in impressions clicks totals; do
  gcloud firestore indexes fields update '*' --project "$ADSERVER_FIRESTORE_PROJECT" \
    --database='(default)' --collection-group="$collection" --disable-indexes
done
gcloud firestore indexes fields update counts --project "$ADSERVER_FIRESTORE_PROJECT" \
  --database='(default)' --collection-group=days --disable-indexes
```

These overrides match [db/firestore.indexes.json](db/firestore.indexes.json).
They exempt raw event fields and the daily counter map. Direct lookups and
daily range queries use document names. See
[Firestore IAM roles](https://cloud.google.com/firestore/docs/security/iam)
for the runtime permissions.

The build needs the edited catalogue, last deployed catalogue, and aggregate
historical summary. On the first build the two catalogue paths can point to
the same export. BuildKit passes all three as build secrets. The final image
contains the read-only SQLite file, aggregate summary, and the existing client
images. Keep the original catalogue source and aggregate summary private. Raw
events, tokens, SQL dumps and credentials belong outside the build context.

```sh
export PROJECT_ID=dave-web-apps
export REGION=europe-west1
export ADSERVER_STORAGE=sqlite-firestore
export ADSERVER_FIRESTORE_PROJECT=davorg-adserver # use the actual project ID
export CATALOGUE_SOURCE=/private/catalogue.json
export CATALOGUE_PREVIOUS=/private/last-deployed-catalogue.json
export HISTORY_BASELINE=/private/history.json
bin/build_container
NO_TRAFFIC=1 bin/deploy_container
```

Cloud Run keeps explicit revision assignments across deploys. A routine
deploy follows the new revision when production traffic targets the latest
revision. After verifying a staged revision, check that it is the latest
ready revision, then promote it and restore automatic routing for later
routine releases.

```sh
gcloud run services describe adserver --project="$PROJECT_ID" --region="$REGION" \
  --format='yaml(status.latestReadyRevisionName,status.traffic)'
gcloud run services update-traffic adserver --project="$PROJECT_ID" --region="$REGION" \
  --to-latest
```

Use a distinct service and Firestore database/project for synthetic staging.
For an isolated Cloud Run test service, set `SERVICE_NAME` explicitly and
`ALLOW_UNAUTH=false`. Use an identity token to test its tagged or service URL.
The build and deployment scripts write the image digest and service URL in
the usual files. Record the old revision, digest, traffic configuration, and
secret versions before creating the new revision. `bin/deploy_container`
removes the Neon variables and secret bindings from the new revision. Old
revision configuration stays available for rollback.

### Archive and initial migration

Install the PostgreSQL feature and ensure `pg_dump` is at least as new as the
source's PostgreSQL major version. Set standard libpq variables for a direct
Neon connection with TLS verification. Use a private working directory
outside the Docker context or under the Git-ignored `.adserver-private/`.
The export opens a single repeatable-read snapshot shared by the summary,
catalogue, token capture, and plain SQL dump.

```sh
umask 077
bin/archive-pg --preflight
bin/archive-pg --output /private/neon-initial
(cd /private/neon-initial && sha256sum --check SHA256SUMS)
```

`database.sql` is a plain, portable PostgreSQL dump. It omits deployment-role
ownership and grants. The archive retains the unmodified `pg_dump` output in
`database.neon.sql.gz`. Use an isolated, empty PostgreSQL database for a restore
rehearsal. Verify catalogue and event row counts and linked click counts from
the restored data against the archive. Save the bundle in operator-controlled
private storage, such as S3 with public access blocked and encryption enabled.

```sh
PGDATABASE=adserver_restore psql -X --single-transaction \
  -v ON_ERROR_STOP=1 -f /private/neon-initial/database.sql
```

The production cutover starts with an empty Firestore database. Historical
events and their tokens stay in the private archive. The final `history.json`
provides historical dashboard counts. If someone clicks an ad served before
cutover, the click is counted and redirected with the fallback
`utm_source=adserver` where the destination has no existing UTM source. New ads
carry tokens that resolve to their Firestore impressions.

### Cutover rehearsal and switch

1. Rehearse in an isolated Cloud Run service and Firestore database. Test an
   old token that Firestore has never seen, an immediate click on a newly
   served ad, repeated clicks, a disabled parent, and activity before and
   after the cutover on the same UTC day. Check that the old token redirects
   and increments clicks with no linked impression. Exercise images, the
   dashboard, and the Firestore failure paths.
2. Take a read-only catalogue and history snapshot while Neon is serving.
   Run `bin/backup-neon --summary-only --output /private/neon-cutover-initial
   --live-from YYYY-MM-DD` with the intended first live UTC date. Use its
   `catalogue.json` and `history.json` to build an image and deploy a candidate
   revision with zero traffic. Keep the legacy revision available for rollback.
3. After operator sign-off, route traffic directly to the candidate. Exercise
   an advert, its click, an old link, a client image, and both dashboard routes.
   Verify new events reach Firestore and the new revision uses no Neon
   credentials. Dashboard counts may briefly lag for PostgreSQL events
   committed after the initial snapshot.
4. Let the previous revision drain for its request timeout and confirm Neon
   writes have stopped. Take a second summary snapshot using the same
   `--live-from` date. Compare the daily counts by UTC day and ad, including
   the unassigned bucket. If the history or catalogue changed, deploy a
   follow-up revision with the final baseline. Both new revisions use the
   same Firestore store, so their live events appear once.
5. Take the final private archive whenever convenient after Neon writes have
   stopped. With libpq settings exported or the checkout's local `neon` shell
   configuration available, run:

   ```sh
   bin/backup-neon --output ".adserver-private/neon-final-$(date -u +%Y%m%dT%H%M%SZ)"
   ```

   The wrapper uses the direct Neon host and verifies TLS. Check the printed
   backup directory with `sha256sum --check SHA256SUMS` from inside it.
   Retain the legacy revision, Neon, and the final private archive until a
   separate retirement sign-off.

### Rollback

Before routing traffic back to the legacy revision, freeze writes and drain
Firestore writers using the same method as at cutover. Export raw Firestore
events by document name from the drained database. Export every live document
from this deployment, including the cutover day. The replay file contains
events from the live impression and click collections.

```sh
bin/export-firestore-events --operator-adc --output /private/firestore-live.ndjson
bin/replay-firestore-events --input /private/firestore-live.ndjson \
  --confirm-target "$PGDATABASE"
```

Run replay against a disposable restored copy first. PostgreSQL must have the
current catalogue IDs and URLs, including any ads added or edited after
cutover. The replay preserves event timestamps and metadata, imports impressions
before linking clicks against either historical or new impression tokens,
and uses a PostgreSQL click-ID ledger so reruns do not duplicate clicks.
A conflicting payload, missing linked impression, or unknown ad aborts the
transaction. Check restored counts by UTC day and ad and verify a click with a
token issued by the Firestore revision before routing traffic back. Retain
the frozen Firestore dataset and the replay export. A later forward cutover needs
a fresh event-store namespace and a new reconciled PostgreSQL baseline so
replayed events enter reports only once.
