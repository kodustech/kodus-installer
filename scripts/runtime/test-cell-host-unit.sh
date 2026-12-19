#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # single-quoted text is matched; variables are read by the sourced cell-host.sh
# Unit tests of scripts/runtime/cell-host.sh that need no root, no Docker and
# no systemd: each test sources cell-host.sh in a bash of its own, with every
# path written under a throwaway root (KODUS_CELL_ROOT), a docker and a
# systemctl that only log what they are asked (KODUS_CELL_DOCKER,
# KODUS_CELL_SYSTEMCTL), a /proc/meminfo of the test's own
# (KODUS_CELL_MEMINFO) and the cell's metrics from a file (a curl on PATH).
# The test hooks are read only under KODUS_RUNTIME_TEST_MODE=1.
#
# Each test is named after what it keeps from happening to a customer's
# shared server. Runs on Linux and macOS.
# Usage: scripts/runtime/test-cell-host-unit.sh [TEST_FUNCTION...]
set -euo pipefail
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
CH="$(dirname "$SELF")/cell-host.sh"
export KODUS_RUNTIME_TEST_MODE=1

# --- one test's host ----------------------------------------------------------
# new_host: $H holds root/ (KODUS_CELL_ROOT), bin/ (docker, systemctl, curl),
# meminfo, and the logs of what the stubs were asked.
new_host() {
    H=$(mktemp -d "${TMPDIR:-/tmp}/cell-unit.XXXXXX")
    mkdir -p "$H/root" "$H/bin" "$H/systemd-run" "$H/images"
    cat >"$H/bin/docker" <<'EOF'
#!/usr/bin/env bash
# A rootful Docker that logs every call; STUB_* and files under $STUB_H shape its answers.
printf '%s\n' "$*" >>"$STUB_H/docker.log"
case "$1 $2" in
    "version --format") echo 27.3.1 ;;
    "info --format")
        case "$3" in
            *Runtimes*)
                # After a `runsc install` (fake_gvisor's runsc leaves a mark), a reloaded Docker lists runsc;
                # STUB_RUNSC_NEVER keeps it from ever listing it.
                # STUB_RUNSC_LOOKS=N: Docker lists it only from its Nth look after the install (a slow reload).
                looks=0
                if [ -f "$STUB_H/runsc-registered" ]; then
                    looks=$(($(cat "$STUB_H/runsc-looks" 2>/dev/null || echo 0) + 1))
                    echo "$looks" >"$STUB_H/runsc-looks"
                fi
                if [ -z "${STUB_RUNTIMES:-}" ] && [ -f "$STUB_H/runsc-registered" ] && [ -z "${STUB_RUNSC_NEVER:-}" ] &&
                    [ "$looks" -ge "${STUB_RUNSC_LOOKS:-1}" ]; then
                    echo '{"runc":{},"runsc":{}}'
                else
                    echo "${STUB_RUNTIMES:-{\"runc\":{\}\}}"
                fi ;;
            *SecurityOptions*) echo '["name=seccomp,profile=builtin","name=cgroupns"]' ;;
            *DockerRootDir*) echo "${STUB_DOCKER_ROOT:-/var/lib/docker}" ;;
            *) echo '{}' ;;
        esac ;;
    "image inspect")
        ref=${*: -1}
        [ -e "$STUB_H/images/$(printf '%s' "$ref" | tr '/:@' '___')" ] || exit 1
        case "$*" in *--format*) printf 'sha256:%064d\n' 7 ;; esac ;;
    "pull "* | "pull -q") touch "$STUB_H/images/$(printf '%s' "${*: -1}" | tr '/:@' '___')" ;;
    "build "*) [ "${STUB_BUILD_FAIL:-0}" = 1 ] && { echo "build failed" >&2; exit 1; }
        touch "$STUB_H/images/$(printf '%s' "$4" | tr '/:@' '___')" ;;
    "network ls") [ -f "$STUB_H/networks" ] && awk '{ print $1 }' "$STUB_H/networks" ;;
    "network inspect")
        shift 2
        while [ $# -gt 0 ]; do
            case "$1" in --format) shift 2; continue ;; esac
            grep "^$1 " "$STUB_H/networks" | cut -d' ' -f2-
            shift
        done ;;
    "ps "*) [ -f "$STUB_H/ps" ] && cat "$STUB_H/ps" ;;
    *) ;;
esac
exit 0
EOF
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$STUB_H/systemctl.log"\ncase "$1" in is-active) [ "${STUB_ACTIVE:-0}" = 1 ] || { echo inactive; exit 3; }; echo active ;; esac\nexit 0\n' >"$H/bin/systemctl"
    # The agent's /metrics: the file $STUB_H/metrics; refused when absent.
    cat >"$H/bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
    */metrics*) [ -f "$STUB_H/metrics" ] || exit 7; cat "$STUB_H/metrics" ;;
    *) exit 7 ;;
esac
EOF
    chmod 755 "$H/bin/docker" "$H/bin/systemctl" "$H/bin/curl"
    # 16 GB of which 6 GB are used by the host's other apps.
    meminfo 16384 10240
    export H STUB_H=$H KODUS_CELL_ROOT=$H/root KODUS_CELL_DOCKER=$H/bin/docker KODUS_CELL_SYSTEMCTL=$H/bin/systemctl
    export KODUS_CELL_SYSTEMD_RUN=$H/systemd-run KODUS_CELL_MEMINFO=$H/meminfo PATH="$H/bin:$PATH"
}
meminfo() { printf 'MemTotal:       %d kB\nMemFree:        1024 kB\nMemAvailable:   %d kB\n' $(($1 * 1024)) $(($2 * 1024)) >"$H/meminfo"; }

# load [ARGS...]: cell-host.sh's functions, as if run with ARGS.
load() {
    set -- "${1:-check}" "${@:2}"
    # shellcheck source=cell-host.sh
    . "$CH"
    set +u
}

# A cell bundle (runtime/state/cell-host/ of the control plane) and the five
# binaries of a cell release (scripts that exit 0).
bundle() {
    local b=$H/bundle
    mkdir -p "$b" "$H/cellbin"
    printf 'HUB_URL=wss://hub.example.internal:3410/cells\nOPENBAO_ADDR=\nGIT_API=https://api.github.com\n' >"$b/cell-host.conf"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$b/hub-ca.key" \
        -out "$b/hub-ca.pem" -subj /CN=hub-ca -days 1 2>/dev/null
    for x in cell egress injector observer reaper; do printf '#!/bin/sh\nexit 0\n' >"$H/cellbin/$x"; chmod 755 "$H/cellbin/$x"; done
    printf '%s\n' "$b"
}

# A stand-in for `cell register`: an identity signed by a CA of the test's own.
fake_identity() { # fake_identity CELL_ID
    local i=$ETC/identity
    mkdir -p "$i"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$i/issuer.key" \
        -out "$i/issuer.pem" -subj /CN=issuer -days 1 2>/dev/null
    cp "$i/issuer.pem" "$i/ca.pem"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$i/key.pem" \
        -out "$i/cert.pem" -subj "/O=kodus-runtime/OU=cell/CN=$1" -days 1 2>/dev/null
}

# A gVisor archive of the test's own, pinned in a gvisor.tsv of the test's own.
fake_gvisor() {
    mkdir -p "$H/gv/gvisor-bin"
    printf '#!/bin/sh\n[ "$1" = install ] && touch "$STUB_H/runsc-registered"\necho "runsc version release-20990101.0"\n' >"$H/gv/runsc"
    printf '#!/bin/sh\n' >"$H/gv/containerd-shim-runsc-v1"
    printf '#!/bin/sh\n' >"$H/gv/gvisor-bin/gvisor_sentry"
    chmod 755 "$H/gv/runsc" "$H/gv/containerd-shim-runsc-v1" "$H/gv/gvisor-bin/gvisor_sentry"
    tar -cjf "$H/gvisor.tar.bz2" -C "$H/gv" runsc containerd-shim-runsc-v1 gvisor-bin
    printf '20990101.0\t%s\t%s\t2099-01-01\n' "$(uname -m)" "$(sha512sum "$H/gvisor.tar.bz2" | cut -d' ' -f1)" >"$H/gvisor.tsv"
    RT_GVISOR=$H/gvisor.tsv
}

# snapshot: every path under the test's host root, with each file's sum and
# each link's target.
snapshot() {
    (cd "$H/root" && find . -print | LC_ALL=C sort | while IFS= read -r f; do
        if [ -L "$f" ]; then printf '%s -> %s\n' "$f" "$(readlink "$f")"
        elif [ -f "$f" ]; then printf '%s %s\n' "$f" "$(cksum <"$f")"
        else printf '%s\n' "$f"; fi
    done)
}

# stub_steps: the parts of install and upgrade that need a real host
# (checks, gVisor, the images, cell register) do nothing, or the least.
stub_steps() {
    require_root() { :; }
    run_checks() { :; }
    report() { :; }
    install_gvisor() { :; }
    resolve_images() {
        [ -n "$RELEASE" ] || RELEASE=r1
        HOLDER_IMAGE="sha256:$(printf '%064d' 1)" HELPER_IMAGE="sha256:$(printf '%064d' 2)"
        REGISTRY_IMAGE="sha256:$(printf '%064d' 3)" BUILDER_IMAGE="sha256:$(printf '%064d' 4)"
        SANDBOX_IMAGE='' BROWSER_IMAGE='' CELL_SOURCE="bin:$H/cellbin"
    }
    register_cell() { [ -s "$ETC/identity/cert.pem" ] || fake_identity cell-unit; CELL_ID=cell-unit; }
}
real() { # real FN...: cell-host.sh's own FN again, after stub_steps
    local f
    for f in "$@"; do
        # shellcheck source=/dev/null
        . <(sed -n "/^$f() {/,/^}/p" "$CH")
    done
}

# installed [ARGS...]: a cell installed here with ARGS (stubbed host steps).
installed() {
    local b
    b=$(bundle)
    load install --bundle "$b" "$@"
    stub_steps
    ${UNITS_SETUP:-true}
    cmd_install
}
upgraded() { # upgraded [ARGS...]: then upgraded with ARGS
    load upgrade "$@"
    stub_steps
    ${UNITS_SETUP:-true}
    cmd_upgrade
}

# child FN [ARGS...]: FN in a bash of its own under set -e, as cell-host.sh
# runs (a failing command stops it); its exit status, its output on ours.
child() { bash "$SELF" --run "$@"; }

# What a test checks.
has() { grep -F -- "$1" "$2" >/dev/null || { printf 'no "%s" in %s:\n' "$1" "$2"; cat "$2" 2>/dev/null; return 1; }; }
hasnt() { if grep -F -- "$1" "$2" >/dev/null 2>&1; then printf '"%s" is in %s:\n' "$1" "$2"; cat "$2"; return 1; fi; }
fails_with() { # fails_with TEXT CMD...: CMD exits non-zero, saying TEXT
    local out rc=0
    out=$("${@:2}" 2>&1) || rc=$?
    [ "$rc" != 0 ] || { printf 'exit 0, expected a failure:\n%s\n' "$out"; return 1; }
    printf '%s\n' "$out" | grep -F -- "$1" >/dev/null || { printf 'no "%s" in:\n%s\n' "$1" "$out"; return 1; }
}

# --- tests ---------------------------------------------------------------------
test_sourcing_runs_no_command() {
    new_host
    load install --dry-run
    [ "$COMMAND" = install ] && [ "$DRY_RUN" = 1 ]
    [ ! -e "$H/docker.log" ] && [ ! -e "$H/systemctl.log" ]
}

# Finding: an upgrade rewrote cell.yaml and CELL_ARGS from defaults, moving the
# cell's scratch back to /var/lib/kodus-cell (the root disk the customer's
# apps share) and dropping hand tuning.
test_upgrade_keeps_custom_workdir_and_extra_cell_args() {
    new_host
    installed --workdir /srv/kodus-cell --extra-cell-args "-gvisor-max-builds 2"
    has "workDir: /srv/kodus-cell/work" "$ETC/cell.yaml"
    has "-gvisor-max-builds 2" "$ETC/cell.env"
    upgraded --release r2
    has "KODUS_CELL_RELEASE=r2" "$ETC/cell.env"
    has "workDir: /srv/kodus-cell/work" "$ETC/cell.yaml"
    has "stateDir: /srv/kodus-cell/state" "$ETC/cell.yaml"
    has "WORKDIR=/srv/kodus-cell/work" "$REAPER_ENV"
    has "-gvisor-max-builds 2" "$ETC/cell.env"
    test -d "$H/root/srv/kodus-cell/mirror-cache"
    [ ! -e "$H/root/var/lib/kodus-cell" ] || { echo "/var/lib/kodus-cell created"; return 1; }
}

test_extra_cell_args_refuses_what_breaks_cell_env() {
    new_host
    fails_with "--extra-cell-args: no quotes, backslashes" installed --extra-cell-args '-x "$(id)"'
}

# Finding: --workdir was honoured by cell.yaml but the egress unit kept
# mounting /var/lib/kodus-cell/mirror-cache, filling the root disk with the
# registry mirror while the workdir sat empty.
test_custom_workdir_reaches_the_egress_mirror_cache() {
    new_host
    installed --workdir /srv/kodus-cell
    has "-v /srv/kodus-cell/mirror-cache:/var/cache/kodus-mirror" "$UNITS/kodus-cell-egress.service"
    grep -v '^#' "$UNITS/kodus-cell-egress.service" >"$H/egress-directives"
    hasnt "/var/lib/kodus-cell" "$H/egress-directives"
    # And the copy the release keeps for a rollback.
    has "-v /srv/kodus-cell/mirror-cache:" "$H/root$(readlink "$OPT/current")/systemd/kodus-cell-egress.service"
}

test_unit_placeholders_are_substituted_and_unknown_ones_refused() {
    new_host
    load install --workdir /srv/kodus-cell
    printf 'ExecStart=@DOCKER@ run -v @WORKDIR@/mirror-cache:/m\n' >"$H/u.service"
    render_unit "$H/u.service" "$H/out.service"
    has "-v /srv/kodus-cell/mirror-cache:/m" "$H/out.service"
    hasnt "@" "$H/out.service"
    printf 'X=@SOMETHING_NEW@\n' >"$H/v.service"
    fails_with "@SOMETHING_NEW@" render_unit "$H/v.service" "$H/out2.service"
}

# Finding: the cell's memory admission took MemTotal less 1 GB as its own, as
# on a dedicated host: next to Kodus (or any app) it admits claims into memory
# those apps use, and the kernel's OOM killer picks among them.
test_shared_host_memory_reserve_counts_the_apps_already_running() {
    new_host
    meminfo 16384 10240 # 6 GB in use by the host's other apps
    installed
    has "KODUS_CELL_MEMORY_RESERVE_MB=7168" "$ETC/cell.env"
    has "-memory-reserve-mb 7168" "$ETC/cell.env"
    hasnt "-memory-allocatable-mb" "$ETC/cell.env"
}

test_memory_reserve_survives_upgrade_while_claims_use_memory() {
    new_host
    meminfo 16384 10240
    installed
    meminfo 16384 2048 # the cell's own claims now hold most of it
    upgraded
    has "-memory-reserve-mb 7168" "$ETC/cell.env"
}

test_reinstall_and_check_keep_the_reserve_while_claims_use_memory() {
    new_host
    meminfo 16384 10240
    installed
    meminfo 16384 2048
    installed
    has "-memory-reserve-mb 7168" "$ETC/cell.env"
    load check
    settings_defaults
    [ "$MEMORY_RESERVE_MB" = 7168 ]
}

test_memory_flags_reach_the_cell() {
    new_host
    installed --memory-reserve-mb 4096 --memory-allocatable-mb 8192
    has "-memory-reserve-mb 4096" "$ETC/cell.env"
    has "-memory-allocatable-mb 8192" "$ETC/cell.env"
    upgraded
    has "-memory-reserve-mb 4096" "$ETC/cell.env"
    has "-memory-allocatable-mb 8192" "$ETC/cell.env"
    fails_with "--memory-reserve-mb 1g: a whole number of MB" installed --memory-reserve-mb 1g
}

test_check_refuses_a_host_whose_free_memory_holds_no_claim() {
    new_host
    meminfo 8192 2048 # 8 GB, 6 GB of it in use
    load check
    settings_defaults
    MISSING=() WARNINGS=() OKS=()
    check_memory
    printf '%s\n' "${MISSING[@]}" >"$H/missing"
    has "below one claim of the cell's default size (4096 MB)" "$H/missing"
    has "FIX:" "$H/missing"
}

test_check_warns_when_allocatable_exceeds_free_memory() {
    new_host
    meminfo 16384 6144
    load check --memory-allocatable-mb 12288
    settings_defaults
    MISSING=() WARNINGS=() OKS=()
    check_memory
    [ "${#MISSING[@]}" = 0 ]
    printf '%s\n' "${WARNINGS[@]}" >"$H/warnings"
    has "--memory-allocatable-mb 12288 is more than the 6144 MB free now" "$H/warnings"
}

# The units of a kodus-ai release that ships kodus-cell.slice (placeholders
# @MEMORY_MAX@, @CPU_QUOTA@, @TASKS_MAX@).
with_slice_units() {
    mkdir -p "$H/data"
    cp -R "$RT_DATA/." "$H/data/"
    printf '[Slice]\nMemoryMax=@MEMORY_MAX@\nCPUQuota=@CPU_QUOTA@\nTasksMax=@TASKS_MAX@\n' >"$H/data/cell/systemd/kodus-cell.slice"
    RT_DATA=$H/data
}

# Finding: the docs implied per-claim cgroup limits were on, but nothing
# bounded the cell on a shared host: no slice, -gvisor-claim-limits off.
test_cell_slice_caps_the_cell_below_the_host() {
    new_host
    meminfo 16384 10240
    UNITS_SETUP=with_slice_units installed
    local cpus
    cpus=$(getconf _NPROCESSORS_ONLN)
    has "MemoryMax=9216M" "$UNITS/kodus-cell.slice"
    has "CPUQuota=$((cpus * 75))%" "$UNITS/kodus-cell.slice"
    has "TasksMax=4096" "$UNITS/kodus-cell.slice"
    has "KODUS_CELL_SLICE_MEMORY_MAX_MB=9216" "$ETC/cell.env"
    test -s "$H/root$(readlink "$OPT/current")/systemd/kodus-cell.slice"
    # Claim limits need Docker's systemd cgroup driver, runsc --systemd-cgroup
    # and a per-cell root slice: not set up here, so never asked for.
    hasnt "gvisor-claim-limits" "$ETC/cell.env"
}

test_cell_slice_settings_are_flags_and_survive_upgrade() {
    new_host
    UNITS_SETUP=with_slice_units installed --slice-memory-max-mb 6000 --slice-cpu-quota 150 --slice-tasks-max 2048
    UNITS_SETUP=with_slice_units upgraded
    has "MemoryMax=6000M" "$UNITS/kodus-cell.slice"
    has "CPUQuota=150%" "$UNITS/kodus-cell.slice"
    has "TasksMax=2048" "$UNITS/kodus-cell.slice"
}

# Finding: the vendored units ran the agent, egress and injector outside any
# slice, so nothing bounded them on a shared host. kodus-ai's units name
# kodus-cell.slice; the slice is started by them and must never be enabled
# or started on its own (its header says so).
test_cell_units_run_in_the_slice_never_enabled_on_its_own() {
    new_host
    installed
    test -s "$UNITS/kodus-cell.slice"
    if grep -E '@[A-Z_]+@' "$UNITS/kodus-cell.slice"; then echo "a placeholder is left"; return 1; fi
    local u
    for u in kodus-cell.service kodus-cell-egress.service kodus-cell-injector.service; do
        has "Slice=kodus-cell.slice" "$UNITS/$u"
    done
    hasnt "kodus-cell.slice" "$H/systemctl.log"
}

# Finding: the egress and the injector (which holds org secrets) ran as root
# with every capability, next to every claim.
test_enforcers_run_unprivileged() {
    new_host
    installed
    local u
    for u in kodus-cell-egress.service kodus-cell-injector.service; do
        has "--user 65532:65532 --cap-drop ALL --security-opt no-new-privileges" "$UNITS/$u"
        has "NoNewPrivileges=yes" "$UNITS/$u"
    done
    has "chown -R 65532:65532 /etc/kodus/cell/injector" "$UNITS/kodus-cell-injector.service"
    has "chown -R 65532:65532 $DEFAULT_WORKDIR/mirror-cache /etc/kodus/cell/egress" "$UNITS/kodus-cell-egress.service"
    # The cell keeps its host's build cache unless the operator asks.
    hasnt "-gvisor-prune-host-build-cache" "$ETC/cell.env"
}

# Finding: every cell host held one injector AppRole (from the bundle) whose
# policy read every organization's secrets. The injector now reads a claim's
# secrets with the token the hub mints for that claim, and holds none.
test_cell_holds_no_static_openbao_approle() {
    new_host
    local b
    b=$(bundle)
    printf 'HUB_URL=wss://hub.example.internal:3410/cells\nOPENBAO_ADDR=https://hub.example.internal:8200\nGIT_API=https://api.github.com\n' >"$b/cell-host.conf"
    cp "$b/hub-ca.pem" "$b/openbao-ca.pem"
    # What a bundle of the old model carried, and what an earlier install left.
    printf role >"$b/injector-role-id" && printf secret >"$b/injector-secret-id"
    mkdir -p "$H/root/etc/kodus/cell/injector"
    printf role >"$H/root/etc/kodus/cell/injector/openbao-injector-role-id"
    printf secret >"$H/root/etc/kodus/cell/injector/openbao-injector-secret-id"
    load install --bundle "$b"
    stub_steps
    cmd_install >/dev/null
    has "-openbao-addr https://hub.example.internal:8200 -openbao-ca /etc/kodus/injector/openbao-ca.pem" "$ETC/cell.env"
    hasnt "role-id" "$ETC/cell.env"
    hasnt "secret-id" "$ETC/cell.env"
    test -s "$ETC/injector/openbao-ca.pem"
    if [ -n "$(find "$ETC/injector" -name '*role-id*' -o -name '*secret-id*')" ]; then echo "an AppRole file is left on the host"; return 1; fi
}

# checks MISSING|WARNINGS FUNCTION: what one check found, a line each, in $H/found.
checks() {
    MISSING=() WARNINGS=() OKS=()
    "$2"
    local m
    : >"$H/found"
    if [ "$1" = MISSING ]; then
        for m in ${MISSING[@]+"${MISSING[@]}"}; do printf '%s\n' "$m" >>"$H/found"; done
    else
        for m in ${WARNINGS[@]+"${WARNINGS[@]}"}; do printf '%s\n' "$m" >>"$H/found"; done
    fi
}

# Finding: the egress and injector publish 127.0.0.1:9443 and :9445 and the
# agent serves metrics on :9466, never checked: Portainer's 9443 makes the
# egress fail to start (and with it the cell) or the cell hit the wrong server.
test_check_refuses_a_port_another_app_holds() {
    new_host
    load check
    settings_defaults
    listening_ports() { printf '9443\n22\n'; }
    checks MISSING check_ports
    has "127.0.0.1:9443 (the egress's control port) is taken by another program" "$H/found"
    has "FIX:" "$H/found"
}

test_check_accepts_the_cells_own_ports() {
    new_host
    load check
    settings_defaults
    listening_ports() { printf '9443\n9445\n9466\n'; }
    printf 'kodus-cell-egress 127.0.0.1:9443->9443/tcp\nkodus-cell-injector 127.0.0.1:9445->9445/tcp\n' >"$H/ps"
    STUB_ACTIVE=1 checks MISSING check_ports
    [ ! -s "$H/found" ] || { cat "$H/found"; return 1; }
}

test_metrics_port_is_configurable_and_kept() {
    new_host
    installed --metrics-port 9476
    has "metricsAddr: 127.0.0.1:9476" "$ETC/cell.yaml"
    upgraded
    has "metricsAddr: 127.0.0.1:9476" "$ETC/cell.yaml"
}

# Finding: the enforcers network (10.214.0.0/29) and the claims' pool
# (10.213.0.0/16) were never checked against the host's networks: an overlap
# cuts the customer's own containers or LAN off, or the cell's claims.
test_check_refuses_networks_on_the_cells_subnets() {
    new_host
    printf 'n1 app_default|10.213.4.0/24 |\nn2 vpn|10.214.0.0/24 |\n' >"$H/networks"
    load check
    settings_defaults
    host_routes() { :; }
    checks MISSING check_subnets
    has "Docker network app_default (10.213.4.0/24) overlaps 10.213.0.0/16" "$H/found"
    has "Docker network vpn (10.214.0.0/24) overlaps the enforcers network 10.214.0.0/29" "$H/found"
    has "FIX: --enforcers-subnet" "$H/found"
}

test_check_refuses_a_route_on_the_claims_pool() {
    new_host
    load check
    settings_defaults
    host_routes() { printf '10.0.0.0/8\n192.168.1.0/24\n'; }
    checks MISSING check_subnets
    has "route 10.0.0.0/8 overlaps 10.213.0.0/16" "$H/found"
}

test_check_ignores_the_cells_own_networks() {
    new_host
    printf 'n3 kodus-cell-enforcers|10.214.0.0/29 |\nn4 claim-x|10.213.7.0/24 |cell-unit\nn5 bridge|172.17.0.0/16 |\n' >"$H/networks"
    load check
    settings_defaults
    host_routes() { printf '172.17.0.0/16\n'; }
    checks MISSING check_subnets
    [ ! -s "$H/found" ] || { cat "$H/found"; return 1; }
}

test_enforcers_subnet_flag_moves_both_addresses() {
    new_host
    installed --enforcers-subnet 10.250.0.8/29
    has "ENFORCERS_SUBNET=10.250.0.8/29" "$ETC/cell.env"
    has "EGRESS_ENFORCER_IP=10.250.0.10" "$ETC/cell.env"
    has "INJECTOR_ENFORCER_IP=10.250.0.11" "$ETC/cell.env"
    fails_with "--enforcers-subnet 10.250.0.0/30: a /29" installed --enforcers-subnet 10.250.0.0/30
}

# Finding: only the workdir's disk was checked; images, build layers and the
# claims' containers fill Docker's data root, which the customer's other
# containers share.
test_check_refuses_a_full_docker_data_root() {
    new_host
    export STUB_DOCKER_ROOT=/srv/docker
    load check
    settings_defaults
    bytes_free_gb() { case "$1" in */srv/docker) echo 3 ;; *) echo 500 ;; esac; }
    existing_parent() { printf '%s' "$1"; }
    checks MISSING check_disk_gvisor
    has "Docker's data root /srv/docker has 3 GB free" "$H/found"
    has "FIX:" "$H/found"
}

test_check_warns_on_a_tight_docker_data_root() {
    new_host
    export STUB_DOCKER_ROOT=/srv/docker
    load check
    settings_defaults
    bytes_free_gb() { case "$1" in */srv/docker) echo 25 ;; *) echo 500 ;; esac; }
    existing_parent() { printf '%s' "$1"; }
    checks WARNINGS check_disk_gvisor
    has "Docker's data root /srv/docker has 25 GB free" "$H/found"
}

# Finding: upgrade pointed `current` at the new release before the observer
# image was built and the config written: a failure there left the running
# cell's next restart on new binaries with the old config and units.
test_failed_upgrade_leaves_the_running_release_untouched() {
    new_host
    installed
    local cur env units
    cur=$(readlink "$OPT/current")
    env=$(cat "$ETC/cell.env") units=$(cat "$UNITS/kodus-cell-egress.service")
    : >"$H/systemctl.log"
    if STUB_BUILD_FAIL=1 child upgraded --release r2; then
        echo "upgrade succeeded with a failing observer build"; return 1
    fi
    [ "$(readlink "$OPT/current")" = "$cur" ] || { echo "current moved to $(readlink "$OPT/current")"; return 1; }
    [ "$(cat "$ETC/cell.env")" = "$env" ] || { echo "cell.env changed"; return 1; }
    [ "$(cat "$UNITS/kodus-cell-egress.service")" = "$units" ] || { echo "units changed"; return 1; }
    hasnt "restart" "$H/systemctl.log"
}

test_upgrade_flips_current_after_staging_then_restarts() {
    new_host
    installed
    : >"$H/systemctl.log"
    upgraded --release r2
    case "$(readlink "$OPT/current")" in */r2-*) ;; *) echo "current: $(readlink "$OPT/current")"; return 1 ;; esac
    has "KODUS_CELL_RELEASE=r2" "$ETC/cell.env"
    test -s "$H/root$(readlink "$OPT/current")/cell.yaml"
    has "restart kodus-cell.target" "$H/systemctl.log"
}

# Finding: upgrade and rollback restarted kodus-cell.target at once, ending
# every Run in flight on the cell (the agent releases its claims on SIGTERM).
metrics() { printf '# TYPE cell_claims gauge\ncell_claims{state="ready"} %d\ncell_claims{state="held"} %d\ncell_claims{state="released"} 5\ncell_claims{state="failed"} 1\n' "$1" "$2" >"$H/metrics"; }

test_upgrade_does_not_restart_over_live_claims() {
    new_host
    installed
    local cur
    cur=$(readlink "$OPT/current")
    metrics 2 1
    : >"$H/systemctl.log"
    fails_with "3 claim(s) still live on this cell" child upgraded --release r2 --drain-timeout 0
    fails_with "--force" child upgraded --release r2 --drain-timeout 0
    hasnt "restart" "$H/systemctl.log"
    [ "$(readlink "$OPT/current")" = "$cur" ] || { echo "current moved"; return 1; }
}

test_upgrade_force_restarts_over_live_claims_and_says_so() {
    new_host
    installed
    metrics 2 0
    upgraded --release r2 --force >"$H/out" 2>&1
    has "2 claim(s) live on this cell: restarting anyway (--force)" "$H/out"
    has "restart kodus-cell.target" "$H/systemctl.log"
}

test_upgrade_restarts_once_no_claim_is_live() {
    new_host
    installed
    metrics 0 0
    upgraded --release r2 --drain-timeout 0 >"$H/out" 2>&1
    has "No claim live on this cell" "$H/out"
    has "restart kodus-cell.target" "$H/systemctl.log"
}

test_rollback_does_not_restart_over_live_claims() {
    new_host
    installed
    metrics 0 0
    upgraded --release r2
    metrics 1 0
    : >"$H/systemctl.log"
    fails_with "1 claim(s) still live on this cell" child rollback_now --drain-timeout 0
    hasnt "restart" "$H/systemctl.log"
}
rollback_now() { load rollback "$@"; stub_steps; cmd_rollback; }

# Finding: --dry-run, documented as printing what would change, installed
# runsc and gVisor's sidecars in /usr/local/bin, the cell's binaries, its PKI,
# config and units, and a throwaway cell-dry-run identity a later real
# install took as its own.
test_dry_run_install_writes_nothing_on_the_host() {
    new_host
    local b before
    b=$(bundle)
    before=$(snapshot)
    load install --bundle "$b" --dry-run --gvisor-archive "$H/gvisor.tar.bz2"
    stub_steps
    fake_gvisor
    real install_gvisor register_cell
    cmd_install >"$H/out" 2>&1 || { cat "$H/out"; return 1; }
    [ "$(snapshot)" = "$before" ] || { diff <(printf '%s\n' "$before") <(snapshot) | head -20; return 1; }
    hasnt "restart" "$H/systemctl.log"
    if grep -E '^(pull|build|tag|create|cp|rm|network create)' "$H/docker.log"; then echo "docker changed"; return 1; fi
    has "Dry run: nothing on this host changes" "$H/out"
    rm -rf "$(sed -n 's/.*what would be written goes under \(.*\)$/\1/p' "$H/out")"
}

test_dry_run_stages_what_install_would_write() {
    new_host
    local b
    b=$(bundle)
    load install --bundle "$b" --dry-run --dry-run-dir "$H/dry"
    stub_steps
    real register_cell
    cmd_install >"$H/out" 2>&1 || { cat "$H/out"; return 1; }
    has "workDir: /var/lib/kodus-cell/work" "$H/dry/etc/kodus/cell/cell.yaml"
    test -s "$H/dry/etc/systemd/system/kodus-cell.service"
    has "[dry-run] KODUS_CELL_REGISTRATION_TOKEN=<token>" "$H/out"
    [ ! -e "$H/root/etc" ] && [ ! -e "$H/root/opt" ]
}

test_dry_run_upgrade_writes_nothing_on_the_host() {
    new_host
    installed
    local before
    before=$(snapshot)
    : >"$H/systemctl.log"
    upgraded --release r2 --dry-run --dry-run-dir "$H/dry" >"$H/out" 2>&1 || { cat "$H/out"; return 1; }
    [ "$(snapshot)" = "$before" ] || { diff <(printf '%s\n' "$before") <(snapshot) | head -20; return 1; }
    hasnt "restart" "$H/systemctl.log"
    has "KODUS_CELL_RELEASE=r2" "$H/dry/etc/kodus/cell/cell.env"
}

test_real_install_discards_an_earlier_dry_run_identity() {
    new_host
    load check
    mkdir -p "$ETC/identity"
    printf 'x\n' >"$ETC/identity/.dry-ca.key"
    fake_identity cell-dry-run
    printf 'CELL_ID=cell-dry-run\n' >"$ETC/cell.env"
    installed
    [ ! -e "$ETC/identity/.dry-ca.key" ] || { echo ".dry-ca.key kept"; return 1; }
    openssl x509 -in "$ETC/identity/cert.pem" -noout -subject | grep 'CN *= *cell-unit' >/dev/null
    openssl x509 -in "$ETC/observer-client-cert.pem" -noout -subject | grep 'CN *= *cell-unit' >/dev/null
    has "CELL_ID=cell-unit" "$ETC/cell.env"
}

# Finding: uninstall --remove-runsc removed a runsc the customer had before
# the cell (install kept it, without a record), and uninstall left the images
# install pulled and the claims' volumes behind.
uninstall_now() { load uninstall "$@"; stub_steps; cmd_uninstall; }

test_uninstall_keeps_a_runsc_the_cell_did_not_install() {
    new_host
    installed
    mkdir -p "$LOCAL_BIN/gvisor-bin"
    printf '#!/bin/sh\nexit 0\n' >"$LOCAL_BIN/runsc" && chmod 755 "$LOCAL_BIN/runsc"
    uninstall_now --remove-runsc >"$H/out" 2>&1
    test -x "$LOCAL_BIN/runsc" || { echo "the customer's runsc was removed"; cat "$H/out"; return 1; }
    test -d "$LOCAL_BIN/gvisor-bin"
    has "runsc was on this host before the cell" "$H/out"
    hasnt "reload docker" "$H/systemctl.log"
}

installed_with_real_gvisor() { # installed_with_real_gvisor: install runs its own install_gvisor
    local b
    b=$(bundle)
    load install --bundle "$b" --gvisor-archive "$H/gvisor.tar.bz2"
    stub_steps
    fake_gvisor
    real install_gvisor
    cmd_install
}

test_install_refuses_a_docker_that_never_lists_runsc_after_its_reload() {
    new_host
    export STUB_RUNSC_NEVER=1 KODUS_CELL_RUNSC_WAIT_S=0
    fails_with "Docker did not list the runsc runtime 0 s after its reload" child installed_with_real_gvisor
}

test_install_waits_for_a_docker_that_lists_runsc_a_few_looks_after_its_reload() {
    new_host
    export STUB_RUNSC_LOOKS=3 KODUS_CELL_RUNSC_WAIT_S=5
    child installed_with_real_gvisor
    [ "$(cat "$H/runsc-looks")" -ge 3 ] || { printf 'Docker was looked at %s times, expected 3\n' "$(cat "$H/runsc-looks")"; return 1; }
}

test_uninstall_removes_the_runsc_install_put_there() {
    new_host
    local b
    b=$(bundle)
    load install --bundle "$b" --gvisor-archive "$H/gvisor.tar.bz2"
    stub_steps
    fake_gvisor
    real install_gvisor
    cmd_install >/dev/null
    has "runsc" "$ETC/installed"
    test -x "$LOCAL_BIN/runsc"
    uninstall_now --remove-runsc >"$H/out" 2>&1
    [ ! -e "$LOCAL_BIN/runsc" ] && [ ! -e "$LOCAL_BIN/gvisor-bin" ] && [ ! -e "$LOCAL_BIN/containerd-shim-runsc-v1" ]
}

test_uninstall_purge_removes_the_images_install_pulled_and_no_other() {
    new_host
    installed
    touch "$H/images/example.invalid_theirs_1"
    ensure_image example.invalid/theirs:1
    ensure_image example.invalid/ours:1
    has "image example.invalid/ours:1" "$ETC/installed"
    hasnt "theirs" "$ETC/installed"
    uninstall_now --purge >"$H/out" 2>&1
    has "rmi example.invalid/ours:1" "$H/docker.log"
    hasnt "rmi example.invalid/theirs:1" "$H/docker.log"
    has "volume ls -q --filter label=kodus.cell=cell-unit" "$H/docker.log"
}

test_uninstall_purge_honours_a_custom_workdir() {
    new_host
    installed --workdir /srv/kodus-cell
    test -d "$H/root/srv/kodus-cell/work"
    uninstall_now --purge >/dev/null 2>&1
    [ ! -e "$H/root/srv/kodus-cell" ] || { echo "/srv/kodus-cell kept"; return 1; }
    [ ! -e "$ETC" ]
}

# Finding: uninstall --purge ran rm -rf on --workdir, whatever else it held:
# a --workdir /srv or /data took the customer's files with it.
test_uninstall_purge_keeps_a_workdir_the_cell_did_not_create() {
    new_host
    mkdir -p "$H/root/srv/data"
    printf 'theirs\n' >"$H/root/srv/data/customer.db"
    installed --workdir /srv/data
    test -d "$H/root/srv/data/work"
    uninstall_now --purge >"$H/out" 2>&1
    [ -f "$H/root/srv/data/customer.db" ] || { echo "the customer's file was removed"; cat "$H/out"; return 1; }
    [ ! -e "$H/root/srv/data/work" ] && [ ! -e "$H/root/srv/data/state" ] && [ ! -e "$H/root/srv/data/mirror-cache" ] ||
        { echo "the cell's directories were kept"; ls -la "$H/root/srv/data"; return 1; }
}

# Finding: with nothing allocatable (MemTotal at or below the reserve) the
# slice fell back to MemoryMax=4096M, above what the host has.
test_slice_memory_never_exceeds_the_host_and_nothing_left_refuses() {
    new_host
    meminfo 2048 1024
    if (installed && sed -n 's/^MemoryMax=\([0-9]*\)M$/\1/p' "$UNITS/kodus-cell.slice" >"$H/max") >"$H/out" 2>&1; then
        local max
        max=$(cat "$H/max")
        [ -n "$max" ] && [ "$max" -le 2048 ] || { echo "MemoryMax=${max}M on a 2048 MB host"; return 1; }
    else
        has "nothing on this host for the cell" "$H/out"
    fi
}

# Finding: drain_claims counted a /metrics poll that failed as zero claims and
# restarted; and a claim that arrived after the zero was not looked for again.
metrics_sequence() { # metrics_sequence V...: the agent's /metrics answers V in turn (fail: no answer), the last one after
    printf '%s\n' "$@" >"$H/metrics.seq"
    cat >"$H/bin/curl" <<'EOF'
#!/bin/sh
case "$*" in */metrics*) ;; *) exit 7 ;; esac
n=$(cat "$STUB_H/metrics.n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"$STUB_H/metrics.n"
v=$(sed -n "${n}p" "$STUB_H/metrics.seq"); [ -n "$v" ] || v=$(tail -n1 "$STUB_H/metrics.seq")
echo "poll $n $v" >>"$STUB_H/systemctl.log"
[ "$v" = fail ] && exit 7
printf 'cell_claims{state="held"} %s\n' "$v"
EOF
    chmod 755 "$H/bin/curl"
}
test_drain_counts_a_failed_poll_as_unknown_not_zero() {
    new_host
    installed
    : >"$H/systemctl.log"
    metrics_sequence 1 fail 0
    KODUS_CELL_TEST_DRAIN_POLL_S=0 upgraded --release r2 --drain-timeout 1 >"$H/out" 2>&1
    # The restart comes only after a poll that answered zero.
    sed -n '/restart kodus-cell.target/q;p' "$H/systemctl.log" | grep -x 'poll 3 0' >/dev/null ||
        { echo "restarted before a poll counted zero:"; cat "$H/systemctl.log"; return 1; }
}
test_drain_rechecks_right_before_the_restart() {
    new_host
    installed
    : >"$H/systemctl.log"
    metrics_sequence 0 1
    fails_with "1 claim(s) still live on this cell" child upgraded --release r2 --drain-timeout 0
    hasnt "restart kodus-cell.target" "$H/systemctl.log"
}

# A VM with no systemd whose units run under kodus hostinit (an agent37 host):
# its control socket stands for systemd; neither present is refused.
test_check_takes_kodus_hostinit_for_systemd() {
    new_host
    rmdir "$H/systemd-run"
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$H/hostinit.sock"
    export KODUS_CELL_HOSTINIT_SOCKET=$H/hostinit.sock
    load check
    MISSING=() WARNINGS=() OKS=()
    check_systemd
    printf '%s\n' ${MISSING[@]+"${MISSING[@]}"} >"$H/missing"
    hasnt "systemd is not running" "$H/missing"
    printf '%s\n' "${OKS[@]}" >"$H/oks"
    has "kodus hostinit" "$H/oks"
}

test_check_refuses_a_host_with_neither_systemd_nor_hostinit() {
    new_host
    rmdir "$H/systemd-run"
    export KODUS_CELL_HOSTINIT_SOCKET=$H/absent.sock
    load check
    MISSING=() WARNINGS=() OKS=()
    check_systemd
    printf '%s\n' ${MISSING[@]+"${MISSING[@]}"} >"$H/missing"
    has "systemd is not running" "$H/missing"
}

# --- runner ------------------------------------------------------------------
if [ "${1:-}" = --run ]; then
    # A test removes the host it made; a child step (child) leaves it.
    [ -n "${H:-}" ] || trap '[ -z "${H:-}" ] || rm -rf "$H"' EXIT
    "${@:2}"
    exit 0
fi
TESTS=("$@")
[ ${#TESTS[@]} -gt 0 ] || while IFS= read -r f; do TESTS+=("$f"); done < <(declare -F | awk '$3 ~ /^test_/ { print $3 }')
pass=0 fail=0 out=$(mktemp)
for f in "${TESTS[@]}"; do
    if bash "$SELF" --run "$f" >"$out" 2>&1; then
        pass=$((pass + 1)); printf 'ok    %s\n' "$f"
    else
        fail=$((fail + 1)); printf 'FAIL  %s\n' "$f"; sed 's/^/      /' "$out" | tail -25
    fi
done
rm -f "$out"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
