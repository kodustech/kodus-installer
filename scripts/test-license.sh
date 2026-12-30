#!/usr/bin/env bash
# scripts/test-license.sh: scripts/license-lib.sh against synthetic, unsigned
# license keys built here (header.payload.signature, base64url, no padding):
# Teams and Enterprise plans, other plans, expired, no exp, malformed, and the scan
# of a .env plus keys stored in the app. Runs the library under every POSIX
# shell found (sh, dash, bash, busybox sh) and checks no output holds a key.
#
# Usage: ./scripts/test-license.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/scripts/license-lib.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/kodus-license-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

NOW=1900000000 # 2030-03-17; KODUS_LICENSE_NOW pins the clock
b64url() { printf '%s' "$1" | openssl base64 -A | tr '+/' '-_' | tr -d '='; }
jwt() { printf '%s.%s.%s' "$(b64url '{"alg":"EdDSA","typ":"JWT"}')" "$(b64url "$1")" "c3ludGhldGljLW5vdC1zaWduZWQ"; }

K_RUNTIME=$(jwt '{"plan":"enterprise","seats":10,"features":["all"],"exp":2000000000}')
K_SPACED=$(jwt '{ "features" : [ ] , "exp" : 2000000000 , "plan" : "teams" }')
K_VARIANT=$(jwt '{"plan":"Enterprise_Managed","seats":10,"exp":2000000000}')
K_FREE=$(jwt '{"plan":"free_byok","seats":10,"features":["kody-runtime"],"exp":2000000000}')
K_TEAM=$(jwt '{"plan":"team","seats":5,"exp":2000000000}')
K_NOPLAN=$(jwt '{"seats":5,"features":["all"],"exp":2000000000}')
K_SIMILAR=$(jwt '{"plan":"teamster","exp":2000000000}')
K_EXPIRED=$(jwt '{"plan":"enterprise","seats":10,"exp":1800000000}')
K_NOEXP=$(jwt '{"plan":"enterprise"}')
K_ARRAY=$(jwt '["enterprise"]')
K_WRAPPED=$(printf '%s\n' "$K_RUNTIME" | fold -w 40)

shells=()
for s in sh dash bash "busybox sh"; do
    command -v "${s%% *}" >/dev/null 2>&1 && shells+=("$s")
done

pass=0 fail=0
expect() { # expect SHELL NAME STATE SENTENCE_PART KEY
    local sh=$1 name=$2 state=$3 part=$4 key=$5 out
    out=$(KEY="$key" KODUS_LICENSE_NOW=$NOW $sh -c '. "$1"; kodus_license_read "$KEY"; rc=$?; printf "%s|%s|" "$KODUS_LICENSE_STATE" "$rc"; kodus_license_describe' _ "$LIB" 2>&1)
    local want_rc=1
    [ "$state" = granted ] && want_rc=0
    if [ "${out%%|*}" = "$state" ] && case "$out" in "$state|$want_rc|"*"$part"*) true ;; *) false ;; esac &&
        { [ ${#key} -lt 20 ] || ! grep -qF -- "$key" <<<"$out"; }; then
        pass=$((pass + 1)); echo "ok   [$sh] $name"
    else
        fail=$((fail + 1)); echo "FAIL [$sh] $name: got '$out', want '$state|$want_rc|...$part...'"
    fi
}

for sh in "${shells[@]}"; do
    expect "$sh" "enterprise plan: runs it, with plan and expiry" granted "plan enterprise, expires 2033-05-18" "$K_RUNTIME"
    expect "$sh" "teams plan, spaces in the JSON: runs it" granted "plan teams" "$K_SPACED"
    expect "$sh" "a plan variant, any case: runs it" granted "plan Enterprise_Managed" "$K_VARIANT"
    expect "$sh" "a key wrapped over lines (copy-paste): runs it" granted "Kody Runtime" "$K_WRAPPED"
    expect "$sh" "free plan, whatever its features: does not" not_granted "plan free_byok; it needs Teams or Enterprise" "$K_FREE"
    expect "$sh" "a plan that only starts like a tier: does not" not_granted "plan team;" "$K_TEAM"
    expect "$sh" "teamster is not teams: does not" not_granted "plan teamster" "$K_SIMILAR"
    expect "$sh" "no plan claim: does not" not_granted "plan none" "$K_NOPLAN"
    expect "$sh" "expired enterprise key: expired" expired "expired on 2027-01-15" "$K_EXPIRED"
    expect "$sh" "no exp (the API reads it as no expiry): granted" granted "no expiry date" "$K_NOEXP"
    expect "$sh" "empty: absent" absent "is not set" ""
    expect "$sh" "malformed: one part" malformed "cannot be read" "not-a-jwt"
    expect "$sh" "malformed: four parts" malformed "cannot be read" "$K_RUNTIME.x"
    expect "$sh" "malformed: payload not base64url" malformed "cannot be read" "a.b*c.d"
    expect "$sh" "malformed: payload is not JSON" malformed "cannot be read" "a.$(b64url 'enterprise').c"
    expect "$sh" "malformed: payload is a JSON array" malformed "cannot be read" "$K_ARRAY"
done

# The scan: .env (quoted, as install.sh writes values) plus keys stored in the app.
printf 'IMAGE_TAG=2.5.0\nKODUS_LICENSE_KEY="%s"\n' "$K_FREE" >"$WORK/.env"
DB="11111111-1111-1111-1111-111111111111|$K_EXPIRED
22222222-2222-2222-2222-222222222222|$K_RUNTIME"
scan() { KODUS_LICENSE_NOW=$NOW bash -c '. "$1"; kodus_license_scan "$2" "$3"' _ "$LIB" "$@"; }
t() { # t NAME CMD...
    local name=$1; shift
    if "$@"; then pass=$((pass + 1)); echo "ok   $name"; else fail=$((fail + 1)); echo "FAIL $name"; fi
}
out=$(scan "$WORK/.env" "$DB"); rc=$?
t "scan: a key in the app grants it while .env's does not (rc 0)" test "$rc" = 0
t "scan: one line per key, each naming where it is" test "$(printf '%s\n' "$out" | grep -c '^[a-z_]*|')" = 3
t "scan: .env line says not granted" grep -qx 'not_granted|KODUS_LICENSE_KEY in .env|does not run.*' <<<"$out"
t "scan: the org's expired key is named" grep -q '^expired|key stored in the app for organization 11111111-' <<<"$out"
t "scan: no line holds a key" sh -c '! printf "%s" "$1" | grep -qF -e "$2" -e "$3" -e "$4"' _ "$out" "$K_FREE" "$K_RUNTIME" "$K_EXPIRED"
out=$(scan "$WORK/.env" ""); rc=$?
t "scan: .env with a free key alone refuses (rc 1)" test "$rc" = 1
out=$(scan "$WORK/missing.env" ""); rc=$?
t "scan: no .env and no stored key: nothing printed, rc 1" test "$rc" = 1 -a -z "$out"
printf 'export KODUS_LICENSE_KEY=%s\n' "$K_RUNTIME" >"$WORK/.env"
out=$(scan "$WORK/.env" ""); rc=$?
t "scan: export KEY=value form, unquoted" test "$rc" = 0

echo
echo "$pass passed, $fail failed (shells: ${shells[*]})"
[ "$fail" -eq 0 ]
