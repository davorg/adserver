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
