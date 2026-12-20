# Database Container Images

A collection of database container images: bootc-based images for bootable deployments and, for PostgreSQL, a hardened runtime image for regular container use.

## Overview

This repository contains Containerfiles for building database images for multiple systems. Each database has a bootc variant that extends [braccae/alma](https://github.com/braccae/alma-bootc); PostgreSQL additionally ships a hardened, runtime-only variant built on `scratch`.

## Available Database Images

- **PostgreSQL** ✅ (bootc + hardened, PostgreSQL 19)
- **MariaDB** ✅ (bootc)
- **InfluxDB 3 Core** ✅ (bootc)
- **MongoDB** ❌ removed - PostgreSQL extensions cover document workloads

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
  -e PG_CONF_MAX_CONNECTIONS=300 \
  -e PG_CONF_AUTOVACUUM_VACUUM_SCALE_FACTOR=0.05 \
  -p 5432:5432 \
  postgresql-hard:latest
```

The entrypoint initializes the data directory on first start and starts the server as the non-root `postgres` user.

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

## Project Structure

```
.
├── postgresql/
│   ├── bootc.Containerfile         # bootc image definition
│   ├── hardened.Containerfile      # hardened runtime image definition
│   ├── entrypoint.sh               # hardened runtime entrypoint
│   ├── collect-runtime.sh          # runtime-exact rootfs collector (ldd closure)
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
