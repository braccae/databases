# syntax=docker/dockerfile:1
#
# Hardened PostgreSQL 19 runtime image.
#
# Stage 1 installs PostgreSQL 19 and the available extensions from the PGDG
# apt repository on Debian trixie, builds DocumentDB (pg_documentdb_core,
# pg_documentdb, pg_documentdb_extended_rum and the DocumentDB gateway) from
# upstream source for PostgreSQL 19 (PGDG has no postgresql-19-documentdb
# package yet), and extracts a minimal runtime rootfs with collect-runtime.sh
# (ELF allowlist + recursive ldd resolution + ldd sweep).  Stage 2 is that
# rootfs on scratch: no shell utilities beyond what the entrypoint needs, no
# package manager, no docs.

# ---- builder ---------------------------------------------------------------
FROM debian:trixie-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive

# Upstream DocumentDB commit built for PostgreSQL 19 (main at 2026-12-16,
# extension version 1.4-0).  Override the commit to rebuild against a newer
# upstream snapshot.
ARG DOCUMENTDB_GIT_COMMIT=27aedcc60b0ef91a304bbed0cac28b3a2f18b312
ARG DOCUMENTDB_VERSION=1.4.0

# PGDG apt repository.  pguri and pgpdf have no Debian package for
# PostgreSQL 19 (they are not published in trixie-pgdg); every other requested
# extension is installed below.  DocumentDB itself is built from source as
# PGDG publishes postgresql-15..18-documentdb but no postgresql-19-documentdb.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && install -d /usr/share/postgresql-common/pgdg \
 && curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
        https://www.postgresql.org/media/keys/ACCC4CF8.asc \
 && printf '%s\n' \
        'deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main' \
        > /etc/apt/sources.list.d/pgdg.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
        postgresql-19 \
        postgresql-19-pgvector \
        postgresql-19-jsquery \
        postgresql-19-mysql-fdw \
        postgresql-19-cron \
        postgresql-19-postgis-3 \
        postgresql-server-dev-19 \
        build-essential \
        pkg-config \
        cmake \
        git \
        libicu-dev \
        libkrb5-dev \
        libssl-dev \
        libzstd-dev \
        pgagent \
        pgbackrest \
        dash \
        coreutils \
        tar \
 && rm -rf /var/lib/apt/lists/*

# Build DocumentDB for PostgreSQL 19.
#
# Upstream builds the three C extensions with PGXS (Makefiles in each
# component) plus three bundled C dependencies that are linked statically into
# the extension shared objects: libbson, Intel Decimal Math Library and PCRE2.
# Upstream's own setup scripts fetch and build those dependencies; all three
# are linked statically, so the image only needs the resulting .so files.
#
# The Rust gateway is a separate binary (upstream package name
# documentdb-gateway; Cargo binary documentdb_gateway) built with the pinned
# rust-toolchain.toml (Rust 1.97).
RUN mkdir -p /usr/src/documentdb \
 && curl -fsSL "https://github.com/documentdb/documentdb/archive/${DOCUMENTDB_GIT_COMMIT}.tar.gz" \
        | tar -xz --strip-components=1 -C /usr/src/documentdb

RUN set -eux; \
    export PATH=/usr/lib/postgresql/19/bin:$PATH; \
    export CLEANUP_SETUP=1; \
    export INSTALL_DEPENDENCIES_ROOT=/tmp/install_setup; \
    mkdir -p "$INSTALL_DEPENDENCIES_ROOT"; \
    cd /usr/src/documentdb; \
    MAKE_PROGRAM=cmake ./scripts/install_setup_libbson.sh; \
    ./scripts/install_setup_intel_decimal_math_lib.sh; \
    ./scripts/install_setup_pcre2.sh; \
    make -C pg_documentdb_core PG_CONFIG=/usr/lib/postgresql/19/bin/pg_config with_llvm=no; \
    make -C pg_documentdb PG_CONFIG=/usr/lib/postgresql/19/bin/pg_config with_llvm=no; \
    make -C pg_documentdb_extended_rum PG_CONFIG=/usr/lib/postgresql/19/bin/pg_config with_llvm=no; \
    make -C pg_documentdb_core PG_CONFIG=/usr/lib/postgresql/19/bin/pg_config with_llvm=no install; \
    make -C pg_documentdb PG_CONFIG=/usr/lib/postgresql/19/bin/pg_config with_llvm=no install; \
    make -C pg_documentdb_extended_rum PG_CONFIG=/usr/lib/postgresql/19/bin/pg_config with_llvm=no install

ENV RUSTUP_HOME=/opt/rustup \
    CARGO_HOME=/opt/cargo
ENV PATH=/usr/lib/postgresql/19/bin:/opt/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

RUN set -eux; \
    cd /usr/src/documentdb; \
    bash scripts/install_rustup.sh --install-toolchain; \
    cd /usr/src/documentdb/pg_documentdb_gw; \
    sed -i -E "s/^version = \".*\"/version = \"${DOCUMENTDB_VERSION}\"/" Cargo.toml; \
    CARGO_MANIFEST_DIR=/usr/src/documentdb/pg_documentdb_gw \
        cargo build --release -p documentdb_gateway; \
    install -m 0755 target/release/documentdb_gateway /usr/bin/documentdb-gateway; \
    strip /usr/bin/documentdb-gateway

COPY postgresql/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY postgresql/collect-runtime.sh /usr/local/bin/collect-runtime.sh
COPY postgresql/SetupConfiguration.json /usr/local/share/documentdb/SetupConfiguration.json
COPY postgresql/HostConfiguration.json /usr/local/share/documentdb/HostConfiguration.json

# Assemble /staging and fail the build if any ELF dependency is unresolved.
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/collect-runtime.sh \
 && /usr/local/bin/collect-runtime.sh /staging

# ---- runtime ---------------------------------------------------------------
FROM scratch

COPY --from=builder /staging /

ENV PATH=/usr/lib/postgresql/19/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LANG=C.UTF-8 \
    PGDATA=/var/lib/postgresql/data \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    DOCUMENTDB_TLS_STATE_DIR=/tmp/documentdb-gateway/tls

# Numeric uid/gid with a matching /etc/passwd entry (postgres).
USER 999:999

VOLUME ["/var/lib/postgresql/data"]
EXPOSE 5432 10260
STOPSIGNAL SIGINT

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
    CMD ["/usr/lib/postgresql/19/bin/pg_isready", "-U", "postgres", "-d", "postgres"]
# NOTE: podman's default OCI output format drops HEALTHCHECK; build with
# `--format docker` if you need it stored in the image metadata.

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
