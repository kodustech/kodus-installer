#!/usr/bin/env bash
# The Kody Runtime cell host (docs/runtime.md, "Cell host"): checks a host
# against its profile, installs gVisor (runsc, its containerd shim and its
# gvisor-bin/ sidecars) by checksum and registers runsc with Docker, installs the cell release's binaries, writes the cell's
# configuration, enrolls the cell with a one-time token, and installs the
# systemd units for the cell, the egress (proxy and resolver), the injector
# and the reaper. Linux, as root.
#
# Usage: cell-host.sh <command> [options]
#   check     [--workdir DIR] [--bundle DIR | --hub-url URL --hub-ca FILE]
#             Names every requirement this host misses; exit 1 if any.
#   install   --bundle DIR [--token-file FILE] [options below]
#   upgrade   [--release R] [--cell-image REF | --cell-bin-dir DIR]
#             Installs another cell release beside the current one and restarts on it.
#   rollback  Restarts on the release installed before the current one.
#             upgrade and rollback first wait for the claims live on the cell
#             to end: [--drain-timeout MIN] (default 30), then refuse; --force
#             restarts at once, ending their Runs.
#   install   --fleet-bootstrap FILE [options below]
#             A fleet host image (a cell base): everything `install` does except
#             to enroll and to start the cell, which enrolls itself at first boot.
#   seal      Makes an installed fleet host safe to snapshot (see "fleet hosts").
#   rotate-local-pki   Re-issues the egress, injector and observer certificates.
#   status    The units, the release, the cell id and the agent's metrics.
#   backup    --out FILE   The cell's identity, local PKI, config and bake catalog.
#   uninstall [--purge] [--remove-runsc]
#             Removes exactly what install put here ($ETC_R/installed lists
#             it): --purge also the images it pulled and --workdir;
#             --remove-runsc gVisor, only when install installed it.
#
# The cell runs here under gVisor (runsc) in this host's rootful Docker.
#
# install options:
#   --bundle DIR        runtime/state/cell-host/ of the control plane (hub CA,
#                       OpenBao CA, addresses; no OpenBao credential: the
#                       injector reads a claim's secrets with the token the hub
#                       mints for that claim)
#   --token-file FILE   the registration token (Kody Runtime > Settings > Cells);
#                       or KODUS_CELL_REGISTRATION_TOKEN. Not needed when the
#                       cell is already registered.
#   --release R         cell release (default: the bundle's, else `unreleased`)
#   --cell-image REF    the cell image (default: images.lock for the release, or
#                       KODUS_RUNTIME_CELL_IMAGE); its binaries are copied out
#   --cell-bin-dir DIR  the cell's static binaries instead of an image (local builds)
#   --workdir DIR       claims' scratch and state (default /var/lib/kodus-cell);
#                       kept across upgrades and honoured by uninstall --purge
#   --extra-cell-args "ARGS"  more flags for the cell agent (cmd/cell), appended
#                       to CELL_ARGS and kept across upgrades; "" clears them
#   --egress-allow LIST hosts every claim may reach (default: image registry,
#                       npm and the Debian, Ubuntu and Alpine mirrors)
#   --upstream-dns ADDR resolver the egress forwards to (default 1.1.1.1:53)
#   --sandbox-pool N    blank sandboxes kept ready (default 0)
#   --sandbox-memory-mb N  memory of each code sandbox, MB (default: the
#                       cell's, 2048); counted in the memory admission
#   --sandbox-cpus N    CPUs of each code sandbox (default: the cell's, 2)
#   --memory-reserve-mb N  memory the cell's admission leaves to this host, MB
#                       (default at install: what the host uses now, MemTotal
#                       less MemAvailable, plus 1024; kept across upgrades)
#   --memory-allocatable-mb N  memory the cell may commit to claims, MB
#                       (default: MemTotal less the reserve)
#   --slice-memory-max-mb N  MemoryMax of kodus-cell.slice, MB (default: the
#                       memory the cell may commit)
#   --slice-cpu-quota PCT    CPUQuota of kodus-cell.slice, percent of one CPU
#                       (default: 75% of this host's CPUs)
#   --slice-tasks-max N MAX tasks of kodus-cell.slice (default 4096). The slice
#                       is installed when the cell release's units ship it;
#                       all three are kept across upgrades
#   --metrics-port N    the agent's /metrics on 127.0.0.1 (default 9466; kept)
#   --enforcers-subnet CIDR  the /29 of the egress-injector network (default
#                       10.214.0.0/29; the egress takes .2, the injector .3; kept)
#   --gvisor-archive F  gvisor.tar.bz2 already downloaded; still checked
#                       against runtime/gvisor.tsv
#   --reinstall-runsc   replace a runsc that is already registered
#   --dev-cell          the cell runs with -dev (a dev control plane: it keeps a
#                       personal access token as the download token). Dev only
#   --builder-trust     the builder is a local build of kodus-ai builder-image/
#                       (same exec-ca-bundle patch, another digest): -gvisor-builder-trust
#   --min-free-gb N     free disk under --workdir below which the check fails
#                       (default 20, the cell's -gvisor-build-state-min-free-gb)
#   --dry-run           change nothing on this host: what install, upgrade,
#                       rollback or rotate-local-pki would write goes under a
#                       staging directory instead, and what they would run
#                       (Docker, systemd, runsc install, cell register) is
#                       printed; uninstall prints what it would remove
#   --dry-run-dir DIR   that staging directory (default: a new one under $TMPDIR)
#
# fleet hosts (docs/runtime/host-providers.md section 8; kodus-ai):
#   install --fleet-bootstrap FILE installs gVisor, the cell release, the
#   configuration and every unit as `install --bundle` does, but registers
#   nothing, generates no certificate and starts nothing. The hub URL and the
#   hub CA come from FILE at first boot: the host's provider writes it (boat:
#   /tmp/kodus-enroll.json; JSON hubUrl, hubCa, token) before the host is
#   ready, and kodus-cell-enroll.service waits for it (--wait-timeout, default
#   300 s), runs `cell register -bootstrap FILE` (which deletes it once the hub
#   answered) and writes the cell's local PKI and its id; the injector, the
#   egress and the cell start only after that. A host with an identity skips
#   it. No --bundle, --token-file or secret is taken: the image holds no
#   identity and no OpenBao AppRole, so its injector runs without a secret
#   store (claims with org secrets are not served by it).
#   seal removes the cell's workload, the identity, the local PKI (keys, policy
#   key, certificates), the cell id, the bootstrap file and the files the cell
#   left in /tmp, arms the first-boot enrollment again, and stops the cell last:
#   the cell gone from the hub means the host is sealed. The release, gVisor,
#   Docker's images and the work directory stay. Run it as the last step before
#   the host is saved as an image.
#
# Test hooks (honoured only with KODUS_RUNTIME_TEST_MODE=1): KODUS_CELL_ROOT
# (a prefix for every path written), KODUS_CELL_DOCKER, KODUS_CELL_SYSTEMCTL,
# KODUS_CELL_CGROUP_ROOT, KODUS_CELL_SYSTEMD_RUN, KODUS_CELL_HOSTINIT_SOCKET,
# KODUS_CELL_WAIT_STEP (seconds between looks at the bootstrap file),
# KODUS_CELL_RUNSC_WAIT_S (seconds Docker gets to list runsc after its reload).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { sed -n '2,/^set -euo/p' "$0" | sed -e '/^set -euo/d' -e 's/^# \{0,1\}//'; }

PREFIX=$(rt_hook KODUS_CELL_ROOT '')
DOCKER=$(rt_hook KODUS_CELL_DOCKER docker)
SYSTEMCTL=$(rt_hook KODUS_CELL_SYSTEMCTL systemctl)
CGROUP_FS=$(rt_hook KODUS_CELL_CGROUP_ROOT /sys/fs/cgroup)
SYSTEMD_RUN=$(rt_hook KODUS_CELL_SYSTEMD_RUN /run/systemd/system)
HOSTINIT_SOCK=$(rt_hook KODUS_CELL_HOSTINIT_SOCKET /run/kodus-hostinit/control.sock)
WAIT_STEP=$(rt_hook KODUS_CELL_WAIT_STEP 1)
RUNSC_WAIT_S=$(rt_hook KODUS_CELL_RUNSC_WAIT_S 30)

# Real paths (what the units and the config name) and where they are written.
ETC_R=/etc/kodus/cell
OPT_R=/opt/kodus-cell
ETC="$PREFIX$ETC_R"
OPT="$PREFIX$OPT_R"
UNITS="$PREFIX/etc/systemd/system"
REAPER_ENV_R=/etc/kodus/cell-reaper.env
REAPER_ENV="$PREFIX$REAPER_ENV_R"
LOCAL_BIN="$PREFIX/usr/local/bin"
FLEET_ENROLL_UNIT=kodus-cell-enroll.service
FLEET_SEAL_UNIT=kodus-cell-seal.service
FLEET_DROPIN=10-fleet-enroll.conf
FLEET_DROPIN_UNITS="kodus-cell-injector.service kodus-cell-egress.service kodus-cell.service"
FLEET_DEFAULT_BOOTSTRAP=/tmp/kodus-enroll.json
# What cell.yaml names until the host enrolls (the real URL comes from the bootstrap file).
FLEET_HUB_PLACEHOLDER=wss://not-enrolled.invalid/cells
HOST_DIR_R=/opt/kodus-cell/host
HOST_DIR="$PREFIX$HOST_DIR_R"
# kodus-ai apps/runtime-cell/deploy/docker-gvisor (runtime/cell/systemd). The
# slice is started by the units that name it (Slice=kodus-cell.slice): it is
# installed, never enabled or started on its own.
UNIT_NAMES="kodus-cell-injector.service kodus-cell-egress.service kodus-cell.service kodus-cell.target kodus-cell.slice kodus-cell-reaper.service kodus-cell-reaper.timer"
EGRESS_NAME=kodus-cell-egress
INJECTOR_NAME=kodus-cell-injector
# The internal network the egress reaches the injector on, with fixed
# addresses: outside the claims' pool (10.213.0.0/16) and this host's other
# networks (kodus-ai apps/runtime-cell/scripts/dev-gvisor-cell.sh).
ENFORCERS_NAME=kodus-cell-enforcers
DEFAULT_ENFORCERS_SUBNET=10.214.0.0/29 DEFAULT_EGRESS_ENFORCER_IP=10.214.0.2 DEFAULT_INJECTOR_ENFORCER_IP=10.214.0.3
# Where the cell takes each claim network's /24 (kodus-ai apps/runtime-cell
# internal/placement/docker DefaultPool); not a setting of the cell.
CLAIM_POOL=10.213.0.0/16
# The control ports the egress and injector units publish on 127.0.0.1 (fixed
# in the units), and the agent's metrics (cell.yaml metricsAddr).
EGRESS_CONTROL_PORT=9443 INJECTOR_CONTROL_PORT=9445 DEFAULT_METRICS_PORT=9466
# The public roots the cell bundles with the injector's CA for the machines of
# a claim with org secrets: the host's own trust store (kodus-ai
# apps/runtime-cell/internal/machinetrust SystemRootFiles).
SYSTEM_ROOT_FILES="/etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/pki/tls/cacert.pem /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem /etc/ssl/cert.pem"
GVISOR_BASE=https://storage.googleapis.com/gvisor/releases/release
DEFAULT_EGRESS_ALLOW=registry-1.docker.io,auth.docker.io,production.cloudfront.docker.com,registry.npmjs.org,deb.debian.org,security.debian.org,archive.ubuntu.com,security.ubuntu.com,ports.ubuntu.com,dl-cdn.alpinelinux.org

COMMAND=${1:-}
[ $# -gt 0 ] && shift
BUNDLE='' TOKEN_FILE='' RELEASE='' CELL_IMAGE_ARG='' CELL_BIN_DIR='' WORKDIR_R='' DEFAULT_WORKDIR=/var/lib/kodus-cell
EXTRA_CELL_ARGS='' EXTRA_CELL_ARGS_SET=0 MEMORY_RESERVE_MB='' MEMORY_ALLOCATABLE_MB=''
SLICE_MEMORY_MAX_MB='' SLICE_CPU_QUOTA='' SLICE_TASKS_MAX='' METRICS_PORT=''
EGRESS_ALLOW='' UPSTREAM_DNS='' SANDBOX_POOL='' SANDBOX_MEMORY_MB='' SANDBOX_CPUS='' GVISOR_ARCHIVE='' REINSTALL_RUNSC=0
ENFORCERS_SUBNET='' EGRESS_ENFORCER_IP='' INJECTOR_ENFORCER_IP=''
DRAIN_TIMEOUT_MIN=30 FORCE=0
DRY_RUN_DIR='' DRY_RUN=0 HUB_URL='' HUB_CA='' OUT='' PURGE=0 REMOVE_RUNSC=0 MIN_FREE_GB=20
FLEET_BOOTSTRAP='' WAIT_TIMEOUT=300 DEV_CELL=0 BUILDER_TRUST=0
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle) BUNDLE=${2:?}; shift 2 ;;
        --token-file) TOKEN_FILE=${2:?}; shift 2 ;;
        --fleet-bootstrap) FLEET_BOOTSTRAP=${2:?}; shift 2 ;;
        --dev-cell) DEV_CELL=1; shift ;;
        --builder-trust) BUILDER_TRUST=1; shift ;;
        --wait-timeout) WAIT_TIMEOUT=${2:?}; shift 2 ;;
        --release) RELEASE=${2:?}; shift 2 ;;
        --cell-image) CELL_IMAGE_ARG=${2:?}; shift 2 ;;
        --cell-bin-dir) CELL_BIN_DIR=${2:?}; shift 2 ;;
        --workdir) WORKDIR_R=${2:?}; shift 2 ;;
        --extra-cell-args) EXTRA_CELL_ARGS=${2?}; EXTRA_CELL_ARGS_SET=1; shift 2 ;;
        --egress-allow) EGRESS_ALLOW=${2:?}; shift 2 ;;
        --upstream-dns) UPSTREAM_DNS=${2:?}; shift 2 ;;
        --sandbox-pool) SANDBOX_POOL=${2:?}; shift 2 ;;
        --sandbox-memory-mb) SANDBOX_MEMORY_MB=${2:?}; shift 2 ;;
        --sandbox-cpus) SANDBOX_CPUS=${2:?}; shift 2 ;;
        --memory-reserve-mb) MEMORY_RESERVE_MB=${2:?}; shift 2 ;;
        --memory-allocatable-mb) MEMORY_ALLOCATABLE_MB=${2:?}; shift 2 ;;
        --slice-memory-max-mb) SLICE_MEMORY_MAX_MB=${2:?}; shift 2 ;;
        --slice-cpu-quota) SLICE_CPU_QUOTA=${2:?}; shift 2 ;;
        --slice-tasks-max) SLICE_TASKS_MAX=${2:?}; shift 2 ;;
        --metrics-port) METRICS_PORT=${2:?}; shift 2 ;;
        --enforcers-subnet)
            ENFORCERS_SUBNET=${2:?}
            [[ $ENFORCERS_SUBNET =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)/29$ ]] || rt_die "--enforcers-subnet $ENFORCERS_SUBNET: a /29 (a.b.c.d/29)"
            EGRESS_ENFORCER_IP="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${BASH_REMATCH[3]}.$((BASH_REMATCH[4] + 2))"
            INJECTOR_ENFORCER_IP="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${BASH_REMATCH[3]}.$((BASH_REMATCH[4] + 3))"
            shift 2
            ;;
        --gvisor-archive) GVISOR_ARCHIVE=${2:?}; shift 2 ;;
        --reinstall-runsc) REINSTALL_RUNSC=1; shift ;;
        --min-free-gb) MIN_FREE_GB=${2:?}; shift 2 ;;
        --hub-url) HUB_URL=${2:?}; shift 2 ;;
        --hub-ca) HUB_CA=${2:?}; shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        --purge) PURGE=1; shift ;;
        --remove-runsc) REMOVE_RUNSC=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --dry-run-dir) DRY_RUN_DIR=${2:?}; shift 2 ;;
        --drain-timeout) DRAIN_TIMEOUT_MIN=${2:?}; shift 2 ;;
        --force) FORCE=1; shift ;;
        -h | --help) usage; exit 0 ;;
        *) rt_die "unknown option $1 (see --help)" ;;
    esac
done
# The work directory the installed cell runs with (cell.env) unless --workdir
# names another: an upgrade, a backup and uninstall --purge use the same one.
[ -n "$WORKDIR_R" ] || WORKDIR_R=$(rt_env_get "$ETC/cell.env" KODUS_CELL_WORKDIR)
WORKDIR_R=${WORKDIR_R:-$DEFAULT_WORKDIR}
case "$WORKDIR_R" in
    *[!A-Za-z0-9/._-]*) rt_die "--workdir $WORKDIR_R: letters, digits and / . _ - only" ;;
    /*) ;;
    *) rt_die "--workdir $WORKDIR_R: an absolute path" ;;
esac
WORKDIR="$PREFIX$WORKDIR_R"

# settings_defaults [from-installed]: what a flag did not set comes from the
# installed cell (upgrade) or the default.
settings_defaults() {
    if [ "${1:-}" = from-installed ] && [ -s "$ETC/cell.env" ]; then
        [ -n "$EGRESS_ALLOW" ] || EGRESS_ALLOW=$(rt_env_get "$ETC/cell.env" KODUS_CELL_EGRESS_ALLOW)
        [ -n "$UPSTREAM_DNS" ] || UPSTREAM_DNS=$(rt_env_get "$ETC/cell.env" UPSTREAM_DNS)
        [ -n "$SANDBOX_POOL" ] || SANDBOX_POOL=$(rt_env_get "$ETC/cell.env" KODUS_CELL_SANDBOX_POOL)
        [ -n "$SANDBOX_MEMORY_MB" ] || SANDBOX_MEMORY_MB=$(rt_env_get "$ETC/cell.env" KODUS_CELL_SANDBOX_MEMORY_MB)
        [ -n "$SANDBOX_CPUS" ] || SANDBOX_CPUS=$(rt_env_get "$ETC/cell.env" KODUS_CELL_SANDBOX_CPUS)
        [ -n "$RELEASE" ] || RELEASE=$(rt_env_get "$ETC/cell.env" KODUS_CELL_RELEASE)
        [ -n "$ENFORCERS_SUBNET" ] || ENFORCERS_SUBNET=$(rt_env_get "$ETC/cell.env" ENFORCERS_SUBNET)
        [ -n "$EGRESS_ENFORCER_IP" ] || EGRESS_ENFORCER_IP=$(rt_env_get "$ETC/cell.env" EGRESS_ENFORCER_IP)
        [ -n "$INJECTOR_ENFORCER_IP" ] || INJECTOR_ENFORCER_IP=$(rt_env_get "$ETC/cell.env" INJECTOR_ENFORCER_IP)
        [ "$EXTRA_CELL_ARGS_SET" = 1 ] || EXTRA_CELL_ARGS=$(rt_env_get "$ETC/cell.env" KODUS_CELL_EXTRA_ARGS)
        [ -n "$MEMORY_RESERVE_MB" ] || MEMORY_RESERVE_MB=$(rt_env_get "$ETC/cell.env" KODUS_CELL_MEMORY_RESERVE_MB)
        [ -n "$MEMORY_ALLOCATABLE_MB" ] || MEMORY_ALLOCATABLE_MB=$(rt_env_get "$ETC/cell.env" KODUS_CELL_MEMORY_ALLOCATABLE_MB)
        [ -n "$SLICE_MEMORY_MAX_MB" ] || SLICE_MEMORY_MAX_MB=$(rt_env_get "$ETC/cell.env" KODUS_CELL_SLICE_MEMORY_MAX_MB)
        [ -n "$SLICE_CPU_QUOTA" ] || SLICE_CPU_QUOTA=$(rt_env_get "$ETC/cell.env" KODUS_CELL_SLICE_CPU_QUOTA)
        [ -n "$SLICE_TASKS_MAX" ] || SLICE_TASKS_MAX=$(rt_env_get "$ETC/cell.env" KODUS_CELL_SLICE_TASKS_MAX)
        [ -n "$METRICS_PORT" ] || METRICS_PORT=$(rt_env_get "$ETC/cell.env" KODUS_CELL_METRICS_PORT)
    fi
    # The reserve is read once, at install, before the cell holds any memory:
    # what the host's other apps (Kodus itself, on a shared server) use then,
    # plus the cell's own 1 GB. Once a cell is installed, every command keeps
    # it (check, a re-install, an upgrade): its claims would count as the
    # host's otherwise.
    [ -n "$MEMORY_RESERVE_MB" ] || MEMORY_RESERVE_MB=$(rt_env_get "$ETC/cell.env" KODUS_CELL_MEMORY_RESERVE_MB)
    if [ -z "$MEMORY_RESERVE_MB" ]; then
        local total avail
        total=$(meminfo_mb MemTotal) avail=$(meminfo_mb MemAvailable)
        MEMORY_RESERVE_MB=$((HOST_RESERVE_MB + (total > avail ? total - avail : 0)))
    fi
    case "$MEMORY_RESERVE_MB" in '' | *[!0-9]*) rt_die "--memory-reserve-mb $MEMORY_RESERVE_MB: a whole number of MB" ;; esac
    case "$MEMORY_ALLOCATABLE_MB" in '' | 0) MEMORY_ALLOCATABLE_MB='' ;; *[!0-9]*) rt_die "--memory-allocatable-mb $MEMORY_ALLOCATABLE_MB: a whole number of MB" ;; esac
    # kodus-cell.slice: the cell's units together never take more than the
    # cell may commit, three quarters of the CPUs, or 4096 tasks.
    if [ -z "$SLICE_MEMORY_MAX_MB" ]; then
        local mem_total
        mem_total=$(meminfo_mb MemTotal)
        SLICE_MEMORY_MAX_MB=${MEMORY_ALLOCATABLE_MB:-$((mem_total - MEMORY_RESERVE_MB))}
        # Never above the host's memory, and no invented limit when nothing
        # is left for the cell.
        [ "$SLICE_MEMORY_MAX_MB" -le "$mem_total" ] || SLICE_MEMORY_MAX_MB=$mem_total
        [ "$SLICE_MEMORY_MAX_MB" -gt 0 ] ||
            rt_die "nothing on this host for the cell: MemTotal ${mem_total} MB less a ${MEMORY_RESERVE_MB} MB reserve for this host's other apps and the cell. FIX: free memory on this host or add more; on a host of its own only, a smaller --memory-reserve-mb"
    fi
    [ -n "$SLICE_CPU_QUOTA" ] || SLICE_CPU_QUOTA=$(($(host_cpus) * 75))
    SLICE_TASKS_MAX=${SLICE_TASKS_MAX:-4096}
    METRICS_PORT=${METRICS_PORT:-$DEFAULT_METRICS_PORT}
    case "$METRICS_PORT" in '' | *[!0-9]*) rt_die "--metrics-port $METRICS_PORT: a port number" ;; esac
    local v
    for v in "--slice-memory-max-mb:$SLICE_MEMORY_MAX_MB" "--slice-cpu-quota:$SLICE_CPU_QUOTA" "--slice-tasks-max:$SLICE_TASKS_MAX"; do
        case "${v#*:}" in '' | 0 | *[!0-9]*) rt_die "${v%%:*} ${v#*:}: a whole number above 0" ;; esac
    done
    # cell.env holds them in double quotes, and systemd splits them on spaces.
    case "$EXTRA_CELL_ARGS" in
        *[\"\\\$\`\']* | *$'\n'*) rt_die "--extra-cell-args: no quotes, backslashes, \$ or backticks (flags and values separated by spaces)" ;;
    esac
    ENFORCERS_SUBNET=${ENFORCERS_SUBNET:-$DEFAULT_ENFORCERS_SUBNET}
    EGRESS_ENFORCER_IP=${EGRESS_ENFORCER_IP:-$DEFAULT_EGRESS_ENFORCER_IP}
    INJECTOR_ENFORCER_IP=${INJECTOR_ENFORCER_IP:-$DEFAULT_INJECTOR_ENFORCER_IP}
    EGRESS_ALLOW=${EGRESS_ALLOW:-$DEFAULT_EGRESS_ALLOW}
    UPSTREAM_DNS=${UPSTREAM_DNS:-1.1.1.1:53}
    SANDBOX_POOL=${SANDBOX_POOL:-0}
    # Empty sizes leave the cell's defaults (cmd/cell/sandbox.go). The cell
    # refuses a size its host cannot hold; these only catch a typo early.
    case "$SANDBOX_POOL" in '' | *[!0-9]*) rt_die "--sandbox-pool $SANDBOX_POOL: a whole number" ;; esac
    case "$SANDBOX_MEMORY_MB" in
        '') ;;
        *[!0-9]*) rt_die "--sandbox-memory-mb $SANDBOX_MEMORY_MB: a whole number of MB" ;;
        *) [ "$SANDBOX_MEMORY_MB" -ge 512 ] || rt_die "--sandbox-memory-mb $SANDBOX_MEMORY_MB: at least 512 (a review's clone and tools)" ;;
    esac
    case "$SANDBOX_CPUS" in
        '') ;;
        *[!0-9]*) rt_die "--sandbox-cpus $SANDBOX_CPUS: a whole number" ;;
        *) [ "$SANDBOX_CPUS" -ge 1 ] || rt_die "--sandbox-cpus $SANDBOX_CPUS: at least 1" ;;
    esac
}

# begin_dry_run: under --dry-run, every path this script writes moves under
# a staging directory, seeded with copies of what install, upgrade, rollback
# and rotate-local-pki read on this host (the cell's config and identity, the
# current and previous releases' config and units). Nothing written by the
# rest of the command reaches this host; what it would run is printed (run).
begin_dry_run() {
    [ "$DRY_RUN" = 1 ] || return 0
    local host=$PREFIX stage r rel f
    stage=${DRY_RUN_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/kodus-cell-dry-run.XXXXXX")}
    case "$stage" in /*) ;; *) stage="$(pwd)/$stage" ;; esac
    stage=${stage%/}
    [ -n "$stage" ] && [ "$stage" != "$host" ] || rt_die "--dry-run-dir $stage: a directory of its own, not this host's root"
    mkdir -p "$stage"
    if [ -d "$host$ETC_R" ]; then
        mkdir -p "$stage${ETC_R%/*}"
        cp -Rp "$host$ETC_R" "$stage$ETC_R" 2>/dev/null || rt_warn "dry run: $ETC_R is not readable here (run as root); staged without it"
    fi
    if [ -f "$host$REAPER_ENV_R" ]; then
        cp -p "$host$REAPER_ENV_R" "$stage$REAPER_ENV_R" 2>/dev/null || true
    fi
    for r in current previous; do
        rel=$(readlink "$host$OPT_R/$r" 2>/dev/null) || continue
        mkdir -p "$stage$OPT_R" "$stage$rel"
        ln -sfn "$rel" "$stage$OPT_R/$r"
        for f in cell.env cell.yaml cell-reaper.env source systemd; do
            [ ! -e "$host$rel/$f" ] || cp -Rp "$host$rel/$f" "$stage$rel/" 2>/dev/null || true
        done
    done
    PREFIX=$stage DRY_RUN_STAGE=$stage
    ETC="$PREFIX$ETC_R" OPT="$PREFIX$OPT_R" UNITS="$PREFIX/etc/systemd/system"
    REAPER_ENV="$PREFIX$REAPER_ENV_R" LOCAL_BIN="$PREFIX/usr/local/bin" SIDECARS="$PREFIX/usr/local/bin/gvisor-bin"
    WORKDIR="$PREFIX$WORKDIR_R" HOST_DIR="$PREFIX$HOST_DIR_R"
    rt_info "Dry run: nothing on this host changes; what would be written goes under $stage"
}
DRY_RUN_STAGE=''

# discard_dry_run_leftovers: an identity with .dry-ca.key was written by the
# --dry-run of an earlier cell-host.sh (a throwaway cell-dry-run identity, the
# config and PKI made with it), never by cell register: nothing of it is kept.
discard_dry_run_leftovers() {
    [ "$DRY_RUN" = 0 ] && [ -e "$ETC/identity/.dry-ca.key" ] || return 0
    rt_warn "$ETC_R holds what an earlier --dry-run wrote (the cell-dry-run identity): removed, the cell registers for real"
    rm -rf "${ETC:?}"
}

run() { # run CMD...: changes the host; printed instead under --dry-run
    if [ "$DRY_RUN" = 1 ]; then
        printf '[dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
bytes_free_gb() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { printf "%d", $4 / 1048576 }'; }
existing_parent() {
    local d=$1
    while [ ! -e "$d" ] && [ "$d" != / ]; do d=$(dirname "$d"); done
    printf '%s' "$d"
}

# --- bundle ----------------------------------------------------------------
load_bundle() {
    [ -n "$BUNDLE" ] || return 0
    [ -f "$BUNDLE/cell-host.conf" ] || rt_die "$BUNDLE/cell-host.conf not found: --bundle is runtime/state/cell-host/ of the control plane"
    local v
    v=$(rt_env_get "$BUNDLE/cell-host.conf" HUB_URL)
    [ -n "$HUB_URL" ] || HUB_URL=$v
    [ -n "$HUB_CA" ] || HUB_CA="$BUNDLE/hub-ca.pem"
    OPENBAO_ADDR=$(rt_env_get "$BUNDLE/cell-host.conf" OPENBAO_ADDR)
    GIT_API=$(rt_env_get "$BUNDLE/cell-host.conf" GIT_API)
    v=$(rt_env_get "$BUNDLE/cell-host.conf" KODUS_RUNTIME_CELL_RELEASE)
    [ -n "$RELEASE" ] || RELEASE=$v
}
OPENBAO_ADDR='' GIT_API=''

hub_https() { # wss://host:port/cells -> https://host:port
    local hp=${HUB_URL#*://}
    printf 'https://%s' "${hp%%/*}"
}

# --- checks -----------------------------------------------------------------
MISSING=() WARNINGS=() OKS=()
miss() { MISSING+=("$1"); }
warn() { WARNINGS+=("$1"); }
ok() { OKS+=("$1"); }

check_common_linux() {
    local kernel arch os
    os=$(uname -s)
    if [ "$os" != Linux ]; then
        miss "Linux is required (this host runs $os)"
        return 1
    fi
    arch=$(uname -m)
    case "$arch" in
        x86_64 | aarch64) ok "architecture $arch" ;;
        *) miss "architecture $arch is not supported: x86_64 or aarch64" ;;
    esac
    kernel=$(uname -r)
    KERNEL_VERSION=${kernel%%-*}
    ok "kernel $kernel"
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        ok "distribution $(. /etc/os-release && printf '%s' "${PRETTY_NAME:-$ID}")"
    fi
    check_systemd
}

# The units run under systemd, or under kodus hostinit on a VM whose init is
# not systemd (an agent37 host): it reads the same units and answers
# systemctl and journalctl, and its control socket says it is running.
check_systemd() {
    if [ -d "$SYSTEMD_RUN" ]; then
        ok "systemd"
    elif [ -S "$HOSTINIT_SOCK" ]; then
        ok "systemd units run by kodus hostinit ($HOSTINIT_SOCK)"
    else
        miss "systemd is not running ($SYSTEMD_RUN is absent, and so is kodus hostinit's $HOSTINIT_SOCK): the cell, egress, injector and reaper run as systemd units"
    fi
}

check_trust_roots() {
    local f
    for f in $SYSTEM_ROOT_FILES; do
        if grep -q 'BEGIN CERTIFICATE' "$PREFIX$f" 2>/dev/null; then
            ok "public roots for claims with secrets: $f"
            return 0
        fi
    done
    miss "no system CA bundle ($SYSTEM_ROOT_FILES): install ca-certificates; the cell bundles it with the injector's CA for the machines of a claim with org secrets"
}

check_tools() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || miss "command '$t' is not installed"
    done
}

check_docker() {
    local server rootless
    if ! command -v "$DOCKER" >/dev/null 2>&1; then
        miss "Docker Engine is not installed (docker CLI not found)"
        return 1
    fi
    if ! server=$("$DOCKER" version --format '{{.Server.Version}}' 2>/dev/null) || [ -z "$server" ]; then
        miss "the Docker daemon does not answer ('docker version' failed): start it, and run this as root"
        return 1
    fi
    if ver_ge "$server" 24.0; then
        ok "Docker Engine $server"
        ver_ge "$server" 25.0 || warn "Docker Engine $server: below 25.0 (API 1.44) healthchecks get no start_interval, so boots and resets are slower"
    else
        miss "Docker Engine $server is too old: 24.0 or later"
    fi
    rootless=$("$DOCKER" info --format '{{json .SecurityOptions}}' 2>/dev/null || true)
    case "$rootless" in
        *rootless*) miss "Docker runs rootless: the cell needs rootful Docker (it runs containers with --runtime runsc and owns their networks)" ;;
    esac
}

runsc_registered() {
    "$DOCKER" info --format '{{json .Runtimes}}' 2>/dev/null | grep '"runsc"' >/dev/null
}

check_runsc() {
    if runsc_registered; then
        ok "runsc registered as a Docker runtime"
    else
        miss "runsc is not registered as a Docker runtime named \"runsc\" (Docker's daemon.json \"runtimes\"): 'cell-host.sh install' installs gVisor $(gvisor_release) and registers it; without it the cell refuses to start"
    fi
}

check_cgroup_v2() { # check_cgroup_v2 required|optional
    local fs
    fs=$(stat -f -c %T "$CGROUP_FS" 2>/dev/null || echo unknown)
    if [ "$fs" = cgroup2fs ]; then
        ok "cgroup v2"
    elif [ "$1" = required ]; then
        miss "cgroup v2 is required ($CGROUP_FS is $fs): boot with systemd.unified_cgroup_hierarchy=1"
    else
        warn "cgroup v1 ($CGROUP_FS is $fs): the limits of kodus-cell.slice (MemoryMax, CPUQuota, TasksMax) are not all enforced. FIX: boot with systemd.unified_cgroup_hierarchy=1"
    fi
}

# /proc/meminfo, or a test's (KODUS_CELL_MEMINFO under KODUS_RUNTIME_TEST_MODE=1).
MEMINFO=/proc/meminfo
[ "${KODUS_RUNTIME_TEST_MODE:-0}" != 1 ] || MEMINFO=${KODUS_CELL_MEMINFO:-$MEMINFO}
HOST_RESERVE_MB=1024 MIN_CLAIM_MB=4096
host_cpus() { getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 1; }
meminfo_mb() {
    [ -r "$MEMINFO" ] || { echo 0; return 0; }
    awk -v k="$1:" '$1 == k { printf "%d", $2 / 1024; found = 1 } END { if (!found) printf "0" }' "$MEMINFO"
}

workdir_fs() { stat -f -c %T "$(existing_parent "$WORKDIR")" 2>/dev/null || echo unknown; }

check_disk_gvisor() {
    local fs free
    fs=$(workdir_fs)
    case "$fs" in
        xfs | btrfs) ok "$WORKDIR_R on $fs (reflink: a pull request's build reads the environment's build state through a clone)" ;;
        *) warn "$WORKDIR_R is on $fs: build state is read through the kernel's overlay, where most Node builds fail once and run again cold; XFS or btrfs avoids it" ;;
    esac
    free=$(bytes_free_gb "$(existing_parent "$WORKDIR")")
    if [ -n "$free" ] && [ "$free" -lt "$MIN_FREE_GB" ]; then
        miss "$WORKDIR_R has ${free} GB free: at least $MIN_FREE_GB GB (the build state's floor), 100 GB recommended"
    elif [ -n "$free" ] && [ "$free" -lt 100 ]; then
        warn "$WORKDIR_R has ${free} GB free: 100 GB recommended (images, build state, the registry mirror)"
    fi
    check_docker_root
}

# Images, build layers and the claims' containers land in Docker's data root,
# which every other container of the host shares. The cell stops its claims
# under -disk-min-free-gb (5) there and creates no workload under twice it
# (kodus-ai apps/runtime-cell/cmd/cell/config.go); it reads /var/lib/docker
# unless told -docker-data-root.
DOCKER_ROOT_MIN_FREE_GB=10 DOCKER_ROOT_WARN_FREE_GB=40
check_docker_root() {
    local root free
    root=$("$DOCKER" info --format '{{.DockerRootDir}}' 2>/dev/null || true)
    [ -n "$root" ] || return 0
    free=$(bytes_free_gb "$(existing_parent "$PREFIX$root")")
    [ -n "$free" ] || return 0
    if [ "$free" -lt "$DOCKER_ROOT_MIN_FREE_GB" ]; then
        miss "Docker's data root $root has ${free} GB free: the cell creates no workload under ${DOCKER_ROOT_MIN_FREE_GB} GB there, and fills what this host's other containers share. FIX: docker system df, then docker image prune / docker builder prune; or move Docker's data-root (daemon.json) to a larger disk"
    elif [ "$free" -lt "$DOCKER_ROOT_WARN_FREE_GB" ]; then
        warn "Docker's data root $root has ${free} GB free: ${DOCKER_ROOT_WARN_FREE_GB} GB or more recommended (the cell's images and each claim's builds). FIX: docker system df, then prune what is unused, or a larger disk"
    fi
    if [ "$root" != /var/lib/docker ]; then
        case " $EXTRA_CELL_ARGS " in
            *" -docker-data-root "*) ;;
            *) warn "Docker's data root is $root: the cell's disk watchdog reads /var/lib/docker unless told. FIX: --extra-cell-args \"-docker-data-root $root\"" ;;
        esac
    fi
}

# The memory the cell may commit is checked against one claim of the cell's
# default size: -gvisor-mem-limit, 4g when empty (kodus-ai
# apps/runtime-cell/cmd/cell/config.go); a smaller host admits no claim.
check_memory() {
    local total avail alloc
    total=$(meminfo_mb MemTotal) avail=$(meminfo_mb MemAvailable)
    alloc=${MEMORY_ALLOCATABLE_MB:-$((total - MEMORY_RESERVE_MB))}
    if [ "$alloc" -lt "$MIN_CLAIM_MB" ]; then
        miss "the cell may commit ${alloc} MB to claims (MemTotal ${total} MB less a ${MEMORY_RESERVE_MB} MB reserve for this host's other apps and the cell): below one claim of the cell's default size (${MIN_CLAIM_MB} MB). FIX: free memory on this host or add more; on a host of its own only, a smaller --memory-reserve-mb"
        return 0
    fi
    if [ -n "$MEMORY_ALLOCATABLE_MB" ] && [ "$MEMORY_ALLOCATABLE_MB" -gt "$avail" ]; then
        warn "--memory-allocatable-mb $MEMORY_ALLOCATABLE_MB is more than the ${avail} MB free now: claims would take memory this host's other apps use. FIX: --memory-allocatable-mb $((avail > HOST_RESERVE_MB ? avail - HOST_RESERVE_MB : 0)) or less"
    fi
    if [ "$alloc" -lt $((2 * MIN_CLAIM_MB)) ]; then
        warn "the cell may commit ${alloc} MB to claims: one claim of the default size at a time (16 GB hosts run more)"
    else
        ok "the cell may commit ${alloc} MB to claims (MemTotal ${total} MB, ${MEMORY_RESERVE_MB} MB reserved for this host)"
    fi
}

check_hub() {
    [ -n "$HUB_URL" ] || return 0
    if [ -z "$HUB_CA" ] || [ ! -s "$HUB_CA" ]; then
        miss "the hub CA ($HUB_CA) is missing: copy runtime/state/cell-host/ from the control plane"
        return 0
    fi
    if curl -fsS --max-time 10 --cacert "$HUB_CA" "$(hub_https)/health" >/dev/null 2>&1; then
        ok "hub $(hub_https) answers /health with the hub CA"
    elif [ "$DRY_RUN" = 1 ]; then
        warn "the hub at $(hub_https) does not answer /health (dry run: nothing contacts it)"
    else
        miss "the hub at $(hub_https) does not answer /health with the CA in $HUB_CA (port 3410 reachable? RUNTIME_HUB_HOST in the hub's certificate?)"
    fi
}

# --- ports and subnets ---------------------------------------------------------
listening_ports() { # the TCP ports something listens on here, one a line
    if command -v ss >/dev/null 2>&1; then
        ss -Hltn 2>/dev/null | awk '{ n = split($4, a, ":"); print a[n] }'
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltn 2>/dev/null | awk 'NR > 2 { n = split($4, a, ":"); print a[n] }'
    else
        return 1
    fi
}

port_is_the_cells() { # port_is_the_cells PORT: the cell's own (re-install, upgrade)
    if [ "$1" = "$METRICS_PORT" ]; then
        "$SYSTEMCTL" is-active kodus-cell.service >/dev/null 2>&1
    else
        "$DOCKER" ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -E "^kodus-cell-(egress|injector) .*:$1->" >/dev/null
    fi
}

check_ports() {
    local listening p what
    if ! listening=$(listening_ports); then
        warn "neither ss nor netstat is installed: ports $EGRESS_CONTROL_PORT, $INJECTOR_CONTROL_PORT and $METRICS_PORT on 127.0.0.1 not checked"
        return 0
    fi
    for p in "$EGRESS_CONTROL_PORT:the egress's control port" "$INJECTOR_CONTROL_PORT:the injector's control port" "$METRICS_PORT:the agent's metrics"; do
        what=${p#*:} p=${p%%:*}
        if printf '%s\n' "$listening" | grep -x -- "$p" >/dev/null && ! port_is_the_cells "$p"; then
            if [ "$p" = "$METRICS_PORT" ]; then
                miss "127.0.0.1:$p ($what) is taken by another program (ss -ltnp 'sport = :$p' names it). FIX: --metrics-port <a free port>"
            else
                miss "127.0.0.1:$p ($what) is taken by another program (ss -ltnp 'sport = :$p' names it; Portainer uses 9443). FIX: move that program off port $p; the cell's units publish it and cannot move it"
            fi
        fi
    done
}

# cidr_overlap A B: true when two IPv4 CIDRs share an address.
ip4_int() { local IFS=.; set -- $1; printf '%d' $(((${1:-0} << 24) + (${2:-0} << 16) + (${3:-0} << 8) + ${4:-0})); }
cidr_overlap() {
    local a=${1%/*} al=${1#*/} b=${2%/*} bl=${2#*/} l mask
    case "$1$2" in *:*) return 1 ;; esac
    [ "$al" != "$1" ] || al=32
    [ "$bl" != "$2" ] || bl=32
    l=$((al < bl ? al : bl))
    mask=$(((0xFFFFFFFF << (32 - l)) & 0xFFFFFFFF))
    [ $(($(ip4_int "$a") & mask)) = $(($(ip4_int "$b") & mask)) ]
}

host_routes() { # the host's IPv4 routes outside Docker's bridges, one CIDR a line
    command -v ip >/dev/null 2>&1 || return 0
    ip -4 route show 2>/dev/null | awk '$1 ~ /\// && $0 !~ / dev (docker|br-|veth)/ { print $1 }'
}

docker_subnets() { # NAME|SUBNETS|kodus.cell label, a network a line
    local ids
    ids=$("$DOCKER" network ls -q 2>/dev/null) || return 0
    [ -n "$ids" ] || return 0
    # shellcheck disable=SC2086 # one id a word
    "$DOCKER" network inspect --format '{{.Name}}|{{range .IPAM.Config}}{{.Subnet}} {{end}}|{{index .Labels "kodus.cell"}}' $ids 2>/dev/null || true
}

check_subnets() {
    local line name nets label net r
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        name=${line%%|*} label=${line##*|} nets=${line#*|} nets=${nets%|*}
        # The cell's own: its enforcers network and its claims' networks.
        [ "$name" != "$ENFORCERS_NAME" ] || continue
        case "$label" in '' | '<no value>') ;; *) continue ;; esac
        for net in $nets; do
            cidr_overlap "$net" "$CLAIM_POOL" &&
                miss "Docker network $name ($net) overlaps $CLAIM_POOL, where the cell takes its claims' networks. FIX: recreate $name on another subnet (the cell's pool is not a setting)"
            cidr_overlap "$net" "$ENFORCERS_SUBNET" &&
                miss "Docker network $name ($net) overlaps the enforcers network $ENFORCERS_SUBNET. FIX: --enforcers-subnet <a free /29>"
        done
    done < <(docker_subnets)
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        cidr_overlap "$r" "$CLAIM_POOL" &&
            miss "route $r overlaps $CLAIM_POOL, where the cell takes its claims' networks: claims could not reach that network, or it them. FIX: move that network off $CLAIM_POOL (the cell's pool is not a setting)"
        cidr_overlap "$r" "$ENFORCERS_SUBNET" &&
            miss "route $r overlaps the enforcers network $ENFORCERS_SUBNET. FIX: --enforcers-subnet <a free /29>"
    done < <(host_routes)
    return 0
}

run_checks() { # run_checks [skip-runsc]
    MISSING=() WARNINGS=() OKS=()
    KERNEL_VERSION=0
    if check_common_linux; then
        ver_ge "$KERNEL_VERSION" 4.14.77 || miss "kernel $KERNEL_VERSION is older than gVisor's minimum, 4.14.77"
        ver_ge "$KERNEL_VERSION" 5.10 || warn "kernel $KERNEL_VERSION: 5.10 or later recommended"
        check_tools curl openssl tar bzip2 sha512sum
        check_trust_roots
        check_docker && [ "${1:-}" != skip-runsc ] && check_runsc
        check_cgroup_v2 optional
        check_disk_gvisor
        check_memory
        check_ports
        check_subnets
        check_hub
    fi
}

report() { # report LABEL: prints the result; true when nothing is missing
    local m
    printf 'cell host check, profile %s:\n' "$1"
    for m in ${OKS[@]+"${OKS[@]}"}; do printf '  ok       %s\n' "$m"; done
    for m in ${WARNINGS[@]+"${WARNINGS[@]}"}; do printf '  warning  %s\n' "$m"; done
    for m in ${MISSING[@]+"${MISSING[@]}"}; do printf '  missing  %s\n' "$m"; done
    if [ "${#MISSING[@]}" -gt 0 ]; then
        printf '%s%d requirement(s) missing: the cell does not start on this host.%s\n' "$RT_RED" "${#MISSING[@]}" "$RT_NC"
        return 1
    fi
    printf '%sAll requirements of %s met.%s\n' "$RT_GREEN" "$1" "$RT_NC"
}

# --- what install put here -----------------------------------------------------
# $ETC/installed: a line for each thing install added to this host that was
# not there before (runsc; image REF), so that uninstall removes exactly that.
manifest_add() {
    mkdir -p "$ETC"
    grep -Fx -- "$1" "$ETC/installed" >/dev/null 2>&1 || printf '%s\n' "$1" >>"$ETC/installed"
}
manifest_has() { grep -Fx -- "$1" "$ETC/installed" >/dev/null 2>&1; }
manifest_images() { sed -n 's/^image //p' "$ETC/installed" 2>/dev/null || true; }

# --- gVisor -----------------------------------------------------------------
gvisor_release() { rt_rows "$RT_GVISOR" | awk -F '\t' 'NR == 1 { print $1 }'; }
gvisor_sha() { rt_rows "$RT_GVISOR" | awk -F '\t' -v r="$1" -v a="$2" '$1 == r && $2 == a { print $3; exit }'; }

# Since release 20260721.0 runsc runs its sidecars (gvisor_sentry, the
# kernel, among them) from gvisor-bin/ next to itself, and no sandbox starts
# without them (gvisor.dev/docs/user_guide/install, "Install latest release").
# runsc install would fetch a missing gvisor-bin/ itself, outside this pin, and
# fails offline; it finds nothing missing because install_gvisor unpacks it.
SIDECARS="$LOCAL_BIN/gvisor-bin"

install_gvisor() {
    local arch rel sha tmp published have mine=1
    # A runsc registered before the cell's first install is the host's own:
    # uninstall --remove-runsc leaves it, even when it is replaced here.
    if runsc_registered && ! manifest_has runsc; then mine=0; fi
    if runsc_registered && [ "$REINSTALL_RUNSC" = 0 ]; then
        have=$(runsc --version 2>/dev/null | head -n1 || true)
        case "$have" in
            *"$(gvisor_release)"*)
                if [ -x "$SIDECARS/gvisor_sentry" ]; then
                    rt_info "runsc already registered ($have)."
                    return 0
                fi
                rt_warn "runsc already registered ($have), but $SIDECARS/ is missing (no sandbox starts without gvisor_sentry); reinstalling gVisor $(gvisor_release)"
                ;;
            *)
                rt_warn "runsc already registered (${have:-unknown version}), not the pinned $(gvisor_release); kept (--reinstall-runsc replaces it)"
                return 0
                ;;
        esac
    fi
    arch=$(uname -m)
    rel=$(gvisor_release)
    sha=$(gvisor_sha "$rel" "$arch")
    [ -n "$sha" ] || rt_die "runtime/gvisor.tsv pins no gVisor $rel for $arch"
    tmp=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp'" RETURN
    if [ -n "$GVISOR_ARCHIVE" ]; then
        cp "$GVISOR_ARCHIVE" "$tmp/gvisor.tar.bz2"
    else
        rt_info "Downloading gVisor $rel ($arch)..."
        curl -fsSL --retry 3 -o "$tmp/gvisor.tar.bz2" "$GVISOR_BASE/$rel/$arch/gvisor.tar.bz2"
        published=$(curl -fsSL --retry 3 "$GVISOR_BASE/$rel/$arch/gvisor.tar.bz2.sha512" | awk '{ print $1 }')
        [ "$published" = "$sha" ] || rt_die "gVisor $rel $arch: the published SHA-512 differs from the one pinned in runtime/gvisor.tsv"
    fi
    printf '%s  %s\n' "$sha" "$tmp/gvisor.tar.bz2" | sha512sum -c --quiet - ||
        rt_die "gVisor $rel $arch: the archive does not match the SHA-512 pinned in runtime/gvisor.tsv"
    mkdir -p "$tmp/x" "$LOCAL_BIN"
    tar -xjf "$tmp/gvisor.tar.bz2" -C "$tmp/x" --no-same-owner runsc containerd-shim-runsc-v1 gvisor-bin ||
        rt_die "gVisor $rel $arch: the archive lacks runsc, containerd-shim-runsc-v1 or gvisor-bin/"
    [ -x "$tmp/x/gvisor-bin/gvisor_sentry" ] || rt_die "gVisor $rel $arch: the archive has no gvisor-bin/gvisor_sentry"
    # The whole directory is swapped, so no sidecar of another release stays
    # next to this runsc. Readable and executable by all: the sentry may
    # re-exec itself as an unprivileged user.
    rm -rf "$SIDECARS.new"
    cp -R "$tmp/x/gvisor-bin" "$SIDECARS.new"
    chmod 0755 "$SIDECARS.new" && find "$SIDECARS.new" -type f -exec chmod 0755 {} +
    rm -rf "$SIDECARS" && mv "$SIDECARS.new" "$SIDECARS"
    install -m 0755 "$tmp/x/runsc" "$LOCAL_BIN/runsc"
    install -m 0755 "$tmp/x/containerd-shim-runsc-v1" "$LOCAL_BIN/containerd-shim-runsc-v1"
    rt_ok "gVisor $rel installed in /usr/local/bin: runsc, containerd-shim-runsc-v1, gvisor-bin/ (SHA-512 verified)."
    # Adds "runsc" to /etc/docker/daemon.json's runtimes, then Docker reloads
    # its runtimes on SIGHUP without restarting containers. --oci-seccomp: runsc
    # otherwise ignores the containers' seccomp profile, and a sandbox command
    # could unshare a user namespace; the cell refuses a runsc without it.
    run "$LOCAL_BIN/runsc" install --runtime runsc -- --oci-seccomp
    run "$SYSTEMCTL" reload docker
    [ "$DRY_RUN" = 1 ] || docker_has_runsc_within "$RUNSC_WAIT_S" || rt_die "Docker did not list the runsc runtime $RUNSC_WAIT_S s after its reload"
    [ "$mine" = 0 ] || manifest_add runsc
}

# docker_has_runsc_within SECONDS: whether Docker lists the runsc runtime within SECONDS. `systemctl reload docker`
# returns once dockerd got its SIGHUP, before it has read daemon.json again, so a check right after it can still
# see the old runtimes (seen on agent37: 2 of 4 base builds failed preflight on it).
docker_has_runsc_within() {
    local i runtimes
    for ((i = 0; i <= $1; i++)); do
        # shellcheck disable=SC2016 # a Go template, not a shell expansion
        runtimes=$("$DOCKER" info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' 2>/dev/null || true)
        grep -qw runsc <<<"$runtimes" && return 0
        [ "$i" -lt "$1" ] && sleep 1
    done
    return 1
}

# --- images and binaries ------------------------------------------------------
# cell_ref COMPONENT [optional]: like rt_image, but an unpublished pin that
# this Docker already holds (built locally under the pinned name) is accepted.
cell_ref() {
    local var ref
    var=$(rt_override_var "$1")
    if [ -z "${!var:-}" ]; then
        ref=$(rt_lock_field "$RELEASE" "$1" 3)
        if [ "$(rt_lock_field "$RELEASE" "$1" 4)" != published ] && [ -n "$ref" ] && [ "$ref" != - ] &&
            "$DOCKER" image inspect "$ref" >/dev/null 2>&1; then
            printf '%s\n' "$ref"
            return 0
        fi
    fi
    rt_image "$RELEASE" "$1" "${2:-}"
}

ensure_image() { # ensure_image REF: present locally, pulled when not (and recorded)
    "$DOCKER" image inspect "$1" >/dev/null 2>&1 && return 0
    run "$DOCKER" pull -q "$1" >/dev/null
    manifest_add "image $1"
}

# pinned REF: REF as the cell takes it. The cell refuses an image named by a
# tag (a tag can be moved under it): a digest stays as it is, a tag becomes
# the id of the image this Docker holds under it now (sha256:<64 hex>). Under
# --dry-run nothing was built or pulled, so a tag stays.
pinned() {
    local id
    if [[ $1 =~ @sha256:[0-9a-f]{64}$ || $1 =~ ^sha256:[0-9a-f]{64}$ ]]; then
        printf '%s\n' "$1"
    elif id=$("$DOCKER" image inspect --format '{{.Id}}' "$1" 2>/dev/null) &&
        { [[ $id =~ ^[0-9a-f]{64}$ ]] && id="sha256:$id"; [[ $id =~ ^sha256:[0-9a-f]{64}$ ]]; }; then
        # A tag that moves later (a rebuilt :local) leaves this id untagged, and
        # an image prune would delete what a rollback to this release needs:
        # keep a tag of its own on it.
        if [ "$DRY_RUN" = 0 ] && "$DOCKER" tag "$id" "kodus-cell-pinned:${id:7:12}" >/dev/null 2>&1; then
            manifest_add "image kodus-cell-pinned:${id:7:12}"
        fi
        printf '%s\n' "$id"
    elif [ "$DRY_RUN" = 1 ]; then
        printf '%s\n' "$1"
    else
        rt_die "image $1 is not in this host's Docker, and the cell takes an image only by digest or id"
    fi
}

release_id() { # a short, stable id of what is installed
    local ref=$1 id
    case "$ref" in
        bin:*) id=$(sha256sum "${ref#bin:}/cell" | cut -c1-12) ;;
        *@sha256:*) id=${ref##*@sha256:}; id=${id:0:12} ;;
        *) id=$("$DOCKER" image inspect --format '{{.Id}}' "$ref" 2>/dev/null || echo "sha256:unknown000000"); id=${id#sha256:}; id=${id:0:12} ;;
    esac
    printf '%s' "$id"
}

install_binaries() { # install_binaries SOURCE -> sets REL_DIR (real path)
    local src=$1 id dest b cid
    id=$(release_id "$src")
    REL_DIR="$OPT_R/releases/${RELEASE:-local}-$id"
    dest="$PREFIX$REL_DIR/bin"
    mkdir -p "$dest"
    case "$src" in
        bin:*) cp "${src#bin:}"/* "$dest/" ;;
        *)
            ensure_image "$src"
            if [ "$DRY_RUN" = 1 ]; then
                printf '[dry-run] docker create %s; docker cp <id>:/usr/local/bin/. %s/\n' "$src" "$dest"
            else
                cid=$("$DOCKER" create "$src")
                "$DOCKER" cp "$cid:/usr/local/bin/." "$dest/"
                "$DOCKER" rm "$cid" >/dev/null
            fi
            ;;
    esac
    if [ "$DRY_RUN" = 0 ] || [ "${src#bin:}" != "$src" ]; then
        for b in cell egress injector observer reaper; do
            [ -x "$dest/$b" ] || rt_die "the cell release has no executable $b (looked in $dest)"
        done
        chmod 0755 "$dest"/*
    fi
    printf '%s\n' "$src" >"$PREFIX$REL_DIR/source"
}

# activate_release: the last step before the restart, once everything the
# release needs is staged: current -> REL_DIR, previous -> what current was,
# and REL_DIR's config and units in place.
activate_release() {
    local cur
    cur=$(readlink "$OPT/current" 2>/dev/null || true)
    if [ -n "$cur" ] && [ "$cur" != "$REL_DIR" ]; then
        ln -sfn "$cur" "$OPT/previous"
    fi
    ln -sfn "$REL_DIR" "$OPT/current"
    apply_release_config "$PREFIX$REL_DIR"
}

build_observer_image() { # the observer image: cmd/observer at /observer, nothing else
    OBSERVER_IMAGE="kodus-cell-observer:${REL_DIR##*-}"
    local ctx
    ctx=$(mktemp -d)
    if [ -x "$PREFIX$REL_DIR/bin/observer" ]; then cp "$PREFIX$REL_DIR/bin/observer" "$ctx/observer"; fi
    printf 'FROM scratch\nCOPY observer /observer\n' >"$ctx/Dockerfile"
    run "$DOCKER" build -q -t "$OBSERVER_IMAGE" "$ctx" >/dev/null
    manifest_add "image $OBSERVER_IMAGE"
    rm -rf "$ctx"
    OBSERVER_IMAGE=$(pinned "$OBSERVER_IMAGE")
}

# --- PKI on the cell host ---------------------------------------------------
pki_key() { openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl pkcs8 -topk8 -nocrypt -out "$1"; }
pki_ca() { # pki_ca KEY CERT CN DAYS
    pki_key "$1"
    openssl req -x509 -new -key "$1" -sha256 -days "$4" -subj "/O=kodus-runtime/CN=$3" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" -out "$2" 2>/dev/null
}
pki_leaf() { # pki_leaf KEY CERT SUBJECT EKU SAN
    pki_key "$1"
    openssl req -new -key "$1" -subj "$3" -out "$2.csr"
    {
        echo "basicConstraints=critical,CA:FALSE"
        echo "keyUsage=critical,digitalSignature"
        echo "extendedKeyUsage=$4"
        [ -n "$5" ] && echo "subjectAltName=$5"
    } >"$2.ext"
    openssl x509 -req -in "$2.csr" -CA "$ETC/local-ca.pem" -CAkey "$ETC/local-ca.key" -CAcreateserial \
        -sha256 -days 397 -extfile "$2.ext" -out "$2" 2>/dev/null
    rm -f "$2.csr" "$2.ext" "$ETC/local-ca.srl"
}

# Three roots, each for one thing (kodus-ai docs/runtime/self-hosted.md):
# the hub's CA pins the hub and signs this cell's certificate (identity/,
# written by `cell register`); a CA of this host's own (local-ca) signs the
# egress, injector and observer certificates and never a cell identity; the
# injector's CA signs only the leaves machines see for a secret's host. The
# agent verifies the hub with the hub CA only (tls.ca) and its enforcers'
# control ports with local-ca only (tls.localCa), and refuses to start when
# any two of them share a key.
write_local_pki() { # write_local_pki [rotate]
    umask 077
    mkdir -p "$ETC/egress" "$ETC/injector" "$ETC/observer-server"
    [ -s "$ETC/local-ca.pem" ] || pki_ca "$ETC/local-ca.key" "$ETC/local-ca.pem" "Kody Runtime cell-local CA" 3650
    if [ "${1:-}" = rotate ] || [ ! -s "$ETC/egress/cert.pem" ]; then
        pki_leaf "$ETC/egress/key.pem" "$ETC/egress/cert.pem" "/O=kodus-runtime/OU=kodus-egress/CN=kodus-egress" serverAuth "DNS:kodus-egress,IP:127.0.0.1"
        pki_leaf "$ETC/injector/key.pem" "$ETC/injector/cert.pem" "/O=kodus-runtime/OU=kodus-injector/CN=kodus-injector" serverAuth "DNS:kodus-injector,IP:127.0.0.1"
        pki_leaf "$ETC/observer-server/key.pem" "$ETC/observer-server/cert.pem" "/O=kodus-runtime/OU=kodus-observer/CN=kodus-observer" serverAuth "DNS:kodus-observer"
        pki_leaf "$ETC/observer-client-key.pem" "$ETC/observer-client-cert.pem" "/O=kodus-runtime/OU=cell/CN=$CELL_ID" clientAuth ""
    fi
    # The ed25519 key the agent signs every egress policy with; the enforcers hold its public half.
    if [ ! -s "$ETC/policy.key.pem" ]; then
        openssl genpkey -algorithm ed25519 -out "$ETC/policy.key.pem"
        openssl pkey -in "$ETC/policy.key.pem" -pubout -out "$ETC/policy.pub.pem"
    fi
    # The injector's own CA for the leaves it shows claims (never the hub's).
    [ -s "$ETC/injector/cell-ca.pem" ] || pki_ca "$ETC/injector/cell-ca.key.pem" "$ETC/injector/cell-ca.pem" "Kody Runtime injector CA" 1825
    cp "$ETC/policy.pub.pem" "$ETC/egress/agent.pub.pem"
    cp "$ETC/policy.pub.pem" "$ETC/injector/agent.pub.pem"
    # The enforcers accept the agent's client certificate: the hub's issuer.
    cp "$ETC/identity/issuer.pem" "$ETC/egress/ca.pem"
    cp "$ETC/identity/issuer.pem" "$ETC/injector/ca.pem"
    cp "$ETC/local-ca.pem" "$ETC/observer-server/ca.pem"
    # The single pool of earlier releases: the agent refuses it now.
    rm -f "$ETC/trust.pem"
    if [ -n "$BUNDLE" ] && [ -n "$OPENBAO_ADDR" ]; then
        cp "$BUNDLE/openbao-ca.pem" "$ETC/injector/openbao-ca.pem"
    fi
    # No OpenBao identity on the host: the injector reads a claim's secrets
    # with the token the hub mints for that claim (kodus-ai
    # apps/runtime-cell/cmd/injector/secrets.go). The shared AppRole an
    # earlier install copied here read every organization's secrets.
    rm -f "$ETC/injector/openbao-injector-role-id" "$ETC/injector/openbao-injector-secret-id"
    find "$ETC" -type f -name '*.key*' -exec chmod 600 {} +
    find "$ETC/injector" -type f -name 'openbao-*' -exec chmod 600 {} +
}

cell_id_of() { openssl x509 -in "$1" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= *//p'; }

# --- configuration ----------------------------------------------------------
host_docker() { # the docker the units run, by absolute path
    local p
    p=$(command -v "$DOCKER" || echo /usr/bin/docker)
    case "$p" in /*) printf '%s' "$p" ;; *) printf /usr/bin/docker ;; esac
}

# render_unit SRC DEST: a unit as this host runs it. Its placeholders (each
# unit's header lists its own; substituted in comments too): @DOCKER@ the
# host's docker; @WORKDIR@ --workdir; @MEMORY_MAX@, @CPU_QUOTA@, @TASKS_MAX@
# the limits of kodus-cell.slice. A unit that names /var/lib/kodus-cell
# itself (before @WORKDIR@) gets --workdir there too. A placeholder left over
# (one this script does not know) is refused rather than installed.
render_unit() {
    local left
    sed -e "s|@DOCKER@|$(host_docker)|g" -e "s|@WORKDIR@|$WORKDIR_R|g" \
        -e "s|@MEMORY_MAX@|${SLICE_MEMORY_MAX_MB}M|g" -e "s|@CPU_QUOTA@|${SLICE_CPU_QUOTA}%|g" -e "s|@TASKS_MAX@|$SLICE_TASKS_MAX|g" \
        -e "s|$DEFAULT_WORKDIR/|$WORKDIR_R/|g" "$1" >"$2"
    left=$(grep -o '@[A-Z][A-Z_]*@' "$2" | sort -u | tr '\n' ' ' || true)
    if [ -n "$left" ]; then
        rm -f "$2"
        rt_die "$(basename "$1") has placeholders this cell-host.sh does not fill: ${left% } (use the cell-host.sh of the same kodus-installer release as the units)"
    fi
}

# stage_config: the release's config and units, written into its own
# directory only (REL_DIR: cell.yaml, cell.env, cell-reaper.env, systemd/).
# Nothing the running cell reads changes until apply_release_config: each
# release keeps the settings and units it ran with, for a rollback too.
stage_config() {
    local injector_args='' sandbox_args='' browser_args='' st="$PREFIX$REL_DIR"
    umask 077
    mkdir -p "$st/systemd"
    cat >"$st/cell.yaml" <<EOF
# Written by kodus-installer scripts/runtime/cell-host.sh. Paths only, no secret.
hubUrl: $HUB_URL
driver: docker-gvisor
regions: [self-hosted]
workDir: $WORKDIR_R/work
stateDir: $WORKDIR_R/state
gitApi: ${GIT_API:-https://api.github.com}
metricsAddr: 127.0.0.1:$METRICS_PORT
autoRenew: true
tls:
  ca: $ETC_R/identity/ca.pem
  localCa: $ETC_R/local-ca.pem
  cert: $ETC_R/identity/cert.pem
  key: $ETC_R/identity/key.pem
  issuer: $ETC_R/identity/issuer.pem
observer:
  mode: http
  ca: $ETC_R/local-ca.pem
  cert: $ETC_R/observer-client-cert.pem
  key: $ETC_R/observer-client-key.pem
EOF
    if [ -n "$OPENBAO_ADDR" ]; then
        injector_args="-openbao-addr $OPENBAO_ADDR -openbao-ca /etc/kodus/injector/openbao-ca.pem"
    fi
    if [ -z "$SANDBOX_IMAGE" ] && [ -n "$SANDBOX_MEMORY_MB$SANDBOX_CPUS" ]; then
        rt_warn "--sandbox-memory-mb/--sandbox-cpus are kept but not used: this release has no sandbox image"
    fi
    if [ -n "$SANDBOX_IMAGE" ]; then
        sandbox_args="-gvisor-sandbox-image $SANDBOX_IMAGE -sandbox-pool $SANDBOX_POOL"
        [ -n "$SANDBOX_MEMORY_MB" ] && sandbox_args="$sandbox_args -sandbox-memory-mb $SANDBOX_MEMORY_MB"
        [ -n "$SANDBOX_CPUS" ] && sandbox_args="$sandbox_args -sandbox-cpus $SANDBOX_CPUS"
    fi
    [ -n "$BROWSER_IMAGE" ] && browser_args="-gvisor-browser-image $BROWSER_IMAGE"
    cat >"$st/cell.env" <<EOF
# Written by kodus-installer scripts/runtime/cell-host.sh; read by the kodus-cell units.
CELL_ID=$CELL_ID
KODUS_CELL_RELEASE=$RELEASE
KODUS_CELL_WORKDIR=$WORKDIR_R
KODUS_CELL_EXTRA_ARGS="$EXTRA_CELL_ARGS"
KODUS_CELL_MEMORY_RESERVE_MB=$MEMORY_RESERVE_MB
KODUS_CELL_MEMORY_ALLOCATABLE_MB=$MEMORY_ALLOCATABLE_MB
KODUS_CELL_SLICE_MEMORY_MAX_MB=$SLICE_MEMORY_MAX_MB
KODUS_CELL_SLICE_CPU_QUOTA=$SLICE_CPU_QUOTA
KODUS_CELL_SLICE_TASKS_MAX=$SLICE_TASKS_MAX
KODUS_CELL_METRICS_PORT=$METRICS_PORT
KODUS_CELL_EGRESS_ALLOW=$EGRESS_ALLOW
KODUS_CELL_SANDBOX_POOL=$SANDBOX_POOL
KODUS_CELL_SANDBOX_MEMORY_MB=$SANDBOX_MEMORY_MB
KODUS_CELL_SANDBOX_CPUS=$SANDBOX_CPUS
HOLDER_IMAGE=$HOLDER_IMAGE
UPSTREAM_DNS=$UPSTREAM_DNS
MIRROR_CACHE_GB=20
ENFORCERS_SUBNET=$ENFORCERS_SUBNET
EGRESS_ENFORCER_IP=$EGRESS_ENFORCER_IP
INJECTOR_ENFORCER_IP=$INJECTOR_ENFORCER_IP
EGRESS_ARGS=
INJECTOR_DOCKER_ARGS=
INJECTOR_ARGS="$injector_args"
CELL_ARGS="$([ "$DEV_CELL" = 1 ] && printf -- "-dev ")-isolation-backend gvisor -egress-control egress=https://127.0.0.1:9443,resolver=https://127.0.0.1:9443,injector=https://127.0.0.1:9445 -policy-key $ETC_R/policy.key.pem -egress-allow $EGRESS_ALLOW -cell-ca-cert $ETC_R/injector/cell-ca.pem -gvisor-egress-container $EGRESS_NAME -gvisor-holder-image $HOLDER_IMAGE -gvisor-builder-image $BUILDER_IMAGE $([ "$BUILDER_TRUST" = 1 ] && printf -- "-gvisor-builder-trust ")-gvisor-helper-image $HELPER_IMAGE -gvisor-registry-image $REGISTRY_IMAGE -gvisor-observer-image $OBSERVER_IMAGE -gvisor-observer-tls-dir $ETC_R/observer-server -observer-server-name kodus-observer -gvisor-mirror-goproxy http://mirror.cell.internal:8080/go,off -gvisor-mirror-registry mirror.cell.internal:8080 -gvisor-mirror-artifacts http://mirror.cell.internal:8080/artifacts/ -memory-reserve-mb $MEMORY_RESERVE_MB${MEMORY_ALLOCATABLE_MB:+ -memory-allocatable-mb $MEMORY_ALLOCATABLE_MB} $sandbox_args $browser_args${EXTRA_CELL_ARGS:+ $EXTRA_CELL_ARGS}"
EOF
    cat >"$st/cell-reaper.env" <<EOF
# Written by kodus-installer scripts/runtime/cell-host.sh; read by kodus-cell-reaper.service.
CELL_ID=$CELL_ID
WORKDIR=$WORKDIR_R/work
EGRESS=$EGRESS_NAME
EOF
    chmod 600 "$st/cell.env" "$st/cell-reaper.env"
    local u
    for u in $UNIT_NAMES; do
        [ -f "$RT_DATA/cell/systemd/$u" ] || continue
        render_unit "$RT_DATA/cell/systemd/$u" "$st/systemd/$u"
        chmod 644 "$st/systemd/$u"
    done
}

# apply_release_config DIR: what DIR (a release directory, under PREFIX)
# staged becomes what the units read. A release from before a file was kept
# leaves the current one (and says so for the units: the egress and the
# injector take flags an older release does not know).
apply_release_config() {
    local d=$1 u
    umask 077
    # Recorded so that uninstall --purge removes the directory itself only
    # when the cell made it: a --workdir can name a directory with other data.
    if [ ! -e "$WORKDIR" ] && [ ! -L "$WORKDIR" ]; then
        mkdir -p "$WORKDIR"
        manifest_add "workdir $WORKDIR_R"
    fi
    mkdir -p "$ETC" "$UNITS" "$WORKDIR/work" "$WORKDIR/state" "$WORKDIR/mirror-cache"
    chmod 700 "$WORKDIR/mirror-cache"
    [ ! -s "$d/cell.yaml" ] || cp "$d/cell.yaml" "$ETC/cell.yaml"
    [ ! -s "$d/cell.env" ] || cp "$d/cell.env" "$ETC/cell.env"
    [ ! -s "$d/cell-reaper.env" ] || cp "$d/cell-reaper.env" "$REAPER_ENV"
    if [ -d "$d/systemd" ]; then
        for u in $UNIT_NAMES; do
            if [ -s "$d/systemd/$u" ]; then
                cp "$d/systemd/$u" "$UNITS/$u"
                chmod 644 "$UNITS/$u"
            else
                rm -f "${UNITS:?}/${u:?}"
            fi
        done
    else
        rt_warn "${d#"$PREFIX"} kept no units: the current ones stay, and they pass flags (-injector-addr, -trusted-proxies, -cell-ca-cert) a release before them does not know."
    fi
}

# --- enrollment -------------------------------------------------------------
register_cell() {
    if [ -s "$ETC/identity/cert.pem" ]; then
        CELL_ID=$(cell_id_of "$ETC/identity/cert.pem")
        rt_info "Already registered as $CELL_ID (uninstall --purge to register again)."
        return 0
    fi
    local token=${KODUS_CELL_REGISTRATION_TOKEN:-}
    [ -z "$token" ] && [ -n "$TOKEN_FILE" ] && token=$(head -n1 "$TOKEN_FILE")
    if [ "$DRY_RUN" = 1 ]; then
        printf '[dry-run] KODUS_CELL_REGISTRATION_TOKEN=<token> %s/current/bin/cell register -hub %s -ca %s -out %s/identity\n' \
            "$OPT_R" "$(hub_https)" "$ETC_R/hub-ca.pem" "$ETC_R"
        # What register writes, so the rest of the dry run has its inputs: a
        # throwaway identity from a throwaway CA, never sent anywhere.
        umask 077
        mkdir -p "$ETC/identity"
        pki_ca "$ETC/identity/.dry-ca.key" "$ETC/identity/issuer.pem" "dry-run hub CA" 1
        cp "$ETC/hub-ca.pem" "$ETC/identity/ca.pem"
        CELL_ID="cell-dry-run"
        return 0
    fi
    case "$token" in
        kcr_*) ;;
        *) rt_die "a registration token is required (--token-file, or KODUS_CELL_REGISTRATION_TOKEN): scripts/runtime/cell-token.sh on the control plane makes one" ;;
    esac
    umask 077
    mkdir -p "$ETC/identity"
    # The token goes in the environment, never on the command line. No
    # -topology: the cell registers with the token's (made in Settings → Cells).
    KODUS_CELL_REGISTRATION_TOKEN=$token "$PREFIX$REL_DIR/bin/cell" register -hub "$(hub_https)" -ca "$ETC/hub-ca.pem" \
        -out "$ETC/identity"
    CELL_ID=$(cell_id_of "$ETC/identity/cert.pem")
    [ -n "$CELL_ID" ] || rt_die "cell register wrote no certificate"
}

# --- drain --------------------------------------------------------------------
# The agent has no drain mode: on SIGTERM it releases its claims, and the Runs
# on them end. So a restart waits until its /metrics counts no claim
# acquiring, ready or held (cell_claims{state}); new claims can still arrive
# meanwhile, and the wait starts over on them. A poll /metrics does not answer
# counts as unknown, never as zero. Right before the restart, the count is
# read once more (drain_recheck). Neither the agent nor the hub has an
# admission pause (the agent handles SIGTERM and SIGINT only), so a claim the
# hub grants between that last read and the restart still ends with it: a
# window of the time systemctl takes to stop the agent.
live_claims() { # the claims live now; fails when /metrics does not answer
    local port
    port=$(rt_env_get "$ETC/cell.env" KODUS_CELL_METRICS_PORT)
    curl -fsS --max-time 5 "http://127.0.0.1:${port:-$DEFAULT_METRICS_PORT}/metrics" 2>/dev/null |
        awk '/^cell_claims[{]/ && /state="(acquiring|ready|held)"/ { n += $NF } END { printf "%d", n }'
}

DRAIN_POLL_S=$(rt_hook KODUS_CELL_TEST_DRAIN_POLL_S 15)
DRAINED=0
drain_claims() {
    local n deadline
    case "$DRAIN_TIMEOUT_MIN" in '' | *[!0-9]*) rt_die "--drain-timeout $DRAIN_TIMEOUT_MIN: whole minutes" ;; esac
    if [ "$DRY_RUN" = 1 ]; then
        printf '[dry-run] wait up to %s min for the claims live on this cell to end\n' "$DRAIN_TIMEOUT_MIN"
        return 0
    fi
    if ! n=$(live_claims); then
        rt_warn "the agent's /metrics does not answer (is the cell running?): restarting without counting its claims"
        DRAINED=0
        return 0
    fi
    if [ "$FORCE" = 1 ]; then
        [ "$n" = 0 ] || rt_warn "$n claim(s) live on this cell: restarting anyway (--force); their Runs end"
        DRAINED=0
        return 0
    fi
    deadline=$(($(date +%s) + DRAIN_TIMEOUT_MIN * 60))
    while [ "$n" != 0 ]; do
        [ "$(date +%s)" -lt "$deadline" ] ||
            rt_die "$n claim(s) still live on this cell after ${DRAIN_TIMEOUT_MIN} min: nothing was restarted. Wait for them (cell-host.sh status), or --force to end their Runs now"
        rt_info "$n claim(s) live on this cell; waiting for them to end (up to ${DRAIN_TIMEOUT_MIN} min; --force restarts now)..."
        sleep "$DRAIN_POLL_S"
        n=$(live_claims) || n=unknown
    done
    rt_info "No claim live on this cell."
    DRAINED=1
}

# drain_recheck: right before the restart, after drain_claims counted zero: a
# claim that arrived since is waited for again (or refused at the timeout).
drain_recheck() {
    [ "$DRAINED" = 1 ] || return 0
    local n
    n=$(live_claims) || n=unknown
    [ "$n" = 0 ] || drain_claims
}

start_units() {
    run "$SYSTEMCTL" daemon-reload
    run "$SYSTEMCTL" enable kodus-cell.target kodus-cell-injector.service kodus-cell-egress.service kodus-cell.service kodus-cell-reaper.timer
    run "$SYSTEMCTL" restart kodus-cell.target
    run "$SYSTEMCTL" start kodus-cell-reaper.timer
}

# --- fleet hosts --------------------------------------------------------------
# install_fleet_units: the first-boot enrollment unit, the drop-ins that make
# the cell's units wait for it, and the copy of this script the unit runs
# (fleet-wait, fleet-finish) and an operator runs for `seal`.
install_fleet_units() {
    local u d
    mkdir -p "$UNITS" "$HOST_DIR"
    sed "s|@BOOTSTRAP@|$FLEET_BOOTSTRAP|g" "$RT_DATA/cell/systemd/$FLEET_ENROLL_UNIT" >"$UNITS/$FLEET_ENROLL_UNIT"
    chmod 644 "$UNITS/$FLEET_ENROLL_UNIT"
    # The seal the cell starts on cell.seal (never enabled): the cell finds it to know it is a fleet host.
    cp "$RT_DATA/cell/systemd/$FLEET_SEAL_UNIT" "$UNITS/$FLEET_SEAL_UNIT"
    chmod 644 "$UNITS/$FLEET_SEAL_UNIT"
    for u in $FLEET_DROPIN_UNITS; do
        d="$UNITS/$u.d"
        mkdir -p "$d"
        cp "$RT_DATA/cell/systemd/fleet-enroll.conf" "$d/$FLEET_DROPIN"
        chmod 644 "$d/$FLEET_DROPIN"
    done
    # The scripts keep the installer's layout (lib.sh sources
    # scripts/license-lib.sh from two levels up); cell-host.sh at the top is
    # the path the units and the operator run.
    mkdir -p "$HOST_DIR/scripts/runtime"
    for u in runtime/cell-host.sh runtime/lib.sh license-lib.sh; do
        [ "$RT_ROOT/scripts/$u" -ef "$HOST_DIR/scripts/$u" ] || cp "$RT_ROOT/scripts/$u" "$HOST_DIR/scripts/$u"
        chmod 755 "$HOST_DIR/scripts/$u"
    done
    rm -f "$HOST_DIR/lib.sh"
    if ! [ "$RT_SCRIPTS_DIR/cell-host.sh" -ef "$HOST_DIR/cell-host.sh" ]; then
        printf '#!/usr/bin/env bash\nexec bash "$(dirname "$0")/scripts/runtime/cell-host.sh" "$@"\n' >"$HOST_DIR/cell-host.sh"
        chmod 755 "$HOST_DIR/cell-host.sh"
    fi
}

# fleet_enable_units: enabled for the next boot, none started: the host enrolls
# first (the reaper is enabled when it has).
fleet_enable_units() {
    run "$SYSTEMCTL" daemon-reload
    run "$SYSTEMCTL" enable "$FLEET_ENROLL_UNIT" kodus-cell.target kodus-cell-injector.service kodus-cell-egress.service kodus-cell.service
}

# fleet_json_string FILE KEY: a plain string value of the bootstrap file (the
# hub URL has no escapes; the CA, which has, is never read here).
fleet_json_string() {
    tr -d '\n' <"$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p"
}

# fleet_wss URL: the cell's hub address from the bootstrap's (an https base, or wss).
fleet_wss() {
    local hp=${1#*://}
    printf 'wss://%s/cells' "${hp%%/*}"
}

# cmd_fleet_wait: waits, bounded, for the provider's bootstrap file and keeps
# the hub's address (not a secret) for fleet-finish: register deletes the file.
cmd_fleet_wait() {
    [ -n "$FLEET_BOOTSTRAP" ] || rt_die "--fleet-bootstrap FILE is required"
    case "$WAIT_TIMEOUT" in '' | *[!0-9]*) rt_die "--wait-timeout $WAIT_TIMEOUT: a whole number of seconds" ;; esac
    local f="$PREFIX$FLEET_BOOTSTRAP" waited=0 hub=''
    while :; do
        # A file the provider is still writing has no hubUrl yet.
        [ ! -s "$f" ] || hub=$(fleet_json_string "$f" hubUrl)
        [ -z "$hub" ] || break
        [ "$waited" -lt "$WAIT_TIMEOUT" ] || rt_die "no bootstrap file at $FLEET_BOOTSTRAP after ${WAIT_TIMEOUT}s: the host's provider writes it (JSON hubUrl, hubCa, token) before the host is ready"
        sleep "$WAIT_STEP"
        waited=$((waited + 1))
    done
    umask 077
    mkdir -p "$ETC"
    fleet_wss "$hub" >"$ETC/fleet-hub-url"
    rt_info "Bootstrap file found; hub $(cat "$ETC/fleet-hub-url")."
}

# replace_line FILE REGEX LINE: the first line matching REGEX becomes LINE.
replace_line() {
    local tmp
    tmp=$(mktemp "$1.XXXXXX")
    sed "s|$2|$3|" "$1" >"$tmp"
    cat "$tmp" >"$1"
    rm -f "$tmp"
}

# cmd_fleet_finish: after `cell register` wrote the identity, the rest of what
# `install` writes with a registered cell: its id, the hub's address, the
# local PKI (made here, on this host: an image never holds one) and the timers.
cmd_fleet_finish() {
    [ -s "$ETC/identity/cert.pem" ] || rt_die "no identity in $ETC_R/identity: cell register did not run"
    [ -s "$ETC/fleet-hub-url" ] || rt_die "no $ETC_R/fleet-hub-url: fleet-wait did not run"
    [ -s "$ETC/cell.env" ] || rt_die "no cell installed here ($ETC_R/cell.env)"
    umask 077
    CELL_ID=$(cell_id_of "$ETC/identity/cert.pem")
    [ -n "$CELL_ID" ] || rt_die "the identity names no cell"
    replace_line "$ETC/cell.yaml" '^hubUrl: .*' "hubUrl: $(cat "$ETC/fleet-hub-url")"
    replace_line "$ETC/cell.env" '^CELL_ID=.*' "CELL_ID=$CELL_ID"
    replace_line "$REAPER_ENV" '^CELL_ID=.*' "CELL_ID=$CELL_ID"
    # The current release keeps its own copies (activate_release applies them on a rollback).
    local cur
    cur="$PREFIX$(readlink "$OPT/current")"
    cp "$ETC/cell.env" "$cur/cell.env"
    [ ! -f "$cur/cell.yaml" ] || cp "$ETC/cell.yaml" "$cur/cell.yaml"
    [ ! -f "$cur/cell-reaper.env" ] || cp "$REAPER_ENV" "$cur/cell-reaper.env"
    # A provider can restore the image's running Docker (boat brings back the dockerd that ran when the image
    # was saved, before runsc was registered): reload it so it reads daemon.json before the cell starts.
    local runtimes
    # shellcheck disable=SC2016 # a Go template, not a shell expansion
    runtimes=$("$DOCKER" info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' 2>/dev/null || true)
    if ! grep -qw runsc <<<"$runtimes"; then
        "$SYSTEMCTL" reload docker || rt_die "Docker does not have the runsc runtime and did not reload"
        docker_has_runsc_within "$RUNSC_WAIT_S" || rt_die "Docker did not list the runsc runtime $RUNSC_WAIT_S s after its reload"
    fi
    write_local_pki
    rm -f "$ETC/fleet-hub-url"
    # Last: the cell's units assert it (10-fleet-enroll.conf).
    : >"$ETC/fleet-ready"
    run "$SYSTEMCTL" enable kodus-cell-reaper.timer
    run "$SYSTEMCTL" start --no-block kodus-cell-reaper.timer
    rt_ok "Cell $CELL_ID enrolled; its units start next."
}

# cmd_seal: an installed fleet host made safe to snapshot.
cmd_seal() {
    require_root
    [ -s "$UNITS/$FLEET_ENROLL_UNIT" ] || rt_die "this host was not installed with --fleet-bootstrap ($UNITS/$FLEET_ENROLL_UNIT is absent): sealed, it could not enroll again"
    local cell boot rel f
    cell=$(rt_env_get "$ETC/cell.env" CELL_ID)
    boot=$(sed -n 's/^ExecStart=.* register -bootstrap \([^ ]*\) .*/\1/p' "$UNITS/$FLEET_ENROLL_UNIT")
    boot=${boot:-$FLEET_DEFAULT_BOOTSTRAP}
    # The cell stops LAST. The fleet snapshots this host as soon as the hub sees
    # the cell gone (kodus-ai apps/runtime/src/fleet/template/hub-host-sealer.ts),
    # and kodus-cell.service is bound to the egress: stopping any of the cell's
    # units drops the connection. So everything the image must not carry goes
    # while the cell is still connected and idle (the cell takes cell.seal only
    # with no bake or claim running), and the disconnect means "sealed".
    # Nothing restarts the cell or renews its certificate meanwhile.
    run "$SYSTEMCTL" stop kodus-cell-reaper.timer || true
    run "$SYSTEMCTL" disable kodus-cell-reaper.timer || true
    # The workload: the slow part on a large environment (its volumes go too).
    if [ -n "$cell" ] && [ "$DRY_RUN" = 0 ]; then
        "$DOCKER" ps -aq --filter "label=kodus.cell=$cell" | xargs -r "$DOCKER" rm -f -v >/dev/null 2>&1 || true
        "$DOCKER" network ls -q --filter "label=kodus.cell=$cell" | xargs -r "$DOCKER" network rm >/dev/null 2>&1 || true
    fi
    # The identity and everything made on this host with it (write_local_pki):
    # the local CA, the leaves it signed, the policy key, the injector CA. The
    # running cell, egress and injector hold what they need in memory.
    run rm -rf "$ETC/identity" "$ETC/egress" "$ETC/injector" "$ETC/observer-server"
    run rm -f "$ETC"/local-ca.* "$ETC"/observer-client-* "$ETC"/policy.*.pem "$ETC/trust.pem" "$ETC/fleet-hub-url" "$ETC/fleet-ready"
    # The token, if the provider's file is still there, and what the cell wrote in /tmp.
    run rm -f "$PREFIX$boot"
    for f in "$PREFIX"/tmp/kodus-*; do
        [ ! -e "$f" ] || run rm -rf "$f"
    done
    # The settings go back to before the enrollment, so a host made from the
    # image names no cell and no hub until it enrolls.
    if [ "$DRY_RUN" = 0 ]; then
        replace_line "$ETC/cell.yaml" '^hubUrl: .*' "hubUrl: $FLEET_HUB_PLACEHOLDER"
        replace_line "$ETC/cell.env" '^CELL_ID=.*' 'CELL_ID='
        replace_line "$REAPER_ENV" '^CELL_ID=.*' 'CELL_ID='
        for rel in "$OPT"/releases/*/cell.env "$OPT"/releases/*/cell-reaper.env; do
            [ ! -f "$rel" ] || replace_line "$rel" '^CELL_ID=.*' 'CELL_ID='
        done
        for rel in "$OPT"/releases/*/cell.yaml; do
            [ ! -f "$rel" ] || replace_line "$rel" '^hubUrl: .*' "hubUrl: $FLEET_HUB_PLACEHOLDER"
        done
    fi
    run "$SYSTEMCTL" reset-failed "$FLEET_ENROLL_UNIT" || true
    sync
    # Now the cell may go: the hub sees it disconnect and the snapshot can start.
    run "$SYSTEMCTL" stop kodus-cell.target kodus-cell.service kodus-cell-egress.service kodus-cell-injector.service || true
    run "$DOCKER" rm -f "$EGRESS_NAME" "$INJECTOR_NAME" || true
    run "$DOCKER" network rm "$ENFORCERS_NAME" || true
    rt_ok "Host sealed: no identity, token or local key on it. Release ${cell:+of cell $cell }and gVisor kept; it enrolls itself at first boot from $boot. Save it now."
    rt_info "Revoke the cell it was in Kodus if it was enrolled: POST /runtime/cells/${cell:-<id>}/revoke."
}

resolve_images() {
    [ -n "$RELEASE" ] || RELEASE=unreleased
    HOLDER_IMAGE=$(cell_ref holder)
    HELPER_IMAGE=$(cell_ref helper)
    REGISTRY_IMAGE=$(cell_ref registry)
    BUILDER_IMAGE=$(cell_ref builder)
    SANDBOX_IMAGE=$(cell_ref sandbox optional)
    BROWSER_IMAGE=$(cell_ref browser optional)
    if [ -n "$CELL_BIN_DIR" ]; then
        CELL_SOURCE="bin:$(cd "$CELL_BIN_DIR" && pwd)"
    elif [ -n "$CELL_IMAGE_ARG" ]; then
        CELL_SOURCE=$CELL_IMAGE_ARG
    else
        CELL_SOURCE=$(cell_ref cell)
    fi
    [ -n "$SANDBOX_IMAGE" ] || rt_warn "no sandbox image for release $RELEASE: this cell runs no code sandboxes (set KODUS_RUNTIME_SANDBOX_IMAGE)"
    rt_info "Cell release $RELEASE:"
    rt_info "  cell     $CELL_SOURCE"
    rt_info "  builder  $BUILDER_IMAGE"
    rt_info "  holder   $HOLDER_IMAGE"
    rt_info "  sandbox  ${SANDBOX_IMAGE:-none}"
    rt_info "  browser  ${BROWSER_IMAGE:-none}"
    local i
    for i in "$HOLDER_IMAGE" "$HELPER_IMAGE" "$REGISTRY_IMAGE" "$BUILDER_IMAGE" $SANDBOX_IMAGE $BROWSER_IMAGE; do
        ensure_image "$i"
    done
    HOLDER_IMAGE=$(pinned "$HOLDER_IMAGE") HELPER_IMAGE=$(pinned "$HELPER_IMAGE")
    REGISTRY_IMAGE=$(pinned "$REGISTRY_IMAGE") BUILDER_IMAGE=$(pinned "$BUILDER_IMAGE")
    [ -z "$SANDBOX_IMAGE" ] || SANDBOX_IMAGE=$(pinned "$SANDBOX_IMAGE")
    [ -z "$BROWSER_IMAGE" ] || BROWSER_IMAGE=$(pinned "$BROWSER_IMAGE")
}

require_root() {
    # KODUS_CELL_ROOT (a test prefix) is never a real host.
    [ "$(id -u)" = 0 ] || [ "$DRY_RUN" = 1 ] || [ -n "$PREFIX" ] || rt_die "run as root: the cell host install changes Docker's runtimes, /etc and systemd"
}

# --- commands ---------------------------------------------------------------
cmd_check() {
    settings_defaults
    load_bundle
    run_checks
    report docker-gvisor
}

cmd_install() {
    require_root
    # The flags first, before anything is read from this host.
    if [ -n "$FLEET_BOOTSTRAP" ]; then
        # The image holds no identity and no secret of the control plane: the
        # bundle and a token are for a host that enrolls now.
        [ -z "$BUNDLE$TOKEN_FILE${KODUS_CELL_REGISTRATION_TOKEN:-}" ] || rt_die "--fleet-bootstrap installs a host that enrolls at first boot: no --bundle, --token-file or KODUS_CELL_REGISTRATION_TOKEN (the image holds no identity or OpenBao AppRole)"
        case "$FLEET_BOOTSTRAP" in /*) ;; *) rt_die "--fleet-bootstrap $FLEET_BOOTSTRAP: an absolute path (boat: $FLEET_DEFAULT_BOOTSTRAP)" ;; esac
    else
        [ -n "$BUNDLE" ] || rt_die "--bundle is required (runtime/state/cell-host/ of the control plane), or --fleet-bootstrap FILE for a fleet host image"
    fi
    settings_defaults
    if [ -z "$FLEET_BOOTSTRAP" ]; then
        load_bundle
        [ -n "$HUB_URL" ] || rt_die "the bundle names no HUB_URL"
    fi
    run_checks skip-runsc
    report "docker-gvisor (before runsc)" || exit 1
    begin_dry_run
    discard_dry_run_leftovers
    install_gvisor
    if [ "$DRY_RUN" = 0 ]; then
        run_checks
        report docker-gvisor || exit 1
    fi
    resolve_images
    umask 077
    mkdir -p "$ETC" "$OPT/releases"
    [ -n "$FLEET_BOOTSTRAP" ] || cp "$HUB_CA" "$ETC/hub-ca.pem"
    install_binaries "$CELL_SOURCE"
    build_observer_image
    if [ -n "$FLEET_BOOTSTRAP" ]; then
        # Not enrolled: no registration, no certificate, no cell id, nothing started.
        HUB_URL=$FLEET_HUB_PLACEHOLDER CELL_ID=''
        stage_config
        activate_release
        install_fleet_units
        fleet_enable_units
        if [ "$DRY_RUN" = 1 ]; then
            rt_ok "Dry run of the fleet install done: nothing on this host changed; what it would write is under $DRY_RUN_STAGE."
            return 0
        fi
        rt_ok "Fleet host installed (release $RELEASE, $(readlink "$OPT/current")); not enrolled, nothing started."
        rt_info "It enrolls at first boot from $FLEET_BOOTSTRAP (kodus-cell-enroll.service). Before saving it as an image: $HOST_DIR_R/cell-host.sh seal"
        return 0
    fi
    register_cell
    write_local_pki
    stage_config
    activate_release
    start_units
    if [ "$DRY_RUN" = 1 ]; then
        rt_ok "Dry run of the install done: nothing on this host changed; what it would write is under $DRY_RUN_STAGE."
        return 0
    fi
    rt_ok "Cell $CELL_ID installed (release $RELEASE, $(readlink "$OPT/current"))."
    rt_info "Verify: journalctl -u kodus-cell -f (cell.hello, alerts.source_available); the Runtime screens list the cell."
}

cmd_upgrade() {
    require_root
    [ -s "$ETC/cell.env" ] || rt_die "no cell installed here ($ETC_R/cell.env)"
    CELL_ID=$(rt_env_get "$ETC/cell.env" CELL_ID)
    settings_defaults from-installed
    load_bundle
    HUB_URL=$(sed -n 's/^hubUrl: //p' "$ETC/cell.yaml")
    [ -n "$HUB_CA" ] || HUB_CA="$ETC/hub-ca.pem"
    GIT_API=$(sed -n 's/^gitApi: //p' "$ETC/cell.yaml")
    local inj
    inj=$(rt_env_get "$ETC/cell.env" INJECTOR_ARGS)
    OPENBAO_ADDR=$(printf '%s' "$inj" | sed -n 's/.*-openbao-addr \([^ ]*\).*/\1/p')
    run_checks
    report docker-gvisor || exit 1
    begin_dry_run
    resolve_images
    # Everything of the new release is staged beside the running one; only
    # then does current move, and the cell restart.
    install_binaries "$CELL_SOURCE"
    build_observer_image
    stage_config
    drain_claims
    activate_release
    # The deploy order of the Runtime: injector, egress, then the agent (the
    # agent refuses work until both alert feeds answer).
    run "$SYSTEMCTL" daemon-reload
    drain_recheck
    run "$SYSTEMCTL" restart kodus-cell.target
    if [ "$DRY_RUN" = 1 ]; then
        rt_ok "Dry run of the upgrade done: nothing on this host changed; what it would write is under $DRY_RUN_STAGE."
        return 0
    fi
    rt_ok "Cell $CELL_ID now runs $(readlink "$OPT/current"); 'cell-host.sh rollback' returns to $(readlink "$OPT/previous" 2>/dev/null || echo none)."
}

cmd_rollback() {
    require_root
    begin_dry_run
    local prev cur
    prev=$(readlink "$OPT/previous" 2>/dev/null) || rt_die "no previous release to roll back to"
    cur=$(readlink "$OPT/current")
    drain_claims
    ln -sfn "$prev" "$OPT/current"
    ln -sfn "$cur" "$OPT/previous"
    # The images it ran with (observer, builder, sandbox), its config and
    # its units come back with it.
    apply_release_config "$PREFIX$prev"
    run "$SYSTEMCTL" daemon-reload
    drain_recheck
    run "$SYSTEMCTL" restart kodus-cell.target
    rt_ok "Cell restarted on $prev."
}

cmd_rotate() {
    require_root
    begin_dry_run
    CELL_ID=$(rt_env_get "$ETC/cell.env" CELL_ID)
    [ -n "$CELL_ID" ] || rt_die "no cell installed here"
    write_local_pki rotate
    run "$SYSTEMCTL" restart kodus-cell.target
    rt_ok "Local certificates re-issued; the cell restarted."
}

cmd_status() {
    local u
    printf 'release:  %s\n' "$(readlink "$OPT/current" 2>/dev/null || echo 'not installed')"
    printf 'cell id:  %s\n' "$(rt_env_get "$ETC/cell.env" CELL_ID)"
    for u in kodus-cell-injector.service kodus-cell-egress.service kodus-cell.service kodus-cell-reaper.timer; do
        printf '%-28s %s\n' "$u" "$("$SYSTEMCTL" is-active "$u" 2>/dev/null || true)"
    done
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 5 "http://127.0.0.1:$(rt_env_get "$ETC/cell.env" KODUS_CELL_METRICS_PORT | grep . || echo "$DEFAULT_METRICS_PORT")/metrics" 2>/dev/null | grep -E '^cell_(claims|free_slots|hub_connected|deadman)' || true
    fi
}

cmd_backup() {
    [ -n "$OUT" ] || rt_die "--out FILE is required"
    [ -d "$ETC" ] || rt_die "no cell installed here"
    umask 077
    # Identity (re-registering makes a new cell instead), local PKI and config,
    # and the bake catalog (kodus-ai apps/runtime-cell/README.md: preserve it
    # across upgrades). Build caches and the registry mirror are not saved.
    local paths=("${ETC_R#/}" "${REAPER_ENV#"$PREFIX"/}")
    [ -d "$WORKDIR/state/bakes" ] && paths+=("${WORKDIR_R#/}/state/bakes")
    tar -C "${PREFIX:-/}" -czf "$OUT" "${paths[@]}"
    rt_ok "Cell state saved to $OUT (0600). It holds the cell's private keys."
}

cmd_uninstall() {
    require_root
    local cell
    cell=$(rt_env_get "$ETC/cell.env" CELL_ID)
    run "$SYSTEMCTL" disable --now kodus-cell-reaper.timer kodus-cell.target kodus-cell.service kodus-cell-egress.service kodus-cell-injector.service || true
    run "$DOCKER" rm -f "$EGRESS_NAME" "$INJECTOR_NAME" || true
    run "$DOCKER" network rm "$ENFORCERS_NAME" || true
    if [ -n "$cell" ] && [ "$DRY_RUN" = 0 ]; then
        # Whatever the agent left: its machines and networks carry its label.
        "$DOCKER" ps -aq --filter "label=kodus.cell=$cell" | xargs -r "$DOCKER" rm -f -v >/dev/null 2>&1 || true
        "$DOCKER" network ls -q --filter "label=kodus.cell=$cell" | xargs -r "$DOCKER" network rm >/dev/null 2>&1 || true
        "$DOCKER" volume ls -q --filter "label=kodus.cell=$cell" | xargs -r "$DOCKER" volume rm >/dev/null 2>&1 || true
    fi
    local images runsc_mine=0
    images=$(manifest_images)
    manifest_has runsc && runsc_mine=1
    local workdir_mine=0
    manifest_has "workdir $WORKDIR_R" && workdir_mine=1
    local u
    for u in $UNIT_NAMES; do run rm -f "$UNITS/$u"; done
    # A fleet host's enrollment unit and the drop-ins that wait for it.
    run "$SYSTEMCTL" disable --now "$FLEET_ENROLL_UNIT" || true
    run rm -f "$UNITS/$FLEET_ENROLL_UNIT" "$UNITS/$FLEET_SEAL_UNIT"
    for u in $FLEET_DROPIN_UNITS; do run rm -rf "$UNITS/$u.d"; done
    run "$SYSTEMCTL" daemon-reload
    if [ "$PURGE" = 1 ]; then
        local i
        for i in $images; do run "$DOCKER" rmi "$i" >/dev/null 2>&1 || true; done
        # Only what the cell keeps in --workdir; the directory itself only if
        # install created it and nothing else is left in it.
        run rm -rf "$ETC" "$OPT" "$WORKDIR/work" "$WORKDIR/state" "$WORKDIR/mirror-cache" "$REAPER_ENV"
        if [ "$workdir_mine" = 1 ]; then
            run rmdir "$WORKDIR" 2>/dev/null || rt_warn "kept $WORKDIR_R: it holds files the cell did not put there"
        fi
        rt_info "Removed $ETC_R, $OPT_R and the cell's work/, state/ and mirror-cache/ in $WORKDIR_R."
    else
        rt_info "Kept $ETC_R (identity), $OPT_R and $WORKDIR_R; --purge removes them."
    fi
    if [ "$REMOVE_RUNSC" = 1 ] && [ "$runsc_mine" = 0 ]; then
        rt_warn "runsc was on this host before the cell ($ETC_R/installed does not list it): kept, with its Docker runtime and gvisor-bin/"
    elif [ "$REMOVE_RUNSC" = 1 ]; then
        run "$LOCAL_BIN/runsc" uninstall --runtime runsc || true
        run "$SYSTEMCTL" reload docker
        run rm -rf "$LOCAL_BIN/runsc" "$LOCAL_BIN/containerd-shim-runsc-v1" "$SIDECARS"
        if [ "$DRY_RUN" = 0 ] && [ -f "$ETC/installed" ]; then
            grep -vx runsc "$ETC/installed" >"$ETC/installed.new" || true
            mv "$ETC/installed.new" "$ETC/installed"
        fi
    fi
    rt_ok "Cell ${cell:-?} removed from this host. Revoke it in Kodus too: POST /runtime/cells/${cell:-<id>}/revoke (org owner)."
}

# Sourced (scripts/runtime/test-cell-host-unit.sh): the functions only.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

case "$COMMAND" in
    check) cmd_check ;;
    install) cmd_install ;;
    seal) cmd_seal ;;
    fleet-wait) cmd_fleet_wait ;;
    fleet-finish) cmd_fleet_finish ;;
    upgrade) cmd_upgrade ;;
    rollback) cmd_rollback ;;
    rotate-local-pki) cmd_rotate ;;
    status) cmd_status ;;
    backup) cmd_backup ;;
    uninstall) cmd_uninstall ;;
    '' | -h | --help | help) usage ;;
    *) rt_die "unknown command '$COMMAND' (see --help)" ;;
esac
