# syntax=docker/dockerfile:1
FROM perl:5.42 AS base

WORKDIR /app

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY cpanfile ./cpanfile
COPY AdServer/cpanfile ./AdServer/cpanfile
RUN cpanm --notest \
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


FROM base AS catalogue
ARG CATALOGUE_INPUT_DIGEST=manual
USER root
COPY bin/catalogue ./bin/catalogue
COPY db/catalogue.sql ./db/catalogue.sql
RUN --mount=type=secret,id=catalogue,required=true \
    --mount=type=secret,id=history,required=true \
    --mount=type=secret,id=previous_catalogue,required=true \
    test -n "$CATALOGUE_INPUT_DIGEST" \
    && mkdir -p /catalogue \
    && bin/catalogue build /run/secrets/previous_catalogue /catalogue/catalogue.sqlite \
    && bin/catalogue build /run/secrets/catalogue /catalogue/catalogue.sqlite \
    && perl -IAdServer/lib -MAdServer::History -e 'AdServer::History->read(shift)' /run/secrets/history \
    && cp /run/secrets/history /catalogue/history.json \
    && chmod 0444 /catalogue/catalogue.sqlite /catalogue/history.json

FROM base AS sqlite-firestore
COPY --from=catalogue /catalogue /catalogue
ENV ADSERVER_STORAGE=sqlite-firestore \
    ADSERVER_CATALOGUE=/catalogue/catalogue.sqlite \
    ADSERVER_HISTORY_BASELINE=/catalogue/history.json

FROM base AS legacy
USER root
RUN apt-get update \
    && apt-get install -y --no-install-recommends libpq-dev \
    && rm -rf /var/lib/apt/lists/* \
    && cpanm --notest --mirror https://cpan.metacpan.org --mirror-only \
        --with-feature=pg --installdeps .
USER appuser
