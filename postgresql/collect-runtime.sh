#!/bin/sh
#
# collect-runtime.sh - assemble the minimal runtime rootfs for the hardened
# PostgreSQL image.
#
# Usage:
#   collect-runtime.sh <staging-root>        build the rootfs and run the ldd sweep
#   collect-runtime.sh --sweep <rootfs>       only run the ldd/symlink sweep
#
# --sweep uses the host's ldd, so run it in a userland that matches the image
# (the Containerfile runs it in the Debian trixie builder).  For a sweep of the
# finished scratch image, run the image's own loader inside the image.
#
# The rootfs is seeded from an explicit allowlist of ELF binaries (PostgreSQL
# server/client binaries, every extension shared object, the entrypoint shell,
# and the coreutils the entrypoint uses).  Shared libraries are resolved
# recursively with ldd and copied to the same paths they had in the builder.
# Only the data that PostgreSQL needs at runtime is copied; docs, man pages,
# headers, pg_config/pg_upgrade/pg_basebackup, Debian's /etc/postgresql and the
# apt/dpkg state are deliberately left out.
#
set -eu

PG_VERSION=19
PG_BIN=/usr/lib/postgresql/$PG_VERSION/bin
PG_LIB=/usr/lib/postgresql/$PG_VERSION/lib
PG_SHARE=/usr/share/postgresql/$PG_VERSION

# Fixed identity of the postgres user in the final image (USER 999:999).
PG_UID=999
PG_GID=999

log() { printf 'collect-runtime: %s\n' "$*" >&2; }
die() { printf 'collect-runtime: error: %s\n' "$*" >&2; exit 1; }

is_elf() {
    [ -f "$1" ] || return 1
    magic=$(od -An -N4 -tx1 "$1" 2>/dev/null | tr -d ' \n')
    [ "$magic" = 7f454c46 ]
}

# Resolve a path inside $root without escaping it.  Used to validate symlinks.
resolve_within() {
    link_path=$1
    hops=0
    while [ -L "$link_path" ]; do
        hops=$((hops + 1))
        [ "$hops" -le 40 ] || return 1
        target=$(readlink "$link_path")
        case $target in
            /*) link_path=$root$target ;;
            *) link_path=$(dirname "$link_path")/$target ;;
        esac
    done
    [ -e "$link_path" ]
}

# --- sweep mode -------------------------------------------------------------
run_sweep() {
    root=$1
    [ -d "$root" ] || die "sweep target is not a directory: $root"
    log "sweeping $root for unresolved ELF dependencies"

    failures=0
    elf_list=$(mktemp)
    path_list=$(mktemp)
    link_list=$(mktemp)

    find "$root" -type f >"$elf_list"
    while IFS= read -r elf; do
        is_elf "$elf" || continue
        ldd_out=$(ldd "$elf" 2>&1) || true
        case $ldd_out in
            *'not found'*)
                printf 'UNRESOLVED DEPENDENCY in %s:\n%s\n' "$elf" "$ldd_out" >&2
                failures=$((failures + 1))
                ;;
        esac
        printf '%s\n' "$ldd_out" | awk '
            {
                for (i = 1; i <= NF; i++)
                    if ($i == "=>" && $(i + 1) ~ /^\//) { print $(i + 1); next }
                if ($1 ~ /^\//) print $1
            }' >"$path_list"
        root_prefix=${root%/}
        while IFS= read -r lib; do
            # ldd resolves dependencies of libraries carrying RUNPATH=$ORIGIN
            # to paths inside the staging root (e.g. /staging/lib/...), while
            # ordinary binaries resolve to paths in the builder (/lib/...).
            # Accept both forms when checking that the dependency is present.
            case $lib in
                "$root_prefix"/*) check_path=$lib ;;
                *) check_path=$root_prefix$lib ;;
            esac
            if [ ! -e "$check_path" ]; then
                printf 'MISSING %s (required by %s)\n' "$lib" "$elf" >&2
                failures=$((failures + 1))
            fi
        done <"$path_list"
    done <"$elf_list"

    find "$root" -type l >"$link_list"
    while IFS= read -r link; do
        if ! resolve_within "$link"; then
            printf 'DANGLING SYMLINK %s -> %s\n' "$link" "$(readlink "$link")" >&2
            failures=$((failures + 1))
        fi
    done <"$link_list"

    rm -f "$elf_list" "$path_list" "$link_list"

    [ "$failures" -eq 0 ] ||
        die "sweep failed with $failures unresolved entr(y|ies) in $root"
    log "sweep clean: every ELF dependency and symlink target resolves inside $root"
}

# --- build mode -------------------------------------------------------------
build_rootfs() {
    root=$1
    mkdir -p "$root"

    seen=$(mktemp)   # paths already copied
    queue=$(mktemp) # ELF files still to inspect
    tar_tmp=$(mktemp)
    : >"$seen"
    : >"$queue"

    # Copy one path (dereferencing symlinks) keeping its absolute layout.
    copy_elf() {
        src=$1
        if grep -Fxq -- "$src" "$seen"; then
            return 0
        fi
        printf '%s\n' "$src" >>"$seen"
        cp -pL --parents -- "$src" "$root"
    }

    # Queue a file for dependency resolution if it is an ELF we have not seen.
    enqueue_elf() {
        candidate=$1
        is_elf "$candidate" || return 0
        grep -Fxq -- "$candidate" "$seen" && return 0
        printf '%s\n' "$candidate" >>"$queue"
    }

    resolve_dependencies() {
        while [ -s "$queue" ]; do
            elf=$(head -n 1 "$queue")
            sed -i '1d' "$queue"
            copy_elf "$elf"

            ldd_out=$(ldd "$elf" 2>&1) || true
            case $ldd_out in
                *'not found'*)
                    die "unresolved dependency while collecting $elf:
$ldd_out"
                    ;;
            esac
            printf '%s\n' "$ldd_out" | awk '
                {
                    for (i = 1; i <= NF; i++)
                        if ($i == "=>" && $(i + 1) ~ /^\//) { print $(i + 1); next }
                    if ($1 ~ /^\//) print $1
                }' >"$tar_tmp"
            while IFS= read -r lib; do
                enqueue_elf "$lib"
            done <"$tar_tmp"
        done
    }

    # Copy a directory tree verbatim (symlinks, modes and ownership kept).
    copy_tree() {
        src=$1
        shift
        [ -e "$src" ] || return 0
        ( cd / && tar -cf "$tar_tmp" "$@" "${src#/}" )
        tar -C "$root" -xpf "$tar_tmp"
    }

    # 1. Seed the allowlist.
    log "seeding runtime allowlist"
    for bin in postgres initdb pg_isready psql; do
        [ -x "$PG_BIN/$bin" ] || die "missing PostgreSQL binary: $PG_BIN/$bin"
        enqueue_elf "$PG_BIN/$bin"
    done

    # DocumentDB gateway (MongoDB wire protocol on port 10260).
    [ -x /usr/bin/documentdb-gateway ] ||
        die "missing DocumentDB gateway binary: /usr/bin/documentdb-gateway"
    enqueue_elf /usr/bin/documentdb-gateway

    # The gateway shells out to `openssl` to generate its self-signed TLS
    # certificate and key when no cert/key files are configured.
    [ -x /usr/bin/openssl ] || die "missing OpenSSL binary: /usr/bin/openssl"
    enqueue_elf /usr/bin/openssl

    extension_count=0
    for so in "$PG_LIB"/*.so; do
        [ -e "$so" ] || continue
        enqueue_elf "$so"
        extension_count=$((extension_count + 1))
    done
    log "queued $extension_count shared objects from $PG_LIB"

    # The entrypoint is POSIX sh (dash) and uses these coreutils.
    enqueue_elf /usr/bin/dash
    for tool in mkdir chmod id tr env mktemp rm; do
        enqueue_elf "/usr/bin/$tool"
    done
    # initdb probes the installed locales with the libc `locale` tool.
    enqueue_elf /usr/bin/locale

    resolve_dependencies

    # 2. NSS modules are dlopen()ed by glibc and never show up in ldd output.
    for nss in libnss_files.so.2 libnss_dns.so.2; do
        nss_path=$(ldconfig -p | awk -v want="$nss" '$1 == want { print $NF; exit }')
        [ -n "$nss_path" ] && enqueue_elf "$nss_path"
    done
    resolve_dependencies

    # mysql_fdw dlopen()s "libmysqlclient.so" at runtime.  Debian builds it
    # against MariaDB, which provides the ABI as libmariadb.so.3, so ship that
    # library, the libmysqlclient.so compatibility name and the auth plugins.
    if [ -e "$root$PG_LIB/mysql_fdw.so" ]; then
        mariadb_lib=$(ldconfig -p | awk '$1 == "libmariadb.so.3" { print $NF; exit }')
        [ -n "$mariadb_lib" ] ||
            die "mysql_fdw is installed but libmariadb.so.3 was not found"
        enqueue_elf "$mariadb_lib"
        resolve_dependencies
        ln -sfn libmariadb.so.3 "$root$(dirname "$mariadb_lib")/libmysqlclient.so"
        mariadb_plugins=$(dirname "$mariadb_lib")/libmariadb3/plugin
        if [ -d "$mariadb_plugins" ]; then
            for plugin in "$mariadb_plugins"/*.so; do
                if [ -e "$plugin" ]; then
                    enqueue_elf "$plugin"
                fi
            done
            resolve_dependencies
        fi
    fi

    # 3. Data the server needs at runtime.
    log "copying PostgreSQL share files (man pages excluded)"
    copy_tree "$PG_SHARE" --exclude="${PG_SHARE#/}/man"

    # Debian's postgis packages point the postgis*.control names at
    # /etc/alternatives; materialize those symlinks so the scratch image does
    # not need the alternatives database.
    for control in "$root$PG_SHARE/extension"/*.control; do
        if [ -L "$control" ]; then
            control_target=$(readlink -f "$control")
            rm -f "$control"
            cp -pL "$control_target" "$control"
        fi
    done

    log "copying timezone database"
    copy_tree /usr/share/zoneinfo

    log "copying PROJ data for PostGIS"
    copy_tree /usr/share/proj

    # Debian ships C.UTF-8 as data (glibc does not embed it); copy only that
    # locale, never the locale archive or the i18n sources.
    log "copying C.UTF-8 locale"
    copy_tree /usr/lib/locale/C.utf8

    log "copying CA bundle"
    cp -p --parents /etc/ssl/certs/ca-certificates.crt "$root"

    log "copying OpenSSL configuration"
    mkdir -p "$root/etc/ssl" "$root/usr/lib/ssl"
    cp -p /etc/ssl/openssl.cnf "$root/etc/ssl/openssl.cnf"
    ln -sfn /etc/ssl/openssl.cnf "$root/usr/lib/ssl/openssl.cnf"

    log "copying DocumentDB gateway configuration"
    mkdir -p "$root/etc/documentdb/gateway"
    for config in SetupConfiguration.json HostConfiguration.json; do
        [ -f "/usr/local/share/documentdb/$config" ] ||
            die "missing DocumentDB gateway configuration: /usr/local/share/documentdb/$config"
        cp -p "/usr/local/share/documentdb/$config" \
            "$root/etc/documentdb/gateway/$config"
    done

    # 4. Minimal identity files (the image runs as postgres, uid/gid 999).
    mkdir -p "$root/etc"
    cat >"$root/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
postgres:x:999:999:PostgreSQL:/var/lib/postgresql:/bin/sh
EOF
    cat >"$root/etc/group" <<'EOF'
root:x:0:
postgres:x:999:
EOF
    cat >"$root/etc/nsswitch.conf" <<'EOF'
passwd: files
group: files
hosts: files dns
networks: files
services: files
protocols: files
EOF
    # UTC by default; the whole zoneinfo tree is available for overrides.
    ln -sfn /usr/share/zoneinfo/Etc/UTC "$root/etc/localtime"

    # 5. Directory skeleton and the entrypoint.
    mkdir -p "$root/usr/local/bin" \
        "$root/tmp" "$root/run/postgresql" "$root/var/lib/postgresql/data"
    chmod 1777 "$root/tmp"
    chmod 2775 "$root/run/postgresql"
    chmod 700 "$root/var/lib/postgresql/data"
    [ -e "$root/bin" ] || ln -s usr/bin "$root/bin"
    [ -e "$root/usr/bin/sh" ] || ln -s dash "$root/usr/bin/sh"
    [ -e "$root/var/run" ] || ln -s ../run "$root/var/run"

    install -m 0755 /usr/local/bin/entrypoint.sh "$root/usr/local/bin/entrypoint.sh"

    # 6. Give the runtime user ownership of everything it must write to.
    chown -R "$PG_UID:$PG_GID" "$root/var/lib/postgresql" "$root/run/postgresql"

    rm -f "$seen" "$queue" "$tar_tmp"

    run_sweep "$root"

    log "staging rootfs size: $(du -sh "$root" | cut -f1)"
}

case ${1:-} in
    --sweep)
        [ $# -eq 2 ] || die "usage: $0 --sweep <rootfs>"
        run_sweep "$2"
        ;;
    '' | -h | --help)
        die "usage: $0 <staging-root> | $0 --sweep <rootfs>"
        ;;
    *)
        build_rootfs "$1"
        ;;
esac
