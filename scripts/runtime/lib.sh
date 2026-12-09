#!/usr/bin/env bash
# Shared helpers of the Kody Runtime scripts (sourced, never run). Bash 3.2
# compatible: the control-plane scripts also run on macOS hosts.
# shellcheck shell=bash

RT_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RT_ROOT="$(cd "$RT_SCRIPTS_DIR/../.." && pwd)"

if [ -t 1 ]; then
    RT_RED=$'\033[0;31m' RT_GREEN=$'\033[0;32m' RT_YELLOW=$'\033[1;33m' RT_NC=$'\033[0m'
else
    RT_RED='' RT_GREEN='' RT_YELLOW='' RT_NC=''
fi

rt_info() { printf '%s\n' "$*"; }
rt_ok() { printf '%s%s%s\n' "$RT_GREEN" "$*" "$RT_NC"; }
rt_warn() { printf '%sWarning: %s%s\n' "$RT_YELLOW" "$*" "$RT_NC" >&2; }
rt_die() {
    printf '%sError: %s%s\n' "$RT_RED" "$*" "$RT_NC" >&2
    exit 1
}

# Test hooks (a prefix for every path, stub binaries, another state directory,
# pins or images) are honoured only with KODUS_RUNTIME_TEST_MODE=1: these
# scripts run as root, and a stray export or a `sudo -E` must not move what a
# real install reads, writes or runs.
rt_test_mode() { [ "${KODUS_RUNTIME_TEST_MODE:-0}" = 1 ]; }
# rt_hook NAME DEFAULT: the value of the test hook NAME in test mode, DEFAULT
# otherwise (with a warning when NAME is set).
rt_hook() {
    local v=${!1:-}
    if [ -n "$v" ] && ! rt_test_mode; then
        rt_warn "$1 is a test hook, ignored without KODUS_RUNTIME_TEST_MODE=1"
        v=''
    fi
    printf '%s' "${v:-$2}"
}

# shellcheck disable=SC2034 # read by the scripts that source this file
RT_DATA="$RT_ROOT/runtime"
RT_STATE=$(rt_hook KODUS_RUNTIME_STATE "$RT_ROOT/runtime/state")
RT_COMPAT=$(rt_hook KODUS_RUNTIME_COMPAT_FILE "$RT_DATA/compatibility.tsv")
RT_LOCK=$(rt_hook KODUS_RUNTIME_IMAGES_LOCK "$RT_DATA/images.lock")
# shellcheck disable=SC2034
RT_GVISOR=$(rt_hook KODUS_RUNTIME_GVISOR_PINS "$RT_DATA/gvisor.tsv")

# --- runtime/state ------------------------------------------------------------
# Root's: directories 0700, files 0600, written atomically. The files a
# container mounts (and the two directories OpenBao mounts) are 0640/0750,
# group RT_FILES_GID: the containers keep their image's uid (1000) and read
# them through `group_add` (docker-compose.runtime.yml). No login user is in
# that group, so uid 1000 on the host (usually the first login user) reads
# nothing of it. In test mode, for a caller that is not root, that caller
# stands in for root (same modes, no chgrp).
RT_FILES_GID=60420
RT_SHARED_FILES="pki/ca.pem pki/ca.key pki/hub.pem pki/hub.key pki/worker-ca.pem pki/worker.pem pki/worker.key pki/pg-ca.pem openbao/ca.pem"
RT_SHARED_DIRS="openbao/server openbao/policies"

# rt_state_owner: the uid runtime/state belongs to.
rt_state_owner() {
    if [ "$(id -u)" != 0 ] && rt_test_mode; then id -u; else echo 0; fi
}

# rt_uid_of PATH: the numeric owner, without following a symbolic link.
rt_uid_of() { ls -nd "$1" | awk '{ print $3 }'; }

# rt_check_dir DIR UID: refuses a symbolic link, a directory owned by another
# uid, and one other users can write to (they could swap what is inside).
rt_check_dir() {
    [ ! -L "$1" ] || rt_die "$1 is a symbolic link: runtime/state and its parents must be real directories"
    [ -d "$1" ] || rt_die "$1 is not a directory"
    local uid
    uid=$(rt_uid_of "$1")
    [ "$uid" = "$2" ] || rt_die "$1 is owned by uid $uid, not $2: runtime/state and its parents in this checkout are root's (sudo chown root:root $1)"
    if [ -n "$(find "$1" -maxdepth 0 \( -perm -020 -o -perm -002 \))" ]; then
        rt_die "$1 is writable by other users: chmod go-w $1"
    fi
}

# rt_state_guard: before anything reads or writes runtime/state as root. Run
# as root (or in test mode); RT_STATE and each parent up to this checkout's
# root are real directories of the owner that only it can write; nothing
# inside is a symbolic link or a hard link. Creates RT_STATE when missing.
rt_state_guard() {
    local uid d parent dirs=() i
    uid=$(rt_state_owner)
    [ "$uid" = "$(id -u)" ] || rt_die "run as root (sudo): runtime/state is root's"
    d=$RT_STATE
    while :; do
        parent=$(dirname "$d")
        case "$parent/" in "$RT_ROOT"/?*) dirs+=("$parent"); d=$parent ;; *) break ;; esac
    done
    i=${#dirs[@]}
    while [ "$i" -gt 0 ]; do
        i=$((i - 1))
        rt_check_dir "${dirs[$i]}" "$uid"
    done
    if [ ! -e "$RT_STATE" ] && [ ! -L "$RT_STATE" ]; then
        (umask 077 && mkdir -p "$RT_STATE")
    fi
    rt_check_dir "$RT_STATE" "$uid"
    chmod 700 "$RT_STATE"
    if [ -n "$(find "$RT_STATE" -type l | head -n1)" ]; then
        rt_die "$RT_STATE holds a symbolic link ($(find "$RT_STATE" -type l | head -n1)): remove it, nothing there is one"
    fi
    if [ -n "$(find "$RT_STATE" -type f -links +1 | head -n1)" ]; then
        rt_die "$RT_STATE holds a hard link ($(find "$RT_STATE" -type f -links +1 | head -n1)): remove it"
    fi
    if [ "$uid" = 0 ] && [ "$(rt_uid_of "$RT_ROOT")" != 0 ]; then
        rt_warn "$RT_ROOT is owned by uid $(rt_uid_of "$RT_ROOT"): whoever can write this checkout can change the scripts root runs"
    fi
}

# rt_openbao_model_guard: refuses a runtime/state whose OpenBao was made with
# the shared injector AppRole (it read every org's secrets) and no admin
# AppRole. Self-initialization revoked its root token and made no recovery
# key, so no identity can change its policies or remove that AppRole: nothing
# migrates it in place (kodus-ai scripts/runtime/openbao-claim-tokens-migrate.sh).
rt_openbao_model_guard() {
    local ob="$RT_STATE/openbao/server"
    if [ -e "$ob/injector-role-id" ] && [ ! -e "$ob/admin-role-id" ]; then
        rt_die "this install's OpenBao was made with the shared injector AppRole (it reads every organization's secrets) and has no admin AppRole, so nothing can change it in place. Re-create it: stop the Runtime (scripts/runtime/compose.sh stop runtime-openbao), drop the database kodus_openbao (its org secrets are lost: the organizations enter them again), remove $ob/injector-* and $ob/api-*, then run scripts/runtime/install.sh (docs/runtime.md, OpenBao)"
    fi
}

# rt_write FILE: stdin into FILE atomically (a temporary file in the same
# directory, then a rename), 0600. Refuses a symbolic link or anything but a
# regular file at FILE: never writes through one.
rt_write() {
    local dest=$1 tmp
    [ ! -L "$dest" ] || rt_die "$dest is a symbolic link: refusing to write through it"
    [ ! -e "$dest" ] || [ -f "$dest" ] || rt_die "$dest is not a regular file"
    tmp=$(mktemp "$(dirname "$dest")/.rt-write.XXXXXX") || rt_die "cannot write in $(dirname "$dest")"
    if ! cat >"$tmp"; then
        rm -f "$tmp"
        rt_die "could not write $dest"
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$dest"
}
# rt_copy SRC DEST: rt_write DEST from SRC.
rt_copy() { rt_write "$2" <"$1"; }

# rt_write_pgpass HOST PORT PASSWORD: OpenBao's pgpass (its Postgres client,
# pgx, reads the password from PGPASSFILE). Derived, never backed up.
rt_write_pgpass() {
    printf '%s:%s:kodus_openbao:openbao:%s\n' "$1" "$2" "$3" | rt_write "$RT_STATE/openbao/server/pgpass"
}

# rt_state_perms: the final modes and owners of runtime/state.
rt_state_perms() {
    local f d
    if [ "$(id -u)" = 0 ]; then
        chown -R -h 0:0 "$RT_STATE"
    fi
    find "$RT_STATE" -type d -exec chmod 700 {} +
    find "$RT_STATE" -type f -exec chmod 600 {} +
    for d in $RT_SHARED_DIRS; do
        [ -d "$RT_STATE/$d" ] || continue
        chmod 750 "$RT_STATE/$d"
        find "$RT_STATE/$d" -type f -exec chmod 640 {} +
        [ "$(id -u)" != 0 ] || chgrp -R -h "$RT_FILES_GID" "$RT_STATE/$d"
    done
    for f in $RT_SHARED_FILES; do
        [ -f "$RT_STATE/$f" ] || continue
        chmod 640 "$RT_STATE/$f"
        [ "$(id -u)" != 0 ] || chgrp -h "$RT_FILES_GID" "$RT_STATE/$f"
    done
}

# rt_rows FILE: the data lines of a tab-separated table (no comments, no blanks).
rt_rows() {
    grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$1" || true
}

# rt_compat_field PRODUCT COLUMN: one column (1-based) of the product's row.
rt_compat_field() {
    rt_rows "$RT_COMPAT" | awk -F '\t' -v p="$1" -v c="$2" '$1 == p { print $c; exit }'
}

# rt_protocol_fits HUB_PROTOCOL CELL_PROTOCOLS: true when the comma list holds it.
rt_protocol_fits() {
    case ",$2," in
        *",$1,"*) return 0 ;;
        *) return 1 ;;
    esac
}

# rt_cell_release_for PRODUCT [CELL_RELEASE]: the cell release that fits the
# product's hub, the one asked for when given (and refused when it does not
# fit), else the last fitting row of the table.
rt_cell_release_for() {
    local product=$1 wanted=${2:-} hub
    hub=$(rt_compat_field "$product" 2)
    [ -n "$hub" ] || rt_die "product release '$product' is not in $(basename "$RT_COMPAT"); pin IMAGE_TAG to a release listed there, or KODUS_RUNTIME_RELEASE=unreleased for local builds"
    rt_rows "$RT_COMPAT" | awk -F '\t' -v hub="$hub" -v want="$wanted" '
        { n = split($4, ps, ","); fits = 0; for (i = 1; i <= n; i++) if (ps[i] == hub) fits = 1 }
        fits && (want == "" || $3 == want) { last = $3 }
        END { if (last != "") print last }'
}

# rt_cell_backends CELL_RELEASE: the backends column of the cell release.
rt_cell_backends() {
    rt_rows "$RT_COMPAT" | awk -F '\t' -v r="$1" '$3 == r { print $5; exit }'
}

# rt_override_var COMPONENT: the env var that names a local or mirrored build.
rt_override_var() {
    printf 'KODUS_RUNTIME_%s_IMAGE' "$(printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_')"
}

# rt_lock_field RELEASE COMPONENT COLUMN
rt_lock_field() {
    rt_rows "$RT_LOCK" | awk -F '\t' -v r="$1" -v c="$2" -v col="$3" '($1 == r || $1 == "any") && $2 == c { print $col; exit }'
}

# rt_image RELEASE COMPONENT [optional]: the image reference to run.
#   1. KODUS_RUNTIME_<COMPONENT>_IMAGE when set, in test mode only (a local
#      build: docs/runtime.md, "Pointing at local builds meanwhile");
#   2. the lock's reference when it is published, with its registry host
#      replaced by KODUS_RUNTIME_REGISTRY when that is set (offline bundle);
#   3. otherwise an error that names the component, or nothing for an
#      optional one.
rt_image() {
    local release=$1 component=$2 optional=${3:-} var ref status
    var=$(rt_override_var "$component")
    ref=$(rt_hook "$var" '')
    if [ -n "$ref" ]; then
        printf '%s\n' "$ref"
        return 0
    fi
    ref=$(rt_lock_field "$release" "$component" 3)
    status=$(rt_lock_field "$release" "$component" 4)
    if [ -n "$ref" ] && [ "$ref" != "-" ] && [ "$status" = "published" ]; then
        if [ -n "${KODUS_RUNTIME_REGISTRY:-}" ]; then
            ref="${KODUS_RUNTIME_REGISTRY%/}/${ref#*/}"
        fi
        printf '%s\n' "$ref"
        return 0
    fi
    [ -n "$optional" ] && return 0
    if [ -z "$ref" ]; then
        rt_die "images.lock has no '$component' for release '$release'"
    fi
    [ "$ref" = "-" ] && ref=''
    rt_die "the '$component' image of release '$release' is not published in any registry yet${ref:+ (pinned: $ref)}; build it locally and set $var (docs/runtime.md, \"Images that do not exist yet\")"
}

# rt_repo REF: the repository of name[:tag]@sha256:digest, without tag or digest.
rt_repo() {
    local name=${1%@*}
    case "${name##*/}" in *:*) name=${name%:*} ;; esac
    printf '%s' "$name"
}

# rt_env_get FILE KEY: a value from a dotenv file (unquoted), empty when absent.
rt_env_get() {
    [ -f "$1" ] || return 0
    { grep -E "^${2}=" "$1" || true; } | tail -n1 | sed -E "s/^${2}=//; s/^\"(.*)\"$/\1/; s/^'(.*)'$/\1/"
}

# rt_url_part URL host|port|path|user: one part of scheme://user:pw@host:port/path
rt_url_part() {
    local rest=${1#*://} auth hostport
    case "$rest" in
        *@*) auth=${rest%%@*}; rest=${rest#*@} ;;
        *) auth='' ;;
    esac
    hostport=${rest%%/*}
    case "$2" in
        host) printf '%s' "${hostport%%:*}" ;;
        port) case "$hostport" in *:*) printf '%s' "${hostport##*:}" ;; esac ;;
        path) case "$rest" in */*) printf '%s' "${rest#*/}" | sed 's/[?#].*//' ;; esac ;;
        user) printf '%s' "${auth%%:*}" ;;
    esac
}

rt_require_cmds() {
    local c missing=''
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
    done
    [ -z "$missing" ] || rt_die "missing commands:$missing"
}

# rt_compose ARGS...: docker compose over the product stack plus the Runtime,
# with the generated non-secret settings (images, binds, public URLs).
# KODUS_RUNTIME_COMPOSE_EXTRA (test mode only) adds one more compose file (the
# tests use it to isolate networks and names). Outside test mode the
# KODUS_RUNTIME_*_IMAGE variables of the caller's environment are dropped:
# Compose would let them win over the images compose.env pinned. docker-compose.override.yml, which Compose loads
# only when no -f is given, is added last when present, as scripts/install.sh
# does: an operator's image pins for the API and the worker (for example a
# build of the product that carries the Runtime) hold here too.
rt_compose() {
    local override=() extra drop=() v
    [ ! -f "$RT_ROOT/docker-compose.override.yml" ] || override=(-f "$RT_ROOT/docker-compose.override.yml")
    [ ! -d "$RT_STATE" ] || [ -r "$RT_STATE" ] || rt_die "$RT_STATE is root's: run it with sudo"
    [ -f "$RT_STATE/compose.env" ] || rt_die "$RT_STATE/compose.env is missing: run scripts/runtime/install.sh first"
    extra=$(rt_hook KODUS_RUNTIME_COMPOSE_EXTRA '')
    if ! rt_test_mode; then
        for v in $(compgen -e); do
            case "$v" in KODUS_RUNTIME_*_IMAGE) drop+=(-u "$v") ;; esac
        done
    fi
    env ${drop[@]+"${drop[@]}"} KODUS_RUNTIME_STATE="$RT_STATE" docker compose \
        --project-directory "$RT_ROOT" \
        --env-file "$RT_ROOT/.env" --env-file "$RT_STATE/compose.env" \
        -f "$RT_ROOT/docker-compose.yml" -f "$RT_ROOT/docker-compose.runtime.yml" \
        ${extra:+-f "$extra"} \
        ${override[@]+"${override[@]}"} \
        --profile runtime "$@"
}

# shellcheck source=../license-lib.sh
. "$RT_ROOT/scripts/license-lib.sh"

# rt_license_db_keys: the license keys stored through the app, read from the
# bundled Postgres when it runs (`<org id>|<key>` lines, never printed). Empty
# with an external Postgres or a stopped one.
rt_license_db_keys() {
    [ "$(rt_env_get "$RT_ROOT/.env" USE_LOCAL_DB)" != false ] || return 0
    local dc=(docker compose --project-directory "$RT_ROOT" --env-file "$RT_ROOT/.env" -f "$RT_ROOT/docker-compose.yml")
    [ -n "$("${dc[@]}" ps -q db_kodus_postgres 2>/dev/null)" ] || return 0
    # shellcheck disable=SC2016 # expanded by the container's shell
    printf '%s\n' "$KODUS_LICENSE_DB_SQL" | "${dc[@]}" exec -T db_kodus_postgres \
        sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAX -F "|" -v ON_ERROR_STOP=1' 2>/dev/null || true
}

# rt_license_require: refuses to go on unless a license key of this install
# runs Kody Runtime (a Teams or Enterprise plan) (scripts/license-lib.sh): KODUS_LICENSE_KEY of .env, or a
# key stored in the app (bundled Postgres). The API is the real gate; this one
# keeps an honest install from running a Runtime that would never serve.
# KODUS_RUNTIME_SKIP_LICENSE_CHECK=1 (install.sh --skip-license-check) skips it,
# for a key the installer cannot see (stored in the app, external Postgres).
rt_license_require() {
    if [ "${KODUS_RUNTIME_SKIP_LICENSE_CHECK:-0}" = 1 ]; then
        rt_warn "license check skipped (--skip-license-check): the API still refuses the Runtime to an organization whose plan does not run it"
        return 0
    fi
    local db report rc=0 line
    db=$(rt_license_db_keys)
    report=$(kodus_license_scan "$RT_ROOT/.env" "$db") || rc=$?
    if [ "$rc" = 0 ]; then
        line=$(printf '%s\n' "$report" | grep '^granted|' | head -n1)
        rt_ok "License: $(printf '%s' "${line#granted|}" | sed 's/|/ /')"
        return 0
    fi
    {
        printf 'Kody Runtime runs on the Teams and Enterprise plans: no license key of this install is on one, so no Runtime component starts.\n'
        if [ -n "$report" ]; then
            printf '%s\n' "$report" | while IFS='|' read -r _ where what; do printf '  %s %s\n' "$where" "$what"; done
        else
            printf '  No license key: KODUS_LICENSE_KEY is not set in .env and no key is stored in the app.\n'
        fi
        [ "$(rt_env_get "$RT_ROOT/.env" USE_LOCAL_DB)" != false ] ||
            printf '  Keys stored in the app are not read with an external Postgres.\n'
        printf 'Get a Teams or Enterprise license key from Kodus, then set it as KODUS_LICENSE_KEY in .env (or in Settings > License) and run this again.\n'
        printf 'A key stored in the app that this check cannot read: --skip-license-check.\n'
    } >&2
    rt_die "not licensed for Kody Runtime (docs/runtime.md, License)"
}
