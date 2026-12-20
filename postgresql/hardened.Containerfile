# syntax=docker/dockerfile:1
#
# Hardened PostgreSQL 19 runtime image.
#
# Stage 1 installs PostgreSQL 19 and the available extensions from the PGDG
# apt repository on Debian trixie and extracts a minimal runtime rootfs with
# collect-runtime.sh (ELF allowlist + recursive ldd resolution + ldd sweep).
# Stage 2 is that rootfs on scratch: no shell utilities beyond what the
# entrypoint needs, no package manager, no docs.

# ---- builder ---------------------------------------------------------------
FROM debian:trixie-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive

# PGDG apt repository.  pguri and pgpdf have no Debian package for
# PostgreSQL 19 (they are not published in trixie-pgdg); every other requested
# extension is installed below.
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
        pgagent \
        pgbackrest \
        dash \
        coreutils \
        tar \
 && rm -rf /var/lib/apt/lists/*

COPY postgresql/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY postgresql/collect-runtime.sh /usr/local/bin/collect-runtime.sh

# Assemble /staging and fail the build if any ELF dependency is unresolved.
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/collect-runtime.sh \
 && /usr/local/bin/collect-runtime.sh /staging

# ---- runtime ---------------------------------------------------------------
FROM scratch

COPY --from=builder /staging /

ENV PATH=/usr/lib/postgresql/19/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LANG=C.UTF-8 \
    PGDATA=/var/lib/postgresql/data \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

# Numeric uid/gid with a matching /etc/passwd entry (postgres).
USER 999:999

VOLUME ["/var/lib/postgresql/data"]
EXPOSE 5432
STOPSIGNAL SIGINT

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
    CMD ["/usr/lib/postgresql/19/bin/pg_isready", "-U", "postgres", "-d", "postgres"]
# NOTE: podman's default OCI output format drops HEALTHCHECK; build with
# `--format docker` if you need it stored in the image metadata.

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
