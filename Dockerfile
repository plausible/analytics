# Ultra-lean static musl Rust build of Plausible CE (PostgreSQL only).
# Target: < 15 MB multi-arch image, < 6 MB idle RSS (>95% RAM reduction vs Elixir/BEAM).

# 1. Build Plausible JS tracker (master v3.2.2+) and 1:1 CE React UI.
FROM node:22-alpine AS web
WORKDIR /src
COPY tracker tracker
RUN mkdir -p priv/tracker/js priv/tracker/installation_support \
    && cd tracker && npm ci --no-audit --no-fund --ignore-scripts && node compile.js
COPY ui ui
RUN cd ui && npm ci --no-audit --no-fund && npm run build
RUN mkdir -p /static/data /static/sql \
    && cp -r /src/priv/tracker/js /static/tracker \
    && cp -r /src/ui/dist /static/ui

# 2. Build static musl Rust binary (default musl mallocng, opt-level="z", fat LTO, stripped).
FROM rust:1-alpine AS build
RUN apk add --no-cache musl-dev
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY crates crates
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --release --bin plausible-rs \
    && cp target/release/plausible-rs /plausible-rs \
    && ls -lh /plausible-rs

# 3. Bundle externalized data/SQL (0 bytes in binary .rodata) + default DB-IP country MMDB.
FROM alpine:3.21 AS assets
COPY --from=web /static /static
COPY crates/pl-db/sql /static/sql
COPY crates/pl-db/data/locations.tsv.gz /static/data/locations.tsv.gz
COPY crates/pl-ingest/data/ua_db.txt.gz /static/data/ua_db.txt.gz
COPY crates/pl-ingest/data/custom_sources.json /static/data/custom_sources.json
COPY crates/pl-ingest/data/ga4-source-categories.csv /static/data/ga4-source-categories.csv
COPY crates/pl-ingest/data/ref_inspector/referers.yml /static/data/referers.yml
COPY crates/plausible-server/assets/query-api-schema.json /static/data/query-api-schema.json
COPY crates/plausible-server/assets/favicon/referer_favicon_domains.json /static/data/referer_favicon_domains.json
RUN mkdir -p /geo /data /tmpdir && chmod 1777 /tmpdir && \
    for m in "$(date +%Y-%m)" "$(date -d "@$(( $(date +%s) - 2678400 ))" +%Y-%m)"; do \
      wget -q -O /tmp/c.mmdb.gz "https://download.db-ip.com/free/dbip-country-lite-$m.mmdb.gz" \
        && gunzip -c /tmp/c.mmdb.gz > /geo/dbip-country.mmdb && break; \
    done; rm -f /tmp/c.mmdb.gz; ls -la /geo
RUN printf '#!/bin/sh\nexec /plausible-rs "$@"\n' > /entrypoint.sh && chmod +x /entrypoint.sh

# Minimal static busybox (~1.2 MB) so legacy docker-compose commands (`sh -c "/entrypoint.sh ..."`)
# and cgroup/proc benchmark probes work without shipping a full OS userland.
FROM busybox:1.37-musl AS bb

FROM scratch
COPY --from=bb /bin /bin
COPY --from=build /plausible-rs /plausible-rs
COPY --from=assets /entrypoint.sh /entrypoint.sh
COPY --from=assets /geo /geo
COPY --from=assets /static /static
COPY --from=assets --chown=65534:65534 /data /var/lib/plausible
COPY --from=assets /tmpdir /tmp
USER 65534:65534
ENV PORT=8000 LISTEN_IP=0.0.0.0 PERSISTENT_CACHE_DIR=/var/lib/plausible STATIC_DIR=/static PL_DATA_DIR=/static/data PL_SQL_DIR=/static/sql PATH=/bin:/
EXPOSE 8000
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 CMD ["/plausible-rs", "healthcheck"]
CMD ["/plausible-rs", "serve"]
