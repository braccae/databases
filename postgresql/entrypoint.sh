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
#   Image defaults (applied as "-c" arguments unless PG_CONFIG_FILE or
#   PG_CONF_DIR is set, and only when the setting is not given via PG_CONF_*):
#   max_connections=300, and shared_preload_libraries includes pg_cron,
#   pg_documentdb_core,
#   pg_documentdb and pg_documentdb_extended_rum, plus the DocumentDB GUCs
#   recommended by upstream (cron.database_name=postgres,
#   cron.use_background_workers=on, documentdb.enableBackgroundWorker=true,
#   documentdb.enableBackgroundWorkerJobs=true,
#   documentdb.indexBuildsScheduledOnBgWorker=false,
#   documentdb.rum_library_load_option=require_documentdb_extended_rum,
#   documentdb.localhost_connection_string='host=/var/run/postgresql').
#   If PG_CONF_SHARED_PRELOAD_LIBRARIES is set, include those four libraries
#   for DocumentDB to load.
#
set -eu

PGDATA=${PGDATA:-/var/lib/postgresql/data}
export PGDATA

DOCUMENTDB_PRELOAD_LIBS='pg_cron pg_documentdb_core pg_documentdb pg_documentdb_extended_rum'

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

# --- DocumentDB preload helpers ---------------------------------------------
# Merge the configured shared_preload_libraries value with the libraries
# DocumentDB needs, preserving any existing entries.
merge_preload_libraries() {
    _merge_existing=$1
    _merge_result=''
    for _merge_lib in $(printf '%s' "$_merge_existing" | tr ',' ' '); do
        [ -n "$_merge_lib" ] || continue
        _merge_result=${_merge_result:+$_merge_result,}$_merge_lib
    done
    for _merge_lib in $DOCUMENTDB_PRELOAD_LIBS; do
        case ",$_merge_result," in
            *",$_merge_lib,"*) ;;
            *) _merge_result=${_merge_result:+$_merge_result,}$_merge_lib ;;
        esac
    done
    printf '%s' "$_merge_result"
}

preload_has_documentdb_libs() {
    _preload_value=$1
    for _preload_want in $DOCUMENTDB_PRELOAD_LIBS; do
        _preload_found=0
        for _preload_item in $(printf '%s' "$_preload_value" | tr ',' ' '); do
            if [ "$_preload_item" = "$_preload_want" ]; then
                _preload_found=1
                break
            fi
        done
        [ "$_preload_found" -eq 1 ] || return 1
    done
    return 0
}

# --- collect server settings ------------------------------------------------
# Settings are collected in a file (newlines are rejected below, so one
# setting per line is unambiguous) and later turned into "-c key=value" argv.
settings=$(mktemp)

# Existing preload entries from the data directory are preserved, and the
# DocumentDB libraries are added by default.
existing_preload=$(postgres -D "$PGDATA" -C shared_preload_libraries 2>/dev/null || true)
documentdb_preload=$(merge_preload_libraries "$existing_preload")
validation_preload=$documentdb_preload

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

    if [ "$name" = shared_preload_libraries ]; then
        _record_preload=$value
    else
        _record_preload=$validation_preload
    fi

    # Validate both the parameter name and the value before the server starts.
    # The DocumentDB libraries are preloaded for the probe so their GUCs are
    # recognized even though the settings are not written into PGDATA.
    if ! resolved=$(postgres -D "$PGDATA" \
            -c "shared_preload_libraries=$_record_preload" \
            -c "$name=$value" -C "$name" 2>&1); then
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

# PostgreSQL and DocumentDB defaults.  Only applied when the operator is not
# supplying a complete static configuration through PG_CONFIG_FILE /
# PG_CONF_DIR and the setting was not given through PG_CONF_<GUC>.
if [ -z "${PG_CONFIG_FILE:-}" ] && [ -z "${PG_CONF_DIR:-}" ]; then
    setting_has_key() {
        _wanted_key=$1
        while IFS='=' read -r _setting_key _setting_value; do
            if [ "$_setting_key" = "$_wanted_key" ]; then
                return 0
            fi
        done <"$settings"
        return 1
    }

    add_default_setting() {
        _default_name=$1
        _default_value=$2
        if setting_has_key "$_default_name"; then
            return 0
        fi
        if [ "$_default_name" = shared_preload_libraries ]; then
            _default_validate_preload=$_default_value
        else
            _default_validate_preload=$validation_preload
        fi
        if ! resolved=$(postgres -D "$PGDATA" \
                -c "shared_preload_libraries=$_default_validate_preload" \
                -c "$_default_name=$_default_value" -C "$_default_name" 2>&1); then
            die "invalid PostgreSQL default setting '$_default_name=$_default_value': $resolved"
        fi
        printf 'entrypoint: default %s = %s\n' "$_default_name" "$_default_value" >&2
        printf '%s=%s\n' "$_default_name" "$_default_value" >>"$settings"
    }

    add_default_setting max_connections 300
    add_default_setting shared_preload_libraries "$documentdb_preload"

    effective_preload=$documentdb_preload
    if setting_has_key shared_preload_libraries; then
        while IFS='=' read -r _setting_key _setting_value; do
            if [ "$_setting_key" = shared_preload_libraries ]; then
                effective_preload=$_setting_value
            fi
        done <"$settings"
    fi

    if preload_has_documentdb_libs "$effective_preload"; then
        add_default_setting cron.database_name postgres
        add_default_setting cron.use_background_workers on
        add_default_setting documentdb.enableBackgroundWorker true
        add_default_setting documentdb.enableBackgroundWorkerJobs true
        add_default_setting documentdb.indexBuildsScheduledOnBgWorker false
        add_default_setting documentdb.localhost_connection_string host=/var/run/postgresql
        add_default_setting documentdb.rum_library_load_option require_documentdb_extended_rum
    fi
fi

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
