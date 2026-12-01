FROM perl:5.42

WORKDIR /app

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        libpq-dev ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY cpanfile ./cpanfile
COPY AdServer/cpanfile ./AdServer/cpanfile
RUN cpanm --notest --without-test \
    --mirror https://cpan.metacpan.org --mirror-only \
    --with-configure --installdeps .

COPY AdServer ./AdServer

ENV DANCER_ENVIRONMENT=cloud_run \
    PLACK_ENV=production \
    PORT=8080 \
    WORKERS=2

RUN useradd --system --uid 10001 --no-create-home appuser
USER appuser

EXPOSE 8080
CMD ["sh", "-c", "exec starman --listen \"0.0.0.0:${PORT:-8080}\" --workers \"${WORKERS:-2}\" --preload-app AdServer/bin/app.psgi"]
