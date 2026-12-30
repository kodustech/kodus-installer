#!/usr/bin/env bash
# Restores what scripts/runtime/backup.sh saved, into this install: the state
# directory, OpenBao's unseal key, the Runtime and OpenBao databases. Restore
# the product database first (its own backup), then this. The Runtime
# services are stopped for the restore and started again by install.sh.
#
# Usage: scripts/runtime/restore.sh --from <dir> --unseal-key <file> [--credentials <file>] [--force]
#   --credentials  the AppRole secret-ids backup.sh wrote next to the unseal
#             key (default <unseal-key>.credentials.tar.gz); a backup made
#             before they were kept apart has them in its state archive
#   --force   replace an existing runtime/state (its unseal key is lost)
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

FROM='' KEY='' CRED='' FORCE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --from) FROM=${2:?}; shift 2 ;;
        --unseal-key) KEY=${2:?}; shift 2 ;;
        --credentials) CRED=${2:?}; shift 2 ;;
        --force) FORCE=1; shift ;;
        -h | --help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) rt_die "unknown argument $1" ;;
    esac
done
[ -n "$FROM" ] && [ -n "$KEY" ] || rt_die "--from and --unseal-key are both required"
for f in kodus_runtime.dump kodus_openbao.dump runtime-state.tar.gz; do
    [ -s "$FROM/$f" ] || rt_die "$FROM/$f is missing"
done
[ "$(wc -c <"$KEY" | tr -d ' ')" = 32 ] || rt_die "$KEY is not a 32-byte unseal key"
if [ -s "$RT_STATE/openbao/server/unseal.key" ] && [ "$FORCE" = 0 ]; then
    rt_die "$RT_STATE already holds an install; --force replaces it (and its unseal key)"
fi

umask 077
rt_state_guard
# An archive is data: only regular files and directories, relative paths
# that stay inside runtime/state. A link would make the restore (and every
# later write as root) land outside it.
check_archive() {
    local listing bad
    listing=$(tar -tvzf "$1") || rt_die "$1 cannot be read"
    bad=$(printf '%s\n' "$listing" | awk 'NF && substr($1, 1, 1) != "-" && substr($1, 1, 1) != "d"' | head -n1)
    [ -z "$bad" ] || rt_die "$1 holds an entry that is not a regular file or directory: $bad"
    bad=$(tar -tzf "$1" | grep -E '^/|(^|/)\.\.(/|$)' | head -n1 || true)
    [ -z "$bad" ] || rt_die "$1 holds a path outside the state directory: $bad"
}
# Validated and extracted from copies in a directory only root can write: the
# archives under --from (or next to the key) could be swapped between the
# check and the extraction by whoever owns that directory.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/kodus-runtime-restore.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cp "$FROM/runtime-state.tar.gz" "$WORK/state.tar.gz"
STATE_ARCHIVE="$WORK/state.tar.gz"
check_archive "$STATE_ARCHIVE"
# The AppRole secret-ids: kept apart with the unseal key since they log in to
# the vault; only these three files.
[ -n "$CRED" ] || CRED="$KEY.credentials.tar.gz"
if [ -f "$CRED" ]; then
    cp "$CRED" "$WORK/credentials.tar.gz"
    CRED="$WORK/credentials.tar.gz"
    check_archive "$CRED"
    bad=$(tar -tzf "$CRED" | sed 's|^\./||' | grep -vxE '|openbao/?|openbao/server/?|openbao/server/(api|hub|admin)-secret-id' | head -n1 || true)
    [ -z "$bad" ] || rt_die "the credentials archive holds $bad: it only ever holds the AppRole secret-ids"
elif tar -tzf "$STATE_ARCHIVE" | grep -E '(^|/)openbao/server/api-secret-id$' >/dev/null; then
    CRED=''
else
    rt_die "the AppRole credentials ($CRED) are missing: backup.sh writes them next to the unseal key (--credentials <file>)"
fi

if [ -f "$RT_STATE/compose.env" ]; then
    rt_compose stop runtime-worker runtime-hub runtime-openbao >/dev/null 2>&1 || true
fi
# Root's files whatever the archive says (a backup of an older install has
# uid 1000 on them).
tar -C "$RT_STATE" --no-same-owner --no-same-permissions -xzf "$STATE_ARCHIVE"
[ -z "$CRED" ] || tar -C "$RT_STATE" --no-same-owner --no-same-permissions -xzf "$CRED"
rt_state_guard
mkdir -p "$RT_STATE/openbao/server"
rt_copy "$KEY" "$RT_STATE/openbao/server/unseal.key"
# The pgpass is not in the backup: written again from the restored password.
pg_port=$(rt_env_get "$RT_ROOT/.env" API_PG_DB_PORT)
rt_write_pgpass "$(rt_env_get "$RT_ROOT/.env" API_PG_DB_HOST)" "${pg_port:-5432}" \
    "$(rt_env_get "$RT_STATE/secrets.env" RUNTIME_OPENBAO_PG_PASSWORD)"
rt_state_perms

use_local_db=$(rt_env_get "$RT_ROOT/.env" USE_LOCAL_DB)
[ "${use_local_db:-true}" = false ] || rt_compose up -d --wait db_kodus_postgres
# The roles and empty databases first, with the restored passwords.
RUNTIME_INIT_MODE=roles rt_compose run --rm runtime-init
for db in kodus_runtime kodus_openbao; do
    rt_info "Restoring $db..."
    RUNTIME_INIT_MODE=restore rt_compose run --rm -T -e RUNTIME_INIT_DB="$db" runtime-init <"$FROM/$db.dump"
done
rt_ok "Restored. Start the Runtime again with: scripts/runtime/install.sh"
