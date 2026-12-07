#!/usr/bin/env bash
# shellcheck disable=SC2016 # single-quoted scripts run in bash -c
# Security regression tests of the Runtime installer, one per threat. Runs
# without root and starts nothing: static checks on the generated files,
# `docker compose config`, stubs. Works in a throwaway copy of this checkout
# with a synthetic .env (from .env.example) and synthetic image digests; never
# reads this checkout's .env or runtime/state.
# Usage: scripts/runtime/test-security.sh
set -euo pipefail
SRC="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'chmod -R u+rwX "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
mkdir "$TMP/co"
(cd "$SRC" && git ls-files -co --exclude-standard -z | grep -zv '^runtime/state/' | xargs -0 tar -cf - --) | tar -C "$TMP/co" -xf -
cd "$TMP/co"
cp .env.example .env
sed -i.bak -e 's/^IMAGE_TAG=.*//' -e '/^KODUS_LICENSE_KEY=/d' .env && rm -f .env.bak
b64url() { printf '%s' "$1" | openssl base64 -A | tr '+/' '-_' | tr -d '='; }
printf 'KODUS_LICENSE_KEY="%s.%s.c2ln"\n' "$(b64url '{"alg":"EdDSA"}')" "$(b64url '{"plan":"enterprise","seats":5,"exp":4102444800}')" >>.env
unset KODUS_RUNTIME_TEST_MODE

pass=0 fail=0
t() { # t NAME CMD...: one assertion
    local name=$1
    shift
    if "$@" >"$TMP/out" 2>&1; then
        pass=$((pass + 1))
        printf 'ok    %s\n' "$name"
    else
        fail=$((fail + 1))
        printf 'FAIL  %s\n' "$name"
        sed 's/^/      /' "$TMP/out" | tail -15
    fi
}
fails_with() { # fails_with TEXT CMD...: the command fails and says TEXT
    local text=$1 out
    shift
    if out=$("$@" 2>&1); then
        echo "succeeded, expected a failure naming: $text"
        return 1
    fi
    printf '%s\n' "$out" | grep -F -- "$text" >/dev/null || { printf 'failed without "%s":\n%s\n' "$text" "$out"; return 1; }
}
says() { # says TEXT CMD...: the command's output (stdout and stderr) holds TEXT
    local text=$1 out
    shift
    out=$("$@" 2>&1) || true
    printf '%s\n' "$out" | grep -F -- "$text" >/dev/null || { printf 'no "%s" in:\n%s\n' "$text" "$out"; return 1; }
}
tm() { KODUS_RUNTIME_TEST_MODE=1 "$@"; } # a test-mode run
d() { printf 'example.invalid/kodus-runtime-%s@sha256:%064d' "$1" 0; }
HUB_IMG=$(d hub) WORKER_IMG=$(d worker)
install_check() { # a test-mode install --check: generates runtime/state, starts nothing
    tm env KODUS_RUNTIME_SKIP_CHOWN=1 KODUS_RUNTIME_HUB_IMAGE="$HUB_IMG" KODUS_RUNTIME_WORKER_IMAGE="$WORKER_IMG" \
        ./scripts/runtime/install.sh --check --release unreleased "$@"
}

# --- test hooks only in test mode (a stray export or sudo -E) ----------------
lib_var() { # lib_var VAR: RT_<VAR> after sourcing lib.sh
    bash -c '. scripts/runtime/lib.sh && printf "%s" "${!1}"' _ "$1"
}
t "threat: a stray KODUS_RUNTIME_STATE moves a root install's state" \
    test "$(KODUS_RUNTIME_STATE=/tmp/evil lib_var RT_STATE 2>/dev/null)" = "$PWD/runtime/state"
t "  ... and says the hook is ignored" says "KODUS_RUNTIME_STATE is a test hook, ignored without KODUS_RUNTIME_TEST_MODE=1" \
    env KODUS_RUNTIME_STATE=/tmp/evil bash -c '. scripts/runtime/lib.sh'
t "threat: a stray KODUS_RUNTIME_IMAGES_LOCK swaps the image pins" \
    test "$(KODUS_RUNTIME_IMAGES_LOCK=/tmp/evil.lock lib_var RT_LOCK 2>/dev/null)" = "$PWD/runtime/images.lock"
t "threat: a stray KODUS_RUNTIME_GVISOR_PINS swaps gVisor's checksums" \
    test "$(KODUS_RUNTIME_GVISOR_PINS=/tmp/evil.tsv lib_var RT_GVISOR 2>/dev/null)" = "$PWD/runtime/gvisor.tsv"
t "threat: a stray KODUS_RUNTIME_COMPAT_FILE swaps the compatibility table" \
    test "$(KODUS_RUNTIME_COMPAT_FILE=/tmp/evil.tsv lib_var RT_COMPAT 2>/dev/null)" = "$PWD/runtime/compatibility.tsv"
t "threat: a stray KODUS_RUNTIME_HUB_IMAGE runs an unpinned hub" fails_with "the 'hub' image of release 'unreleased' is not published" \
    env KODUS_RUNTIME_HUB_IMAGE=evil.invalid/hub:latest bash -c '. scripts/runtime/lib.sh && rt_image unreleased hub'
t "  ... test mode still honours the hooks" sh -c '[ "$(KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_STATE=/tmp/x bash -c ". scripts/runtime/lib.sh && printf %s \"\$RT_STATE\"")" = /tmp/x ] &&
    [ "$(KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_HUB_IMAGE=local/hub:dev bash -c ". scripts/runtime/lib.sh && rt_image unreleased hub")" = local/hub:dev ]'
cat >"$TMP/stub-docker" <<EOF
#!/bin/sh
: >"$TMP/stub-docker-ran"
exit 1
EOF
chmod 755 "$TMP/stub-docker"
t "threat: a stray KODUS_CELL_DOCKER runs another binary as root" sh -c '
    out=$(KODUS_CELL_DOCKER="$1/stub-docker" KODUS_CELL_ROOT="$1/prefix" ./scripts/runtime/cell-host.sh check 2>&1 || true)
    printf "%s" "$out" | grep -F "KODUS_CELL_DOCKER is a test hook, ignored" >/dev/null &&
    printf "%s" "$out" | grep -F "KODUS_CELL_ROOT is a test hook, ignored" >/dev/null && [ ! -e "$1/stub-docker-ran" ]' _ "$TMP"
t "threat: cell-host.sh reads its hooks without going through the test-mode gate" sh -c '
    ! grep -nE "\\$\\{KODUS_CELL_(ROOT|DOCKER|SYSTEMCTL|CGROUP_ROOT|SYSTEMD_RUN):" scripts/runtime/cell-host.sh'
t "threat: the docs tell operators to pass their whole environment to root (sudo -E)" sh -c '! grep -nE "^[[:space:]]*sudo -E " docs/runtime.md'

install_check --hub-host runtime.example.internal --evidence-url https://runtime-evidence.example.internal >"$TMP/install.log" 2>&1 ||
    { cat "$TMP/install.log"; echo "FAIL install.sh --check"; exit 1; }
t "threat: a KODUS_RUNTIME_HUB_IMAGE in the caller's env overrides the pinned hub in compose" sh -c '
    KODUS_RUNTIME_HUB_IMAGE=evil.invalid/hub:latest ./scripts/runtime/compose.sh config --format json 2>/dev/null |
        jq -e --arg h "$1" ".services[\"runtime-hub\"].image == \$h" >/dev/null' _ "$HUB_IMG"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
