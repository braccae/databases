#!/usr/bin/env bash
# pg-auto-upgrade.sh - one-shot PostgreSQL 18 -> 19 upgrade.
#
# Executed by pg-auto-upgrade.service (Type=oneshot, User=postgres) before
# postgresql-19.service starts. The script is idempotent:
#
#   * PostgreSQL 19 cluster already present  -> exit 0
#   * PostgreSQL 18 present, 19 missing      -> initdb the 19 cluster,
#                                              pg_upgrade --check, then a
#                                              copy-mode upgrade, analyze +
#                                              extension updates, marker
#   * neither cluster present               -> initdb a fresh 19 cluster
#
# The PostgreSQL 18 data directory is NEVER deleted. pg_upgrade runs in copy
# mode (never --link), so the old cluster stays usable if anything fails.

set -euo pipefail

OLD_MAJOR=18
NEW_MAJOR=19
PG_ROOT=/var/lib/pgsql
OLD_DATA="${PG_ROOT}/${OLD_MAJOR}/data"
NEW_DATA="${PG_ROOT}/${NEW_MAJOR}/data"
OLD_BIN="/usr/pgsql-${OLD_MAJOR}/bin"
NEW_BIN="/usr/pgsql-${NEW_MAJOR}/bin"
OLD_CONF="${OLD_DATA}/postgresql.conf"
MARKER="${PG_ROOT}/.upgraded-to-${NEW_MAJOR}"
WORK_DIR="${PG_ROOT}/pg-upgrade"
SOCKET_DIR=/tmp
TEMP_PORT=5433
TEMP_HBA="${WORK_DIR}/pg_hba.conf"
DEFAULT_MAX_CONNECTIONS=300

TEMP_SERVER_RUNNING=0

log() { printf 'pg-auto-upgrade: %s\n' "$*"; }
warn() { printf 'pg-auto-upgrade: WARNING: %s\n' "$*" >&2; }

old_cluster_exists() { [ -f "${OLD_DATA}/PG_VERSION" ]; }
new_cluster_exists() { [ -f "${NEW_DATA}/PG_VERSION" ]; }

stop_temp_server() {
    if [ "${TEMP_SERVER_RUNNING}" -eq 1 ]; then
        log "stopping temporary PostgreSQL ${NEW_MAJOR} server"
        "${NEW_BIN}/pg_ctl" -D "${NEW_DATA}" -m fast -w stop >/dev/null 2>&1 \
            || warn "could not stop the temporary PostgreSQL ${NEW_MAJOR} server"
        TEMP_SERVER_RUNNING=0
    fi
}

cleanup() {
    local rc=$?
    stop_temp_server
    if [ "${rc}" -ne 0 ]; then
        printf 'pg-auto-upgrade: ERROR: automatic upgrade failed (exit code %s).\n' "${rc}" >&2
        if [ -f "${OLD_DATA}/PG_VERSION" ]; then
            printf 'pg-auto-upgrade: the PostgreSQL %s cluster in %s is intact; it was not deleted or modified.\n' \
                "${OLD_MAJOR}" "${OLD_DATA}" >&2
        fi
    fi
}
trap cleanup EXIT

fail() {
    printf 'pg-auto-upgrade: ERROR: %s\n' "$*" >&2
    exit 1
}

# Print a value from pg_controldata output ("Key: value" lines).
controldata_value() {
    local ctl_output="$1" key="$2"
    printf '%s\n' "${ctl_output}" \
        | sed -nE "s/^${key}[[:space:]]*:[[:space:]]*//p" \
        | head -n1
}

# Print the last active assignment of a GUC from postgresql.conf.
conf_value() {
    local conf="$1" key="$2" raw sq="'"
    [ -r "${conf}" ] || return 0
    raw="$(awk -v key="${key}" '
        {
            line = $0
            sub(/#.*/, "", line)
            if (line ~ "^[[:space:]]*" key "[[:space:]]*=") {
                sub("^[[:space:]]*" key "[[:space:]]*=[[:space:]]*", "", line)
                sub(/[[:space:]]+$/, "", line)
                if (line != "") value = line
            }
        }
        END { if (value != "") print value }
    ' "${conf}")"
    raw="${raw%\"}"; raw="${raw#\"}"
    raw="${raw%"${sq}"}"; raw="${raw#"${sq}"}"
    printf '%s' "${raw}"
}

# Locale of the old cluster: pg_controldata first (some builds report
# LC_COLLATE/LC_CTYPE), then the lc_* settings from postgresql.conf.
old_cluster_locale() {
    local ctl_output="$1" value=""
    value="$(controldata_value "${ctl_output}" 'LC_CTYPE')"
    [ -n "${value}" ] || value="$(controldata_value "${ctl_output}" 'LC_COLLATE')"
    [ -n "${value}" ] || value="$(conf_value "${OLD_CONF}" 'lc_messages')"
    [ -n "${value}" ] || value="$(conf_value "${OLD_CONF}" 'lc_time')"
    [ -n "${value}" ] || value="$(conf_value "${OLD_CONF}" 'lc_monetary')"
    [ -n "${value}" ] || value="$(conf_value "${OLD_CONF}" 'lc_numeric')"
    printf '%s' "${value}"
}

# Encoding of the old cluster if pg_controldata reports it (it currently
# does not); otherwise initdb derives the encoding from the locale.
old_cluster_encoding() {
    local ctl_output="$1" value=""
    value="$(controldata_value "${ctl_output}" 'Database encoding')"
    [ -n "${value}" ] || value="$(controldata_value "${ctl_output}" 'Encoding')"
    printf '%s' "${value}"
}

# Apply the image default max_connections only when the cluster configuration
# has no active max_connections setting. An explicit value set by the operator
# is preserved.
ensure_default_max_connections() {
    local conf="$1"
    [ -f "${conf}" ] || return 0
    if [ -n "$(conf_value "${conf}" max_connections)" ]; then
        log "max_connections is already configured in ${conf}; leaving it unchanged"
        return 0
    fi
    printf '\n# Image default\nmax_connections = %s\n' "${DEFAULT_MAX_CONNECTIONS}" >> "${conf}"
    log "set max_connections = ${DEFAULT_MAX_CONNECTIONS} in ${conf}"
}

initdb_new_cluster() {
    local locale="$1" encoding="$2"
    local -a args=(-D "${NEW_DATA}" --auth-local=peer --auth-host=scram-sha-256)

    if [ -n "${locale}" ]; then
        args+=(--locale="${locale}")
    else
        log "could not determine the locale of the old cluster; using initdb's default"
    fi
    if [ -n "${encoding}" ]; then
        args+=(--encoding="${encoding}")
    fi

    mkdir -p "${PG_ROOT}/${NEW_MAJOR}"

    if "${NEW_BIN}/initdb" "${args[@]}"; then
        return 0
    fi

    # A locale available in the old image may be missing here (e.g. the
    # matching glibc-langpack is not installed). Only the NEW data directory
    # is cleaned up for the retry - never the 18 one.
    warn "initdb failed with locale '${locale}'; retrying with C.UTF-8"
    find "${NEW_DATA:?}" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    args=(-D "${NEW_DATA}" --auth-local=peer --auth-host=scram-sha-256 --locale=C.UTF-8)
    if [ -n "${encoding}" ]; then
        args+=(--encoding="${encoding}")
    fi
    "${NEW_BIN}/initdb" "${args[@]}"
}

psql_new() {
    "${NEW_BIN}/psql" -X -q -v ON_ERROR_STOP=1 \
        -h "${SOCKET_DIR}" -p "${TEMP_PORT}" "$@"
}

post_upgrade_tasks() {
    mkdir -p "${WORK_DIR}"

    # Trust auth on the local socket only, for the maintenance commands
    # below; the cluster's own pg_hba.conf is left untouched.
    printf 'local all all trust\n' > "${TEMP_HBA}"

    log "starting the upgraded PostgreSQL ${NEW_MAJOR} cluster on port ${TEMP_PORT}"
    if ! "${NEW_BIN}/pg_ctl" -D "${NEW_DATA}" -w -t 300 \
            -o "-c port=${TEMP_PORT} -c unix_socket_directories=${SOCKET_DIR} -c hba_file=${TEMP_HBA} -c listen_addresses=''" \
            -l "${WORK_DIR}/postgres.log" start; then
        warn "PostgreSQL log (${WORK_DIR}/postgres.log):"
        tail -n 50 "${WORK_DIR}/postgres.log" >&2 || true
        fail "could not start the upgraded PostgreSQL ${NEW_MAJOR} cluster"
    fi
    TEMP_SERVER_RUNNING=1

    log "running vacuumdb --all --analyze-in-stages"
    "${NEW_BIN}/vacuumdb" -h "${SOCKET_DIR}" -p "${TEMP_PORT}" \
        --all --analyze-in-stages \
        || fail "vacuumdb --all --analyze-in-stages failed"

    log "updating installed extensions in every database"
    local databases db
    databases="$(psql_new -At -d postgres \
        -c 'SELECT datname FROM pg_catalog.pg_database WHERE datallowconn ORDER BY 1')" \
        || fail "could not list databases"
    while IFS= read -r db; do
        [ -n "${db}" ] || continue
        log "  database \"${db}\""
        if ! psql_new -d "${db}" <<'SQL'; then
DO $do$
DECLARE
    ext record;
BEGIN
    FOR ext IN SELECT extname FROM pg_catalog.pg_extension LOOP
        BEGIN
            EXECUTE format('ALTER EXTENSION %I UPDATE', ext.extname);
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'pg-auto-upgrade: could not update extension %: %',
                ext.extname, SQLERRM;
        END;
    END LOOP;
END
$do$;
SQL
            fail "extension update failed in database \"${db}\""
        fi
    done <<< "${databases}"

    stop_temp_server

    printf 'upgraded %s -> %s on %s\n' \
        "${OLD_MAJOR}" "${NEW_MAJOR}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${MARKER}"
    log "upgrade complete; marker written to ${MARKER}"
    log "the PostgreSQL ${OLD_MAJOR} data directory ${OLD_DATA} was left untouched"
}

upgrade_from_18() {
    log "PostgreSQL ${OLD_MAJOR} cluster found in ${OLD_DATA}, PostgreSQL ${NEW_MAJOR} cluster missing"
    log "performing a copy-mode upgrade; the ${OLD_MAJOR} data directory is kept intact"

    [ -x "${OLD_BIN}/pg_controldata" ] || fail "PostgreSQL ${OLD_MAJOR} binaries not found in ${OLD_BIN}"
    [ -x "${NEW_BIN}/pg_upgrade" ] || fail "PostgreSQL ${NEW_MAJOR} binaries not found in ${NEW_BIN}"

    local ctl_output
    ctl_output="$("${OLD_BIN}/pg_controldata" "${OLD_DATA}")" \
        || fail "could not read control data of the PostgreSQL ${OLD_MAJOR} cluster"
    if ! printf '%s\n' "${ctl_output}" \
            | grep -qE '^Database cluster state:[[:space:]]*shut down'; then
        fail "the PostgreSQL ${OLD_MAJOR} cluster is not shut down cleanly; start and stop it cleanly first"
    fi

    local locale encoding
    locale="$(old_cluster_locale "${ctl_output}")"
    encoding="$(old_cluster_encoding "${ctl_output}")"
    log "old cluster locale: ${locale:-<initdb default>}, encoding: ${encoding:-<initdb default>}"

    mkdir -p "${WORK_DIR}"
    initdb_new_cluster "${locale}" "${encoding}"

    # pg_upgrade writes logs/dumps into the current directory.
    cd "${WORK_DIR}" || fail "cannot enter ${WORK_DIR}"

    log "running pg_upgrade --check"
    "${NEW_BIN}/pg_upgrade" --check \
        --old-bindir="${OLD_BIN}" --old-datadir="${OLD_DATA}" \
        --new-bindir="${NEW_BIN}" --new-datadir="${NEW_DATA}" \
        --socketdir="${SOCKET_DIR}" \
        || fail "pg_upgrade --check failed; the ${OLD_MAJOR} cluster was not changed"

    log "running pg_upgrade --copy"
    "${NEW_BIN}/pg_upgrade" --copy \
        --old-bindir="${OLD_BIN}" --old-datadir="${OLD_DATA}" \
        --new-bindir="${NEW_BIN}" --new-datadir="${NEW_DATA}" \
        --socketdir="${SOCKET_DIR}" \
        || fail "pg_upgrade failed; the ${OLD_MAJOR} cluster is intact - remove ${NEW_DATA} to retry"

    ensure_default_max_connections "${NEW_DATA}/postgresql.conf"
    post_upgrade_tasks
}

init_fresh_cluster() {
    log "no PostgreSQL cluster found; initializing a fresh ${NEW_MAJOR} cluster in ${NEW_DATA}"
    mkdir -p "${PG_ROOT}/${NEW_MAJOR}"
    "${NEW_BIN}/initdb" -D "${NEW_DATA}" \
        --auth-local=peer --auth-host=scram-sha-256 \
        || fail "initdb failed"
    ensure_default_max_connections "${NEW_DATA}/postgresql.conf"
    log "fresh PostgreSQL ${NEW_MAJOR} cluster initialized"
}

main() {
    if new_cluster_exists; then
        # A 19 cluster without the marker while an 18 cluster still exists
        # means a previous upgrade attempt failed after initdb but before
        # pg_upgrade completed. Do not silently start an empty 19 cluster.
        if [ ! -f "${MARKER}" ] && old_cluster_exists; then
            fail "PostgreSQL ${NEW_MAJOR} cluster exists in ${NEW_DATA} but ${MARKER} is missing while the ${OLD_MAJOR} cluster still exists - a previous upgrade probably failed. The ${OLD_MAJOR} cluster is intact. Remove ${NEW_DATA} to retry the upgrade."
        fi
        log "PostgreSQL ${NEW_MAJOR} cluster already exists in ${NEW_DATA}; nothing to do"
        ensure_default_max_connections "${NEW_DATA}/postgresql.conf"
        if old_cluster_exists; then
            log "note: the old ${OLD_MAJOR} cluster in ${OLD_DATA} is still present and can be removed manually once the ${NEW_MAJOR} cluster is verified"
        fi
        return 0
    fi

    if old_cluster_exists; then
        upgrade_from_18
    else
        init_fresh_cluster
    fi
}

main "$@"
