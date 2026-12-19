#!/usr/bin/env bash
# Tests the fleet host mode of scripts/runtime/cell-host.sh (a cell base: the
# cell installed, never enrolled, enrolling itself at first boot) on this
# machine, in a temporary directory: no root, no Docker, no systemd, no
# network. The script runs with KODUS_CELL_ROOT on the temporary directory,
# a stub systemctl, a stub docker and a stub cell.
#   - the fleet install's units and drop-ins are written, enabled and none is
#     started; no identity, certificate, cell id or token is written;
#   - the enroll unit's command line, ordering and condition; the cell's units
#     wait for it and assert the identity;
#   - the first boot: wait for the bootstrap file (bounded), register, finish;
#   - seal removes the identity, the local PKI, the token and /tmp files and
#     keeps the release; an enrolled host's enroll unit is a no-op;
#   - plain `install` is unchanged.
# The whole fleet install runs in scripts/runtime/test-cell-host.sh (Docker).
# Usage: scripts/runtime/test-cell-host-fleet.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CH="$HERE/cell-host.sh"
U="$HERE/../../runtime/cell/systemd"
TMP=$(mktemp -d)
# The KODUS_CELL_* hooks below hold only in test mode (lib.sh rt_hook).
export KODUS_RUNTIME_TEST_MODE=1
trap 'rm -rf "${TMP:?}"' EXIT

pass=0 fail=0
t() {
    local name=$1
    shift
    if "$@" >"$TMP/out" 2>&1; then
        pass=$((pass + 1)); printf 'ok    %s\n' "$name"
    else
        fail=$((fail + 1)); printf 'FAIL  %s\n' "$name"; sed 's/^/      /' "$TMP/out" | tail -20
    fi
}
has() { grep -qF -- "$1" "$2" || { echo "no \"$1\" in $2:"; cat "$2"; return 1; }; }
hasnt() { ! grep -qF -- "$1" "$2" || { echo "\"$1\" in $2:"; cat "$2"; return 1; }; }

BOOT=/tmp/kodus-enroll.json
# A host as `install --fleet-bootstrap` leaves it before the units: release r1
# installed, config written for a cell with no id and no hub.
new_host() {
    H="$TMP/host-$1"
    mkdir -p "$H/opt/kodus-cell/releases/r1-aaaaaaaaaaaa/bin" "$H/etc/kodus/cell" "$H/etc/systemd/system" "$H/bin" "$H/tmp"
    ln -sfn /opt/kodus-cell/releases/r1-aaaaaaaaaaaa "$H/opt/kodus-cell/current"
    printf '#!/bin/sh\nexit 0\n' >"$H/opt/kodus-cell/releases/r1-aaaaaaaaaaaa/bin/cell"
    chmod 755 "$H/opt/kodus-cell/releases/r1-aaaaaaaaaaaa/bin/cell"
    printf 'hubUrl: wss://not-enrolled.invalid/cells\ndriver: docker-gvisor\n' >"$H/etc/kodus/cell/cell.yaml"
    printf 'CELL_ID=\nKODUS_CELL_RELEASE=r1\nINJECTOR_ARGS=""\n' >"$H/etc/kodus/cell/cell.env"
    printf 'CELL_ID=\nWORKDIR=/var/lib/kodus-cell/work\n' >"$H/etc/kodus/cell-reaper.env"
    cp "$H/etc/kodus/cell/cell.env" "$H/opt/kodus-cell/releases/r1-aaaaaaaaaaaa/cell.env"
    # Docker lists runsc only after a `systemctl reload docker` (a mark the stub leaves), like a dockerd that has
    # read daemon.json again; KODUS_TEST_RUNSC_NEVER keeps it from ever listing it.
    printf '#!/bin/sh\necho "$*" >>"%s/systemctl.log"\n[ "$*" = "reload docker" ] && : >"%s/docker-reloaded"\nexit 0\n' "$H" "$H" >"$H/bin/systemctl"
    printf '#!/bin/sh\necho "$*" >>"%s/docker.log"\ncase "$*" in "info --format "*Runtimes*) [ -e "%s/docker-reloaded" ] && [ -z "${KODUS_TEST_RUNSC_NEVER:-}" ] && echo "runc runsc" || echo "runc" ;; esac\nexit 0\n' "$H" "$H" >"$H/bin/docker"
    chmod 755 "$H/bin/systemctl" "$H/bin/docker"
    : >"$H/systemctl.log"
    : >"$H/docker.log"
}
ch() { KODUS_CELL_ROOT=$H KODUS_CELL_SYSTEMCTL=$H/bin/systemctl KODUS_CELL_DOCKER=$H/bin/docker KODUS_CELL_WAIT_STEP=0.01 "$CH" "$@"; }
in_script() { # in_script CALL...: cell-host.sh's functions on the host H
    local call=("$@")
    (
        set --
        export KODUS_CELL_ROOT=$H KODUS_CELL_SYSTEMCTL=$H/bin/systemctl KODUS_CELL_DOCKER=$H/bin/docker
        # shellcheck source=cell-host.sh
        . "$CH"
        "${call[@]}"
    )
}
write_bootstrap() {
    printf '{"hubUrl":"https://hub.example.test:3410","hubCa":"-----BEGIN CERTIFICATE-----\\nMIIB\\n-----END CERTIFICATE-----\\n","token":"kcf_secret"}\n' >"$H$BOOT"
}
# What `cell register -bootstrap` leaves: an identity for cell-fleet-1 under a
# throwaway issuer, and the bootstrap file deleted.
register_stub() {
    local i="$H/etc/kodus/cell/identity"
    mkdir -p "$i"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/O=kodus-runtime/CN=hub issuer" -keyout "$TMP/issuer.key" -out "$i/issuer.pem" 2>/dev/null
    cp "$i/issuer.pem" "$i/ca.pem"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/O=kodus-runtime/OU=cell/CN=cell-fleet-1" -keyout "$i/key.pem" -out "$i/cert.pem" 2>/dev/null
    rm -f "$H$BOOT"
}

echo "== the units"
t "the enroll unit registers from the bootstrap file, writing the identity where plain register does" has "ExecStart=/opt/kodus-cell/current/bin/cell register -bootstrap @BOOTSTRAP@ -out /etc/kodus/cell/identity" "$U/kodus-cell-enroll.service"
t "it runs once, and is skipped on a host with an identity" sh -c 'grep -qx "Type=oneshot" "$0" && grep -qx "ConditionPathExists=!/etc/kodus/cell/identity/cert.pem" "$0"' "$U/kodus-cell-enroll.service"
t "it waits for the file first and finishes after the identity exists" sh -c 'grep -q "^ExecStartPre=/opt/kodus-cell/host/cell-host.sh fleet-wait --fleet-bootstrap @BOOTSTRAP@ --wait-timeout 300" "$0" && grep -qx "ExecStartPost=/opt/kodus-cell/host/cell-host.sh fleet-finish" "$0"' "$U/kodus-cell-enroll.service"
t "it runs before the injector, the egress and the cell" sh -c 'grep "^Before=" "$0" | grep -q "kodus-cell-injector.service kodus-cell-egress.service kodus-cell.service"' "$U/kodus-cell-enroll.service"
t "its timeout covers the wait, the hub and the finish" sh -c 'grep -qx "TimeoutStartSec=420" "$0"' "$U/kodus-cell-enroll.service"
t "the cell's units require and follow it, and assert the identity and the finished enrollment" sh -c 'grep -qx "Requires=kodus-cell-enroll.service" "$0" && grep -qx "After=kodus-cell-enroll.service" "$0" && grep -qx "AssertPathExists=/etc/kodus/cell/identity/cert.pem" "$0" && grep -qx "AssertPathExists=/etc/kodus/cell/fleet-ready" "$0"' "$U/fleet-enroll.conf"

echo "== the fleet install's pieces"
new_host units
t "the units are installed with the bootstrap path" in_script eval 'FLEET_BOOTSTRAP=/tmp/kodus-enroll.json; install_fleet_units'
t "the enroll unit names the file" has "register -bootstrap /tmp/kodus-enroll.json -out /etc/kodus/cell/identity" "$H/etc/systemd/system/kodus-cell-enroll.service"
t "no placeholder is left" hasnt "@BOOTSTRAP@" "$H/etc/systemd/system/kodus-cell-enroll.service"
t "the seal unit the cell starts on cell.seal is installed, runs seal as a oneshot, and is not enabled" sh -c 'grep -qx "Type=oneshot" "$0" && grep -qx "ExecStart=/opt/kodus-cell/host/cell-host.sh seal" "$0" && ! grep -q "^\[Install\]" "$0"' "$H/etc/systemd/system/kodus-cell-seal.service"
t "the seal unit is not part of the cell's target (the seal stops that target)" hasnt "kodus-cell-seal" "$H/systemctl.log"
t "a drop-in on each of injector, egress and cell" sh -c 'for u in kodus-cell-injector kodus-cell-egress kodus-cell; do test -s "$0/etc/systemd/system/$u.service.d/10-fleet-enroll.conf" || exit 1; done' "$H"
t "the host's copy of the script, its lib and the license lib are installed" sh -c 'test -x "$0/opt/kodus-cell/host/cell-host.sh" && test -x "$0/opt/kodus-cell/host/scripts/runtime/cell-host.sh" && test -x "$0/opt/kodus-cell/host/scripts/runtime/lib.sh" && test -x "$0/opt/kodus-cell/host/scripts/license-lib.sh"' "$H"
t "the host's copy runs on its own, with every file its lib sources (seal runs it at image time)" sh -c 'cp -R "$0/opt/kodus-cell/host" "$0/host-alone" && env -i PATH="$PATH" bash "$0/host-alone/cell-host.sh" --help >/dev/null' "$H"
t "the units are enabled for the next boot" in_script fleet_enable_units
t "enable names the enroll unit and the cell's units" has "enable kodus-cell-enroll.service kodus-cell.target kodus-cell-injector.service kodus-cell-egress.service kodus-cell.service" "$H/systemctl.log"
t "nothing is started or restarted" sh -c '! grep -qE "^(start|restart|enable --now)" "$0"' "$H/systemctl.log"
t "no identity, no cell id, no token" sh -c '[ ! -e "$0/etc/kodus/cell/identity" ] && [ ! -e "$0/etc/kodus/cell/local-ca.pem" ] && grep -qx "CELL_ID=" "$0/etc/kodus/cell/cell.env" && [ ! -e "$0/tmp/kodus-enroll.json" ]' "$H"

t "a gVisor cell's builds get the mirror's known artifacts (Prisma, MongoDB, Firebase emulators)" sh -c 'grep -q -- "-gvisor-mirror-artifacts http://mirror.cell.internal:8080/artifacts/" "$0"' "$CH"

echo "== the fleet install's refusals"
t "--bundle is refused" sh -c '! KODUS_CELL_ROOT="$1" "$0" install --fleet-bootstrap /tmp/kodus-enroll.json --bundle /x --dry-run >"$1/o" 2>&1; grep -q "no --bundle, --token-file" "$1/o"' "$CH" "$TMP"
t "--token-file is refused" sh -c '! KODUS_CELL_ROOT="$1" "$0" install --fleet-bootstrap /tmp/kodus-enroll.json --token-file /x --dry-run >"$1/o" 2>&1; grep -q "no --bundle, --token-file" "$1/o"' "$CH" "$TMP"
t "a relative bootstrap path is refused" sh -c '! KODUS_CELL_ROOT="$1" "$0" install --fleet-bootstrap enroll.json --dry-run >"$1/o" 2>&1; grep -q "an absolute path" "$1/o"' "$CH" "$TMP"
t "plain install still needs --bundle" sh -c '! KODUS_CELL_ROOT="$1" "$0" install --dry-run >"$1/o" 2>&1; grep -q "\-\-bundle is required" "$1/o"' "$CH" "$TMP"

echo "== first boot"
new_host boot
in_script eval 'FLEET_BOOTSTRAP=/tmp/kodus-enroll.json; install_fleet_units'
t "fleet-wait gives up after its timeout, saying what it waited for" sh -c '! KODUS_CELL_ROOT="$1" KODUS_CELL_WAIT_STEP=0.01 "$0" fleet-wait --fleet-bootstrap /tmp/kodus-enroll.json --wait-timeout 3 >"$1/o" 2>&1; grep -q "no bootstrap file at /tmp/kodus-enroll.json after 3s" "$1/o"' "$CH" "$H"
printf '{"hubUrl":"https://hub.exa' >"$H$BOOT"
(sleep 0.3; write_bootstrap) &
t "it waits for a file the provider is still writing" ch fleet-wait --fleet-bootstrap $BOOT --wait-timeout 60
wait
t "it keeps the hub's address as the cell dials it" sh -c '[ "$(cat "$0/etc/kodus/cell/fleet-hub-url")" = wss://hub.example.test:3410/cells ]' "$H"
t "it does not touch the bootstrap file (register deletes it)" test -s "$H$BOOT"
register_stub
t "fleet-finish writes the rest" ch fleet-finish
t "cell.yaml names the hub" has "hubUrl: wss://hub.example.test:3410/cells" "$H/etc/kodus/cell/cell.yaml"
t "cell.env, the reaper's env and the release's copy name the cell" sh -c 'cd "$0" && grep -qx CELL_ID=cell-fleet-1 etc/kodus/cell/cell.env && grep -qx CELL_ID=cell-fleet-1 etc/kodus/cell-reaper.env && grep -qx CELL_ID=cell-fleet-1 opt/kodus-cell/releases/r1-aaaaaaaaaaaa/cell.env' "$H"
t "the local PKI is made on this host, chained as install does" sh -c 'cd "$0/etc/kodus/cell" && openssl verify -CAfile local-ca.pem egress/cert.pem >/dev/null && test -s policy.key.pem && cmp egress/ca.pem identity/issuer.pem && openssl x509 -in observer-client-cert.pem -noout -subject | grep -q cell-fleet-1' "$H"
t "the cell's units may start: ready marker written" test -e "$H/etc/kodus/cell/fleet-ready"
t "the hub address file is gone" test ! -e "$H/etc/kodus/cell/fleet-hub-url"
t "the reaper timer is enabled and started without blocking" sh -c 'grep -qx "enable kodus-cell-reaper.timer" "$0" && grep -qx "start --no-block kodus-cell-reaper.timer" "$0"' "$H/systemctl.log"
t "fleet-finish without an identity is refused" sh -c 'new=$(mktemp -d); mkdir -p "$new/etc/kodus/cell"; ! KODUS_CELL_ROOT="$new" "$0" fleet-finish 2>&1 | grep -q "enrolled"' "$CH"
t "Docker without runsc is reloaded before the cell starts" sh -c 'grep -qx "reload docker" "$0"' "$H/systemctl.log"

echo "== a Docker that never lists runsc after its reload"
new_host norunsc
in_script eval 'FLEET_BOOTSTRAP=/tmp/kodus-enroll.json; install_fleet_units'
write_bootstrap
ch fleet-wait --fleet-bootstrap $BOOT >/dev/null
register_stub
t "fleet-finish is refused, saying Docker never listed runsc" sh -c '! KODUS_TEST_RUNSC_NEVER=1 KODUS_CELL_RUNSC_WAIT_S=0 KODUS_CELL_ROOT="$1" KODUS_CELL_SYSTEMCTL="$1/bin/systemctl" KODUS_CELL_DOCKER="$1/bin/docker" "$0" fleet-finish >"$1/o" 2>&1; grep -q "Docker did not list the runsc runtime 0 s after its reload" "$1/o"' "$CH" "$H"
t "and the cell's units may not start" test ! -e "$H/etc/kodus/cell/fleet-ready"

echo "== an enrolled host's enroll unit is a no-op"
# systemd evaluates ConditionPathExists=!X as "skip when X exists".
cond_skips() { # the unit's condition, evaluated on host $1's files
    local c
    c=$(sed -n 's/^ConditionPathExists=!//p' "$1/etc/systemd/system/kodus-cell-enroll.service")
    [ -n "$c" ] && [ -e "$1$c" ]
}
not() { ! "$@"; }
t "with an identity the condition skips the unit" cond_skips "$H"
new_host fresh
in_script eval 'FLEET_BOOTSTRAP=/tmp/kodus-enroll.json; install_fleet_units'
t "without one it runs" not cond_skips "$H"

echo "== seal"
new_host seal
in_script eval 'FLEET_BOOTSTRAP=/tmp/kodus-enroll.json; install_fleet_units'
write_bootstrap
ch fleet-wait --fleet-bootstrap $BOOT >/dev/null
register_stub
write_bootstrap
t "enrolled" ch fleet-finish
mkdir -p "$H/var/lib/kodus-cell/state/bakes" "$H/usr/local/bin/gvisor-bin"
: >"$H/usr/local/bin/runsc"
: >"$H/var/lib/kodus-cell/state/bakes/catalog"
printf 'x' >"$H/tmp/kodus-cell-scratch"
mkdir -p "$H/tmp/kodus-work"
printf 'x' >"$H/tmp/unrelated"
# What is on the host at the moment the cell stops: the hub sees it gone then,
# and the fleet snapshots the host right away (kodus-ai hub-host-sealer.ts).
printf '#!/bin/sh\necho "systemctl $*" >>"%s/order.log"\necho "$*" >>"%s/systemctl.log"\ncase "$*" in stop*kodus-cell.service*|stop*kodus-cell-egress.service*)\n  [ ! -e "%s/etc/kodus/cell/identity" ] || echo identity >>"%s/at-stop"\n  [ ! -e "%s%s" ] || echo token >>"%s/at-stop"\n  [ ! -e "%s/tmp/kodus-cell-scratch" ] || echo tmp >>"%s/at-stop"\n  ! grep -q "^CELL_ID=." "%s/etc/kodus/cell/cell.env" || echo cell-id >>"%s/at-stop"\n  ! grep -q "^hubUrl: https" "%s/etc/kodus/cell/cell.yaml" || echo hub-url >>"%s/at-stop" ;;\nesac\n' "$H" "$H" "$H" "$H" "$H" "$BOOT" "$H" "$H" "$H" "$H" "$H" "$H" "$H" >"$H/bin/systemctl"
printf '#!/bin/sh\necho "docker $*" >>"%s/order.log"\necho "$*" >>"%s/docker.log"\n' "$H" "$H" >"$H/bin/docker"
: >"$H/at-stop"
t "seal runs" ch seal
t "when the cell stops, no identity, token, /tmp file, cell id or hub is left (the snapshot can start)" test ! -s "$H/at-stop"
t "the cell's workload containers are removed before the cell stops" sh -c 'rm_at=$(grep -n "^docker ps -aq --filter label=kodus.cell=" "$0" | head -1 | cut -d: -f1); stop_at=$(grep -nE "^systemctl stop .*kodus-cell(-egress)?\.service" "$0" | head -1 | cut -d: -f1); [ -n "$rm_at" ] && [ -n "$stop_at" ] && [ "$rm_at" -lt "$stop_at" ]' "$H/order.log"
t "the cell stops last: nothing but the enforcers' cleanup follows it" sh -c 'stop_at=$(grep -nE "^systemctl stop .*kodus-cell\.service" "$0" | head -1 | cut -d: -f1); ! tail -n +"$((stop_at + 1))" "$0" | grep -vE "^docker (rm -f kodus-cell-egress kodus-cell-injector|network rm kodus-cell-enforcers)$" | grep -q .' "$H/order.log"
t "the identity is gone" test ! -e "$H/etc/kodus/cell/identity"
t "so are the cell-local CA, its keys and the policy key" sh -c 'cd "$0/etc/kodus/cell" && ! ls local-ca.* policy.* observer-client-* egress injector observer-server fleet-ready 2>/dev/null | grep -q .' "$H"
t "the token (bootstrap file) is gone" test ! -e "$H$BOOT"
t "what the cell wrote in /tmp is gone" sh -c '[ ! -e "$0/tmp/kodus-cell-scratch" ] && [ ! -e "$0/tmp/kodus-work" ]' "$H"
t "other files in /tmp stay" test -e "$H/tmp/unrelated"
t "no private key is left under /etc/kodus" sh -c '! grep -rl "PRIVATE KEY" "$0/etc/kodus" "$0/opt/kodus-cell" 2>/dev/null | grep -q .' "$H"
t "the cell id is gone from every copy of the settings" sh -c 'cd "$0" && grep -qx CELL_ID= etc/kodus/cell/cell.env && grep -qx CELL_ID= etc/kodus/cell-reaper.env && grep -qx CELL_ID= opt/kodus-cell/releases/r1-aaaaaaaaaaaa/cell.env && ! grep -rq cell-fleet-1 etc opt' "$H"
t "the hub is the placeholder again" has "hubUrl: wss://not-enrolled.invalid/cells" "$H/etc/kodus/cell/cell.yaml"
t "the release, its binary and the config stay" sh -c 'cd "$0" && test -x opt/kodus-cell/releases/r1-aaaaaaaaaaaa/bin/cell && [ "$(readlink opt/kodus-cell/current)" = /opt/kodus-cell/releases/r1-aaaaaaaaaaaa ] && test -s etc/kodus/cell/cell.yaml && test -x opt/kodus-cell/host/cell-host.sh' "$H"
t "gVisor and the work directory stay" sh -c 'cd "$0" && test -e usr/local/bin/runsc && test -d usr/local/bin/gvisor-bin && test -e var/lib/kodus-cell/state/bakes/catalog' "$H"
t "the cell is stopped and the reaper timer disabled" sh -c 'grep -q "^stop .*kodus-cell.target" "$0" && grep -qx "disable kodus-cell-reaper.timer" "$0"' "$H/systemctl.log"
t "the units stay, so the host enrolls at first boot" sh -c 'test -s "$0/etc/systemd/system/kodus-cell-enroll.service" && test -s "$0/etc/systemd/system/kodus-cell.service.d/10-fleet-enroll.conf"' "$H"
t "a sealed host's enroll unit runs" not cond_skips "$H"
t "seal twice is fine" ch seal
new_host plain
t "seal refuses a host not installed as a fleet host" sh -c '! KODUS_CELL_ROOT="$1" KODUS_CELL_SYSTEMCTL=true "$0" seal >"$1/o" 2>&1; grep -q "not installed with --fleet-bootstrap" "$1/o"' "$CH" "$H"

echo "== plain install and uninstall are unchanged"
t "the plain unit list has no enroll unit" sh -c '! grep "^UNIT_NAMES=" "$0" | grep -q enroll' "$CH"
t "plain install has no fleet branch for the bundle path" sh -c 'grep -q "^    register_cell$" "$0" && grep -q "^    start_units$" "$0"' "$CH"
t "the plain cell units are not touched by the drop-in files" sh -c '! grep -rq fleet "$0"/kodus-cell.service "$0"/kodus-cell-egress.service "$0"/kodus-cell-injector.service' "$U"
new_host uninstall
in_script eval 'FLEET_BOOTSTRAP=/tmp/kodus-enroll.json; install_fleet_units'
t "uninstall removes the enroll and seal units and the drop-ins" sh -c 'KODUS_CELL_ROOT="$0" KODUS_CELL_SYSTEMCTL="$0/bin/systemctl" KODUS_CELL_DOCKER="$0/bin/docker" "$1" uninstall >/dev/null && [ ! -e "$0/etc/systemd/system/kodus-cell-enroll.service" ] && [ ! -e "$0/etc/systemd/system/kodus-cell-seal.service" ] && [ ! -e "$0/etc/systemd/system/kodus-cell.service.d" ]' "$H" "$CH"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
