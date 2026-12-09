#!/usr/bin/env bash
# Copies the Runtime files the installer vendors from a kodus-ai checkout:
# OpenBao's config, policies and break-glass script (openbao-admin.sh), the
# Runtime's grant scripts and the cell host's systemd units, each with a
# header naming the commit (after the #! line of a script). --check only
# reports drift (exit 1); a file missing upstream counts as drift.
#
# Usage: scripts/runtime/sync-from-kodus-ai.sh --from <kodus-ai checkout> [--check]
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

FROM='' CHECK=0
while [ $# -gt 0 ]; do
    case "$1" in
        --from) FROM=${2:?}; shift 2 ;;
        --check) CHECK=1; shift ;;
        -h | --help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) rt_die "unknown argument $1" ;;
    esac
done
[ -d "$FROM/apps/runtime" ] || rt_die "--from must be a kodus-ai checkout that has apps/runtime"
SHA=$(git -C "$FROM" log -1 --format=%h -- docker/openbao scripts/runtime apps/runtime-cell/internal/releasesig/keys apps/runtime-cell/deploy/docker-gvisor)
BRANCH=$(git -C "$FROM" rev-parse --abbrev-ref HEAD)

# source in kodus-ai -> destination here -> comment prefix
MAP="docker/openbao/config/openbao.hcl runtime/openbao/config/openbao.hcl #
docker/openbao/config/initialize.hcl runtime/openbao/config/initialize.hcl #
docker/openbao/policies/kodus-runtime-api.hcl runtime/openbao/policies/kodus-runtime-api.hcl #
docker/openbao/policies/kodus-runtime-hub.hcl runtime/openbao/policies/kodus-runtime-hub.hcl #
docker/openbao/policies/kodus-runtime-admin.hcl runtime/openbao/policies/kodus-runtime-admin.hcl #
docker/openbao/policies/kodus-runtime-claim-org.hcl runtime/openbao/policies/kodus-runtime-claim-org.hcl #
docker/openbao/policies/kodus-runtime-claim-environment.hcl runtime/openbao/policies/kodus-runtime-claim-environment.hcl #
docker/openbao/create-database.sql runtime/sql/openbao-database.sql --
scripts/runtime/runtime-reader-grants.sql runtime/sql/runtime-reader-grants.sql --
scripts/runtime/runtime-secrets-reader-grants.sql runtime/sql/runtime-secrets-reader-grants.sql --
scripts/runtime/openbao-admin.sh scripts/runtime/openbao-admin.sh #
scripts/runtime/openbao-claim-tokens-migrate.sh scripts/runtime/openbao-claim-tokens-migrate.sh #
apps/runtime-cell/deploy/docker-gvisor/kodus-cell.service runtime/cell/systemd/kodus-cell.service #
apps/runtime-cell/deploy/docker-gvisor/kodus-cell-egress.service runtime/cell/systemd/kodus-cell-egress.service #
apps/runtime-cell/deploy/docker-gvisor/kodus-cell-injector.service runtime/cell/systemd/kodus-cell-injector.service #
apps/runtime-cell/deploy/docker-gvisor/kodus-cell.target runtime/cell/systemd/kodus-cell.target #
apps/runtime-cell/deploy/docker-gvisor/kodus-cell.slice runtime/cell/systemd/kodus-cell.slice #
apps/runtime-cell/deploy/docker-gvisor/kodus-cell-reaper.service runtime/cell/systemd/kodus-cell-reaper.service #
apps/runtime-cell/deploy/docker-gvisor/kodus-cell-reaper.timer runtime/cell/systemd/kodus-cell-reaper.timer #"

# without_header FILE: FILE without the two lines this script adds.
without_header() {
    grep -v -E -e '^(#|--) Vendored from kodustech/kodus-ai@' -e '^(#|--) Re-sync with scripts/runtime/sync-from-kodus-ai.sh' "$1" || true
}

drift=0
while read -r src dest c; do
    if [ ! -f "$FROM/$src" ]; then
        rt_warn "$src is not in kodus-ai: $dest has no source (remove it, or map its replacement)"
        drift=1
        continue
    fi
    tmp=$(mktemp)
    {
        # A script keeps its #! line first; the header goes right after it.
        if head -n1 "$FROM/$src" | grep '^#!' >/dev/null; then head -n1 "$FROM/$src"; fi
        printf '%s Vendored from kodustech/kodus-ai@%s (%s) %s.\n' "$c" "$SHA" "$BRANCH" "$src"
        printf '%s Re-sync with scripts/runtime/sync-from-kodus-ai.sh; do not edit by hand.\n' "$c"
        if head -n1 "$FROM/$src" | grep '^#!' >/dev/null; then tail -n +2 "$FROM/$src"; else cat "$FROM/$src"; fi
    } >"$tmp"
    if [ "$CHECK" = 1 ]; then
        # Compare the content, not the header's commit.
        if [ ! -f "$RT_ROOT/$dest" ] || ! diff -q <(without_header "$tmp") <(without_header "$RT_ROOT/$dest") >/dev/null; then
            rt_warn "$dest differs from kodus-ai $src"
            drift=1
        fi
        rm -f "$tmp"
    else
        # mktemp makes it 0600: OpenBao (uid 1000) and runtime-init read these.
        case "$dest" in *.sh) chmod 0755 "$tmp" ;; *) chmod 0644 "$tmp" ;; esac
        mv "$tmp" "$RT_ROOT/$dest"
        rt_info "synced $dest"
    fi
done <<<"$MAP"
[ "$drift" = 0 ] || exit 1
[ "$CHECK" = 1 ] && rt_ok "Vendored Runtime files match kodus-ai@$SHA."
exit 0
