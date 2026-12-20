#!/bin/sh
#
# entrypoint.sh - configure and start PostgreSQL for the hardened runtime image.
#
# The data directory is initialized on first start (when $PGDATA is empty) and
# server settings are passed to postgres as "-c key=value" arguments, so nothing
# is written into the data directory.
#
# Environment:
#   PGDATA                    data directory (default: /var/lib/postgresql/data)
#   PG_INITDB_OPTS            extra initdb options (word-split; only used on first start)
#   PG_PASSWORD               initial superuser password (enables scram-sha-256 host auth)
#
#   Curated aliases (common settings):
#   PG_SHARED_BUFFERS  PG_MAX_CONNECTIONS  PG_WORK_MEM  PG_MAINTENANCE_WORK_MEM
#   PG_EFFECTIVE_CACHE_SIZE  PG_WAL_BUFFERS  PG_AUTOVACUUM
#   PG_AUTOVACUUM_MAX_WORKERS  PG_AUTOVACUUM_NAPTIME
#
#   Generic: PG_CONF_<GUC> - the suffix is lowercased and used as the setting
#   name, e.g. PG_CONF_MAX_CONNECTIONS=300 or
#   PG_CONF_AUTOVACUUM_VACUUM_SCALE_FACTOR=0.05 or PG_CONF_VACUUM_COST_DELAY=2ms.
#
#   PG_CONFIG_FILE            use this postgresql.conf instead of the one in $PGDATA
#   PG_CONF_DIR               include every configuration file in this directory
#
set -eu

PGDATA=${PGDATA:-/var/lib/postgresql/data}
export PGDATA

die() {
    printf 'entrypoint: error: %s\n' "$*" >&2
    exit 1
}

# postgres refuses to run as root; fail early with a useful message instead.
if [ "$(id -u)" -eq 0 ]; then
    die "refusing to run as root - start the container as the postgres user"
fi

umask 077
mkdir -p "$PGDATA"
chmod 700 "$PGDATA"

# True when a directory has no entries at all (dotfiles included).
is_empty_dir() {
    for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        if [ -e "$entry" ] || [ -L "$entry" ]; then
            return 1
        fi
    done
    return 0
}

# --- first start: initialize the cluster -------------------------------------
if [ ! -s "$PGDATA/PG_VERSION" ]; then
    is_empty_dir "$PGDATA" ||
        die "$PGDATA is not empty but does not contain an initialized PostgreSQL cluster"

    pwfile=''
    if [ -n "${PG_PASSWORD:-}" ]; then
        pwfile=$(mktemp)
        printf '%s\n' "$PG_PASSWORD" >"$pwfile"
    fi

    printf 'entrypoint: initializing PostgreSQL cluster in %s\n' "$PGDATA" >&2
    # shellcheck disable=SC2086  # PG_INITDB_OPTS is intentionally word-split
    if [ -n "$pwfile" ]; then
        initdb -D "$PGDATA" \
            --encoding=UTF8 --locale=C.UTF-8 --username=postgres \
            --auth-local=trust --auth-host=scram-sha-256 \
            --data-checksums --pwfile="$pwfile" \
            ${PG_INITDB_OPTS:-}
        rm -f "$pwfile"
    else
        initdb -D "$PGDATA" \
            --encoding=UTF8 --locale=C.UTF-8 --username=postgres \
            --auth-local=trust --data-checksums \
            ${PG_INITDB_OPTS:-}
    fi
fi

# --- collect server settings ------------------------------------------------
# Settings are collected in a file (newlines are rejected below, so one
# setting per line is unambiguous) and later turned into "-c key=value" argv.
settings=$(mktemp)

record_setting() {
    name=$1
    value=$2

    case $name in
        ''|*[!A-Za-z0-9_.]*)
            die "invalid configuration parameter name '$name' (allowed: letters, digits, '_' and '.')"
            ;;
    esac
    case $value in
        *'
'*)
            die "invalid value for '$name': embedded newlines are not allowed"
            ;;
    esac

    # Validate both the parameter name and the value before the server starts.
    if ! resolved=$(postgres -D "$PGDATA" -c "$name=$value" -C "$name" 2>&1); then
        die "invalid PostgreSQL setting '$name=$value': $resolved"
    fi

    printf 'entrypoint: setting %s = %s\n' "$name" "$value" >&2
    printf '%s=%s\n' "$name" "$value" >>"$settings"
}

apply_alias() {
    alias_var=$1
    guc=$2
    eval "alias_value=\${$alias_var:-}"
    if [ -n "$alias_value" ]; then
        record_setting "$guc" "$alias_value"
    fi
}

apply_alias PG_SHARED_BUFFERS shared_buffers
apply_alias PG_MAX_CONNECTIONS max_connections
apply_alias PG_WORK_MEM work_mem
apply_alias PG_MAINTENANCE_WORK_MEM maintenance_work_mem
apply_alias PG_EFFECTIVE_CACHE_SIZE effective_cache_size
apply_alias PG_WAL_BUFFERS wal_buffers
apply_alias PG_AUTOVACUUM autovacuum
apply_alias PG_AUTOVACUUM_MAX_WORKERS autovacuum_max_workers
apply_alias PG_AUTOVACUUM_NAPTIME autovacuum_naptime

# Generic PG_CONF_<GUC> overrides the curated aliases when both are set.
env_file=$(mktemp)
env >"$env_file"
while IFS='=' read -r var value; do
    case $var in
        PG_CONF_DIR) ;; # handled separately below, not a server setting
        PG_CONF_*)
            guc=$(printf '%s' "${var#PG_CONF_}" | tr '[:upper:]' '[:lower:]')
            record_setting "$guc" "$value"
            ;;
    esac
done <"$env_file"
rm -f "$env_file"

# --- assemble argv ----------------------------------------------------------
set --

if [ -n "${PG_CONFIG_FILE:-}" ]; then
    [ -r "$PG_CONFIG_FILE" ] || die "PG_CONFIG_FILE is not readable: $PG_CONFIG_FILE"
    set -- "$@" -c "config_file=$PG_CONFIG_FILE"
elif [ -n "${PG_CONF_DIR:-}" ]; then
    [ -d "$PG_CONF_DIR" ] || die "PG_CONF_DIR is not a directory: $PG_CONF_DIR"
    case $PG_CONF_DIR in
        *"'"*) die "PG_CONF_DIR must not contain a single quote" ;;
    esac
    conf_wrapper=$(mktemp)
    printf "include_dir = '%s'\n" "$PG_CONF_DIR" >"$conf_wrapper"
    set -- "$@" -c "config_file=$conf_wrapper"
fi

# Listen on all interfaces by default; PG_CONF_LISTEN_ADDRESSES overrides this.
set -- "$@" -c 'listen_addresses=*'

while IFS= read -r setting; do
    set -- "$@" -c "$setting"
done <"$settings"
rm -f "$settings"

printf 'entrypoint: starting postgres\n' >&2
exec postgres -D "$PGDATA" "$@"
