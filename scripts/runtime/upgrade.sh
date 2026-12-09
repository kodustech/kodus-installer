#!/usr/bin/env bash
# Upgrades the Kody Runtime control plane to the images of another product
# release, in the order the Runtime needs (kodus-ai docs/runtime/deploy-*.md):
# no claim in flight, the runtime-worker stopped (no new Run, setup or
# sandbox), a backup, then install.sh: OpenBao, the hub first (it applies the
# Runtime migrations under an advisory lock), the API (product migrations),
# the read grants again, and the runtime-worker last. Cells keep running and
# reconnect; upgrade them afterwards with cell-host.sh upgrade, staying within
# one protocol version of the hub (runtime/compatibility.tsv).
#
# OpenBao's self-initialization (initialize.hcl) only runs on an empty store,
# so the shipped policies, the claim token role and the AppRoles' settings of
# the new release reach the running OpenBao through openbao-admin.sh apply,
# with the admin AppRole's secret id the operator keeps offline: install.sh
# runs it once OpenBao is up, before the hub starts.
#
# Usage: scripts/runtime/upgrade.sh --release <r> --openbao-admin-secret-id <file> (--backup-dir <dir> --unseal-key-out <file> | --no-backup) [--wait-claims <minutes>] [--skip-license-check] [generate.sh options]
#   generate.sh options (--evidence-url, --evidence-insecure-http, --pg-sslmode,
#   --pg-ca-file, ...) go to install.sh, as for a re-install.
# Every check that can refuse (license, release, runtime/state's ownership,
# the OpenBao model, the settings generate.sh would write) runs before
# anything stops; if a step fails after the runtime-worker stopped, it is
# started again.
# Rollback: scripts/runtime/install.sh --release <previous>. The Runtime's
# migrations only add tables, so older code runs on the newer schema.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

RELEASE='' BACKUP_DIR='' KEY_OUT='' NO_BACKUP=0 WAIT_MIN=30 ADMIN_SECRET_ID='' GEN_ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --release) RELEASE=${2:?}; shift 2 ;;
        --backup-dir) BACKUP_DIR=${2:?}; shift 2 ;;
        --unseal-key-out) KEY_OUT=${2:?}; shift 2 ;;
        --no-backup) NO_BACKUP=1; shift ;;
        --wait-claims) WAIT_MIN=${2:?}; shift 2 ;;
        --openbao-admin-secret-id) ADMIN_SECRET_ID=${2:?}; shift 2 ;;
        --skip-license-check) export KODUS_RUNTIME_SKIP_LICENSE_CHECK=1; shift ;;
        -h | --help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        --rotate-certs | --evidence-insecure-http) GEN_ARGS+=("$1"); shift ;;
        --*) GEN_ARGS+=("$1" "${2:?$1 needs a value}"); shift 2 ;;
        *) rt_die "unknown argument $1" ;;
    esac
done
[ -n "$ADMIN_SECRET_ID" ] || rt_die "--openbao-admin-secret-id <file> is required: OpenBao's initialize.hcl runs on an empty store only, so the new release's policies and roles reach this OpenBao through openbao-admin.sh apply, with the admin AppRole's secret id you keep offline next to the unseal key"
[ -s "$ADMIN_SECRET_ID" ] || rt_die "--openbao-admin-secret-id $ADMIN_SECRET_ID: not found or empty"
[ -n "$RELEASE" ] || rt_die "--release is required"
[ "$NO_BACKUP" = 1 ] || { [ -n "$BACKUP_DIR" ] && [ -n "$KEY_OUT" ]; } ||
    rt_die "--backup-dir and --unseal-key-out (or --no-backup) are required"
OLD=$(rt_env_get "$RT_STATE/compose.env" KODUS_RUNTIME_RELEASE)
[ -n "$OLD" ] || rt_die "no Runtime install in $RT_STATE"
rt_state_guard
rt_openbao_model_guard
rt_require_cmds curl python3
rt_license_require
# Fails now, before anything stops, when the release has no row or no image.
[ -n "$(rt_cell_release_for "$RELEASE")" ] ||
    rt_die "no cell release in runtime/compatibility.tsv speaks the protocol of the hub of $RELEASE"
rt_image "$RELEASE" hub >/dev/null
rt_image "$RELEASE" worker >/dev/null
# The settings this install saved, with this run's options: an older install
# may hold one generate.sh now refuses (plain-HTTP evidence without
# --evidence-insecure-http). Refused here, not after the worker stopped.
"$RT_SCRIPTS_DIR/generate.sh" --check ${GEN_ARGS[@]+"${GEN_ARGS[@]}"} ||
    rt_die "generate.sh refuses this install's settings: nothing was stopped; re-run with the options it names"

rt_info "Waiting for claims in flight to end (up to $WAIT_MIN min)..."
deadline=$(($(date +%s) + WAIT_MIN * 60))
while :; do
    n=$(RUNTIME_INIT_MODE=live-claims rt_compose run --rm -T runtime-init | tr -d '[:space:]')
    [ "$n" = 0 ] && break
    [ "$(date +%s)" -ge "$deadline" ] && rt_die "$n claim(s) still pending, bound or held: wait for them, or release them from the Runtime screens"
    sleep 15
done
restart_worker() {
    local rc=$?
    [ "$rc" = 0 ] && return 0
    rt_warn "the upgrade failed (exit $rc) after the runtime-worker stopped: starting it again"
    rt_compose up -d runtime-worker || rt_warn "could not start the runtime-worker: scripts/runtime/compose.sh up -d runtime-worker"
    exit "$rc"
}
trap restart_worker EXIT
rt_compose stop runtime-worker

if [ "$NO_BACKUP" = 0 ]; then
    "$RT_SCRIPTS_DIR/backup.sh" --out "$BACKUP_DIR" --unseal-key-out "$KEY_OUT"
fi
"$RT_SCRIPTS_DIR/install.sh" --release "$RELEASE" --openbao-admin-secret-id "$ADMIN_SECRET_ID" ${GEN_ARGS[@]+"${GEN_ARGS[@]}"}
trap - EXIT
rt_ok "Runtime control plane: $OLD -> $RELEASE."
rt_info "Cells: scripts/runtime/cell-host.sh upgrade --release $(rt_cell_release_for "$RELEASE") on each cell host."
