# Database Container Images

A collection of database container images: bootc-based images for bootable deployments and, for PostgreSQL, a hardened runtime image for regular container use.

## Overview

This repository contains Containerfiles for building database images for multiple systems. Each database has a bootc variant that extends [braccae/alma](https://github.com/braccae/alma-bootc); PostgreSQL additionally ships a hardened, runtime-only variant built on `scratch`.

## Available Database Images

- **PostgreSQL** ✅ (bootc + hardened, PostgreSQL 19, with DocumentDB on the hardened image)
- **MariaDB** ✅ (bootc)
- **InfluxDB 3 Core** ✅ (bootc)
- **MongoDB** ❌ removed - the hardened PostgreSQL image provides the MongoDB-compatible DocumentDB API instead

## Tags

| Image | Tag | Variant |
| --- | --- | --- |
| `ghcr.io/braccae/postgresql` | `latest`, `hard` | hardened |
| | `bootc` | bootc |
| `ghcr.io/braccae/mariadb` | `latest`, `bootc` | bootc |
| `ghcr.io/braccae/influxdb` | `latest`, `bootc` | bootc |

`sha-<short>` and date tags are published alongside the primary tags.

## Quick Start

### Building

```bash
# PostgreSQL
podman build -f postgresql/bootc.Containerfile -t postgresql-bootc:latest .
podman build --format docker -f postgresql/hardened.Containerfile -t postgresql-hard:latest .

# MariaDB / InfluxDB
podman build -f mariadb/bootc.Containerfile -t mariadb-bootc:latest .
podman build -f influxdb/bootc.Containerfile -t influxdb-bootc:latest .
```

### Running the hardened PostgreSQL image

```bash
podman run -d --name postgres \
  --read-only --cap-drop=ALL --security-opt=no-new-privileges \
  --tmpfs /run --tmpfs /tmp \
  -v pgdata:/var/lib/postgresql/data \
  -e PG_PASSWORD=change-me \
  -e PG_SHARED_BUFFERS=2GB \
  -e PG_CONF_AUTOVACUUM_VACUUM_SCALE_FACTOR=0.05 \
  -p 5432:5432 \
  -p 10260:10260 \
  postgresql-hard:latest
```

The entrypoint initializes the data directory on first start and starts the server as the non-root `postgres` user. `max_connections` defaults to `300` in both the hardened and bootc images; override it with `PG_MAX_CONNECTIONS` or `PG_CONF_MAX_CONNECTIONS` (or an explicit `max_connections` in a static config file).

#### Configuration via environment

Any `PG_CONF_<GUC>` variable is passed to the server as `-c <guc>=<value>` (the suffix is lowercased), so the full PostgreSQL setting surface is available without rebuilding the image:

```bash
PG_CONF_WORK_MEM=16MB
PG_CONF_EFFECTIVE_CACHE_SIZE=6GB
PG_CONF_AUTOVACUUM_MAX_WORKERS=5
PG_CONF_VACUUM_COST_DELAY=2ms
```

Curated aliases: `PG_SHARED_BUFFERS`, `PG_MAX_CONNECTIONS`, `PG_WORK_MEM`, `PG_MAINTENANCE_WORK_MEM`, `PG_EFFECTIVE_CACHE_SIZE`, `PG_WAL_BUFFERS`, `PG_AUTOVACUUM`, `PG_AUTOVACUUM_MAX_WORKERS`, `PG_AUTOVACUUM_NAPTIME`.

Other supported variables: `PG_INITDB_OPTS` (first initialization), `PG_PASSWORD` (superuser password, enables scram host auth), `PG_CONFIG_FILE` and `PG_CONF_DIR` (mount static configuration).

Invalid setting names or values fail fast at startup with a clear error.

### DocumentDB (MongoDB-compatible API)

The hardened image ships [DocumentDB](https://github.com/documentdb/documentdb), the
open-source MongoDB-compatible document database built on PostgreSQL. DocumentDB has
three components, all included:

- `pg_documentdb_core` (`documentdb_core` extension) - BSON data type and core support.
- `pg_documentdb` (`documentdb` extension) - the DocumentDB API surface.
- `pg_documentdb_extended_rum` (`documentdb_extended_rum` extension) - extended RUM index
  support used by DocumentDB.
- `documentdb-gateway` (`/usr/bin/documentdb-gateway`) - the Rust gateway that translates
  the MongoDB wire protocol into PostgreSQL queries. It listens on port **10260** by
  default and is a separate process from PostgreSQL.

PGDG does not publish a `postgresql-19-documentdb` package (only PostgreSQL 15-18), so
the extensions and gateway are built from upstream source in the builder stage. The
build pins `https://github.com/documentdb/documentdb` commit
`27aedcc60b0ef91a304bbed0cac28b3a2f18b312` (main as of 2026-12-16, extension version
`1.4-0`, gateway version stamped `1.4.0`). PostgreSQL 19 support is upstream's
`REL_19_STABLE` work (upstream issue #848); the build uses the same bundled dependency
scripts as upstream (`libbson` 1.28.0, Intel Decimal Math Library
`applied/2.0u3-1`, PCRE2 10.49, linked statically into the extension libraries) and
Rust 1.97 from `rust-toolchain.toml`.
The image also includes the extensions required by `documentdb.control`: `pg_cron`,
`postgis` 3, `pgvector` and `tsm_system_rows` (from `postgresql-19`).

#### PostgreSQL configuration defaults

When neither `PG_CONFIG_FILE` nor `PG_CONF_DIR` is set, the entrypoint passes these
defaults to the server unless overridden with `PG_CONF_<GUC>` (or the curated aliases):

- `max_connections = 300`
- `shared_preload_libraries = 'pg_cron,pg_documentdb_core,pg_documentdb,pg_documentdb_extended_rum'`
  - merged with any `shared_preload_libraries` already configured in `$PGDATA`.
  If you set `PG_CONF_SHARED_PRELOAD_LIBRARIES` yourself, include those four libraries.
- `cron.database_name = 'postgres'`
- `cron.use_background_workers = on`
- `documentdb.enableBackgroundWorker = true`
- `documentdb.enableBackgroundWorkerJobs = true`
- `documentdb.indexBuildsScheduledOnBgWorker = false`
- `documentdb.localhost_connection_string = 'host=/var/run/postgresql'`
- `documentdb.rum_library_load_option = 'require_documentdb_extended_rum'`

Nothing is written into the data directory; the settings are passed as `-c` arguments, so
existing PostgreSQL 19 clusters remain compatible.

#### Enabling the extension and gateway

After the container is running, create the extension in the `postgres` database and create
a MongoDB-style admin user:

```bash
# 1. Create the DocumentDB extension (CASCADE also creates documentdb_core, pg_cron,
#    tsm_system_rows, vector and postgis).
podman exec postgres psql -U postgres -d postgres \
  -c 'CREATE EXTENSION documentdb CASCADE;'

# Optional: enable the extended RUM index access method.
# podman exec postgres psql -U postgres -d postgres \
#   -c 'CREATE EXTENSION documentdb_extended_rum;'

# 2. Create the first DocumentDB admin user.
podman exec postgres psql -U postgres -d postgres \
  -c "SELECT documentdb_api.create_user('{\"createUser\":\"admin\",\"pwd\":\"change-me\",\"roles\":[{\"role\":\"readWriteAnyDatabase\",\"db\":\"admin\"},{\"role\":\"clusterAdmin\",\"db\":\"admin\"}]}');"
```

Start the gateway in the container:

```bash
podman exec -d postgres /usr/bin/documentdb-gateway run
```

The gateway requires the `documentdb` extension to be installed in the database it connects
to. It reads `/etc/documentdb/gateway/SetupConfiguration.json` by default (also shipped in
the image), connects to PostgreSQL through the local Unix socket
`/var/run/postgresql:5432` as the current OS user / role `postgres` using passwordless
peer/trust authentication, connects to the `postgres` database, and listens on `:10260`.
Upstream's gateway only supports passwordless local Unix-socket connections to PostgreSQL
(it rejects password-bearing URLs and `PGPASSWORD`).

The entrypoint starts only PostgreSQL; the gateway is a separate process (as in upstream's
systemd unit) and is started with `podman exec` or by running it in your own supervisor.
The shell command used by the image is `/usr/bin/documentdb-gateway run` (it also supports
`--check`, `--version` and `run --config <path>`).

Gateway environment variables (all optional; defaults are in the shipped JSON config):

| Variable | Default / effect |
| --- | --- |
| `DOCUMENTDB_LISTEN_ADDR` | `:10260` (all interfaces); `127.0.0.1:10260` for loopback only |
| `DOCUMENTDB_TLS_STATE_DIR` | `/tmp/documentdb-gateway/tls` (self-signed cert/key storage; image default is writable on a read-only rootfs) |
| `DOCUMENTDB_TLS_CERT_FILE` / `DOCUMENTDB_TLS_KEY_FILE` | use an explicit TLS certificate/key instead of auto-generation |
| `DOCUMENTDB_PG_URL_FILE` | path to a file containing `postgresql://postgres@/postgres?host=/var/run/postgresql&port=5432`; overrides the socket/user/database from the JSON config (must not contain a password) |
| `DOCUMENTDB_LOG_LEVEL` | `info` |

The gateway generates a self-signed TLS certificate and accepts both TLS and plaintext
connections (`EnforceTls: false` in the shipped config); set `"EnforceTls": true` in the
configuration file to require TLS. Check the gateway configuration with
`podman exec postgres /usr/bin/documentdb-gateway --check` or `--version`.

Connect with a MongoDB client:

```bash
mongosh 'mongodb://admin:change-me@localhost:10260/?tls=true&tlsAllowInvalidCertificates=true'
```

The gateway's default configuration file lives at
`/etc/documentdb/gateway/SetupConfiguration.json`; a custom one can be passed with
`/usr/bin/documentdb-gateway run --config /path/to/config.json`. The gateway logs to
stdout/stderr (container logs when started by the entrypoint).

## Project Structure

```
.
├── postgresql/
│   ├── bootc.Containerfile         # bootc image definition
│   ├── hardened.Containerfile      # hardened runtime image definition
│   ├── entrypoint.sh               # hardened runtime entrypoint
│   ├── collect-runtime.sh          # runtime-exact rootfs collector (ldd closure)
│   ├── SetupConfiguration.json     # DocumentDB gateway default configuration
│   ├── HostConfiguration.json      # DocumentDB gateway dynamic host configuration
│   ├── pg-auto-upgrade.sh          # temporary 18 -> 19 upgrade (bootc)
│   └── postgresql-19.service.d/    # upgrade ordering drop-in
├── mariadb/
│   └── bootc.Containerfile
├── influxdb/
│   └── bootc.Containerfile
├── .github/workflows/              # Per-database build workflows
├── cosign.pub                      # Public key for container image signing
├── LICENSE
└── README.md
```

## PostgreSQL 18 → 19 migration

The bootc image currently ships both PostgreSQL 18 and 19 and upgrades an existing 18 cluster automatically on first boot (`pg-auto-upgrade.service`, copy mode - the 18 data directory is preserved). The migration window ends on **2027-01-16**, after which only PostgreSQL 19 remains.

The bootc image sets `max_connections = 300` in the PostgreSQL 19 cluster's `postgresql.conf` when no active `max_connections` setting is present (fresh initialization, upgrade, or an existing 19 cluster on boot). An explicit setting in `postgresql.conf` is left unchanged.

Notes:
- `jsquery_19` is not yet published for EL-10, so a cluster using `jsquery` cannot be upgraded until it is; the upgrade fails safely and leaves the 18 cluster intact.
- The hardened image is PostgreSQL 19 only and does not perform upgrades; migrate with dump/restore.
- `pguri` and `pgpdf` have no Debian package for PostgreSQL 19 and are only available in the bootc image.

## What is Bootc?

Bootc (Boot Container) is a tool for creating bootable container images that can be deployed as complete operating systems. The bootc variants use it to provide:

- **Immutable infrastructure** - Predictable, versioned deployments
- **Fast startup** - Quick container initialization
- **Minimal overhead** - Optimized for database workloads
- **Easy updates** - Atomic image updates across environments

## Requirements

- Podman or Docker
- Bootc (for bootable deployments)
- Container signing keys (optional, for image verification)

## Image Verification

This repository includes `cosign.pub` for verifying image signatures. Signed images ensure integrity and authenticity of the database container images.

## Contributing

Contributions are welcome! Please ensure that:

1. Containerfiles follow best practices for security and efficiency
2. Images are tested before submission
3. Documentation is updated accordingly

## License

See [LICENSE](LICENSE) for details.

## Support

For issues, questions, or feature requests, please open an issue in this repository.
