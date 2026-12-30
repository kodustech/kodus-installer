#!/usr/bin/env bash
# shellcheck disable=SC2016 # single-quoted scripts run in sh -c
# Tests the Runtime's compose layer without starting anything, in a throwaway
# copy of this checkout with a synthetic .env (from .env.example) and
# synthetic image digests. Never touches this checkout's .env or runtime/state.
#   1. `docker compose config -q` passes for the product alone, the analytics
#      profile, and the Runtime with each cell profile (and with analytics);
#   2. the merged config gives the API and the worker the Runtime env after
#      .env, the hub its mTLS files, the worker its client certificate only;
#   3. no generated secret appears in a tracked file;
#   4. install.sh refuses an unpublished image, a floating release and an
#      unknown profile, each with its reason;
#   5. install.sh, upgrade.sh and compose.sh up refuse without a license key
#      that runs Kody Runtime (synthetic unsigned keys built here), before
#      anything is generated, and --skip-license-check goes on;
#   6. a reinstall after uninstall.sh reads the parked compose.env, an external
#      RabbitMQ stops install.sh before anything starts, and upgrade.sh refuses
#      a release no cell fits before stopping the worker.
# Usage: scripts/runtime/test-runtime-compose.sh
set -euo pipefail
# The installer honours its test hooks (KODUS_RUNTIME_*) only in test mode.
export KODUS_RUNTIME_TEST_MODE=1
SRC="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
(cd "$SRC" && git ls-files -co --exclude-standard -z | grep -zv '^runtime/state/' | xargs -0 tar -cf - --) | tar -C "$TMP" -xf -
cd "$TMP"
cp .env.example .env
sed -i.bak -e 's/^IMAGE_TAG=.*//' -e '/^KODUS_LICENSE_KEY=/d' .env && rm -f .env.bak
# Synthetic, unsigned license keys (the installer decodes, the API verifies).
b64url() { printf '%s' "$1" | openssl base64 -A | tr '+/' '-_' | tr -d '='; }
jwt() { printf '%s.%s.c2ln' "$(b64url '{"alg":"EdDSA"}')" "$(b64url "$1")"; }
KEY_RUNTIME=$(jwt '{"plan":"enterprise","seats":5,"exp":4102444800}')
KEY_FREE=$(jwt '{"plan":"free_byok","seats":5,"features":["all"],"exp":4102444800}')
KEY_EXPIRED=$(jwt '{"plan":"enterprise","seats":5,"exp":946684800}')
set_key() { sed -i.bak '/^KODUS_LICENSE_KEY=/d' .env && rm -f .env.bak && { [ -z "$1" ] || printf 'KODUS_LICENSE_KEY="%s"\n' "$1" >>.env; }; }
set_key "$KEY_RUNTIME"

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

d() { printf 'example.invalid/kodus-runtime-%s@sha256:%064d' "$1" 0; }
export KODUS_RUNTIME_HUB_IMAGE KODUS_RUNTIME_WORKER_IMAGE
KODUS_RUNTIME_HUB_IMAGE=$(d hub)
KODUS_RUNTIME_WORKER_IMAGE=$(d worker)

base=(docker compose --env-file .env -f docker-compose.yml)
t "product alone: config -q" "${base[@]}" config -q
t "product, analytics profile: config -q" "${base[@]}" --profile analytics config -q

p=docker-gvisor
{
    t "install.sh --check --cell-profile $p" ./scripts/runtime/install.sh --check --release unreleased \
        --hub-host runtime.example.internal --openbao-host 10.20.30.40 --evidence-url https://runtime-evidence.example.internal
    t "runtime ($p): config -q" ./scripts/runtime/compose.sh config -q
    t "runtime ($p) + analytics: config -q" ./scripts/runtime/compose.sh --profile analytics config -q
    t "runtime ($p): compose.env names the profile" grep -qx "KODUS_RUNTIME_CELL_PROFILE=$p" runtime/state/compose.env
}

./scripts/runtime/compose.sh config --format json >"$TMP/config.json"
j() { jq -e "$1" "$TMP/config.json" >/dev/null; }
t "api: keeps .env and adds the Runtime env" j '.services.api.environment.API_PG_DB_HOST == "db_kodus_postgres" and .services.api.environment.RUNTIME_ENABLED == "true"'
t "api: Runtime env present" j '.services.api.environment.RUNTIME_SANDBOX_URL == "http://runtime-worker:3430" and .services.api.environment.RUNTIME_OPENBAO_ADDR == "https://runtime-openbao:8200"'
t "api: OpenBao AppRole files mounted read-only" j '[.services.api.volumes[] | select(.target | startswith("/runtime/openbao/")) | .read_only] | length == 3 and all'
t "worker: Runtime env present, no OpenBao" j '.services.worker.environment.RUNTIME_ENABLED == "true" and (.services.worker.environment | has("RUNTIME_OPENBAO_ADDR") | not)'
t "SANDBOX_PROVIDER left to .env by default" j '.services.api.environment.SANDBOX_PROVIDER == "local"'
t "hub: production mTLS settings" j '.services["runtime-hub"].environment | .RUNTIME_TLS_WORKER_CA and .RUNTIME_WORKER_ALLOWED_CNS == "runtime-worker" and (has("RUNTIME_DEV_ALLOW_INSECURE_CELLS") | not)'
t "worker: a fixed DBOS executor id and a release version (the production image refuses to start without them)" j '.services["runtime-worker"].environment | (.RUNTIME_EXECUTOR_ID | test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$") and . != "local") and (.RUNTIME_RELEASE_VERSION | length > 0)'
t "worker: no CA key mounted" j '[.services["runtime-worker"].volumes[] | select(.target == "/runtime/pki/ca.key")] | length == 0'
t "hub, worker, openbao: images by digest" j '[.services["runtime-hub","runtime-worker","runtime-openbao"].image | test("@sha256:[0-9a-f]{64}$")] | all'
# Finding: the control plane ran without memory or CPU limits on the Kodus
# host: a leak in one of them could take the product down with it.
t "hub, worker, openbao, init: memory and CPU limits" j '[.services["runtime-hub","runtime-worker","runtime-openbao","runtime-init"] | (.mem_limit != null and .cpus != null)] | all'
t "  ... overridable from .env or the environment" sh -c 'RUNTIME_HUB_MEM_LIMIT=3g RUNTIME_WORKER_CPUS=3 ./scripts/runtime/compose.sh config --format json | jq -e ".services[\"runtime-hub\"].mem_limit | tostring | . == \"3221225472\"" >/dev/null && RUNTIME_WORKER_CPUS=3 ./scripts/runtime/compose.sh config --format json | jq -e ".services[\"runtime-worker\"].cpus == 3" >/dev/null'
t "openbao: IPC_LOCK, bound to loopback by default" j '(.services["runtime-openbao"].cap_add | index("IPC_LOCK")) and .services["runtime-openbao"].ports[0].host_ip == "127.0.0.1"'

./scripts/runtime/generate.sh --sandbox-provider runtime >/dev/null
./scripts/runtime/compose.sh config --format json >"$TMP/config2.json"
t "--sandbox-provider runtime overrides .env" jq -e '.services.api.environment.SANDBOX_PROVIDER == "runtime" and .services.worker.environment.SANDBOX_PROVIDER == "runtime"' "$TMP/config2.json"

# Compose loads docker-compose.override.yml only without -f: an operator's pin of
# the API image (a product build that carries the Runtime) must still hold.
printf 'services:\n  api:\n    image: example.invalid/kodus-api-pin:test\n' >docker-compose.override.yml
./scripts/runtime/compose.sh config --format json >"$TMP/config3.json"
t "docker-compose.override.yml pins the API image in the Runtime layering" jq -e '.services.api.image == "example.invalid/kodus-api-pin:test" and .services.api.environment.RUNTIME_ENABLED == "true"' "$TMP/config3.json"
rm -f docker-compose.override.yml
./scripts/runtime/compose.sh config --format json | jq -e '.services.api.image != "example.invalid/kodus-api-pin:test"' >/dev/null || { echo "FAIL override leaked"; exit 1; }

no_secret_tracked() {
    local v
    while IFS='=' read -r _ v; do
        [ -n "$v" ] || continue
        if (cd "$SRC" && git ls-files -co --exclude-standard | grep -v '^runtime/state/' | xargs grep -lF -- "$v" 2>/dev/null); then
            echo "a generated value is in a tracked file"
            return 1
        fi
    done <runtime/state/secrets.env
}
t "no generated secret in a tracked file" no_secret_tracked
t "state files are 0600, the ones a container mounts 0640" sh -c '! find runtime/state -type f ! -perm 600 ! -perm 640 | grep -q .'
t "unseal key is 32 bytes" sh -c '[ "$(wc -c <runtime/state/openbao/server/unseal.key | tr -d " ")" = 32 ]'
before=$(openssl dgst -sha256 -r runtime/state/openbao/server/unseal.key runtime/state/secrets.env runtime/state/pki/ca.key)
./scripts/runtime/generate.sh >/dev/null
after=$(openssl dgst -sha256 -r runtime/state/openbao/server/unseal.key runtime/state/secrets.env runtime/state/pki/ca.key)
t "re-running generate keeps the unseal key, secrets and CA" test "$before" = "$after"
# After OpenBao's first start the admin secret id moves offline; a re-run must
# not make one OpenBao never registered.
mv runtime/state/openbao/server/admin-secret-id "$TMP/admin-secret-id.offline"
./scripts/runtime/generate.sh >"$TMP/gen.log" 2>&1
t "re-running generate after the admin secret id went offline makes no new one" sh -c '
    [ ! -e runtime/state/openbao/server/admin-secret-id ] && [ -s runtime/state/openbao/server/admin-role-id ] && ! grep -q admin-secret-id "$1"' _ "$TMP/gen.log"
mv "$TMP/admin-secret-id.offline" runtime/state/openbao/server/admin-secret-id
./scripts/runtime/generate.sh --hub-proxy-protocol-from 10.0.0.0/8,192.0.2.7 >/dev/null
t "--hub-proxy-protocol-from reaches the hub, kept across runs" sh -c '
    ./scripts/runtime/generate.sh >/dev/null && grep -qx "RUNTIME_HUB_PROXY_PROTOCOL_FROM=10.0.0.0/8,192.0.2.7" runtime/state/hub.env'
t "  ... refuses what is not an address or a CIDR" sh -c '! ./scripts/runtime/generate.sh --hub-proxy-protocol-from "10.0.0.1 evil" >/dev/null 2>&1'
t "  ... none clears it" sh -c './scripts/runtime/generate.sh --hub-proxy-protocol-from none >/dev/null && grep -qx "RUNTIME_HUB_PROXY_PROTOCOL_FROM=" runtime/state/hub.env'
t "hub certificate names the hub host" sh -c 'openssl x509 -in runtime/state/pki/hub.pem -noout -ext subjectAltName | grep -q "DNS:runtime.example.internal"'
t "hub certificate chains to the Runtime CA" openssl verify -CAfile runtime/state/pki/ca.pem runtime/state/pki/hub.pem
t "OpenBao certificate names the cell-facing address" sh -c 'openssl x509 -in runtime/state/openbao/tls.pem -noout -ext subjectAltName | grep -q "IP Address:10.20.30.40"'
t "worker certificate is from the worker CA, not the cells' CA" sh -c 'openssl verify -CAfile runtime/state/pki/worker-ca.pem runtime/state/pki/worker.pem && ! openssl verify -CAfile runtime/state/pki/ca.pem runtime/state/pki/worker.pem'
t "cell-host bundle holds no CA key" sh -c '! grep -rl "PRIVATE KEY" runtime/state/cell-host'

unset KODUS_RUNTIME_HUB_IMAGE
t "install.sh refuses an unpublished hub image" fails_with "the 'hub' image of release 'unreleased' is not published" \
    ./scripts/runtime/install.sh --check --release unreleased
KODUS_RUNTIME_HUB_IMAGE=$(d hub)
t "install.sh refuses a floating release" fails_with "pin the product release" \
    env -u KODUS_RUNTIME_RELEASE ./scripts/runtime/install.sh --check --release latest
t "install.sh refuses a release with no row" fails_with "is not in compatibility.tsv" \
    ./scripts/runtime/install.sh --check --release 2.2.10

# Licensing: every refusal happens before generate.sh writes anything.
export KODUS_RUNTIME_HUB_IMAGE
lic() { ./scripts/runtime/install.sh --check --release unreleased --hub-host runtime.example.internal --evidence-url https://runtime-evidence.example.internal "$@"; }
mv runtime/state "$TMP/state.licensed"
set_key ""
t "install.sh refuses without a license key" fails_with "No license key: KODUS_LICENSE_KEY is not set" lic
t "  ... and generated nothing" test ! -e runtime/state/secrets.env
set_key "$KEY_FREE"
t "install.sh refuses a free key" fails_with 'does not run Kody Runtime (plan free_byok' lic
set_key "$KEY_EXPIRED"
t "install.sh refuses an expired key" fails_with "expired on 2000-01-01" lic
set_key "not.a-license"
t "install.sh refuses a malformed key" fails_with "cannot be read" lic
t "the refusal names what to do" fails_with "Get a Teams or Enterprise license key" lic
t "the refusal never prints the key" sh -c '! ./scripts/runtime/install.sh --check --release unreleased 2>&1 | grep -qF "not.a-license"'
t "install.sh --skip-license-check goes on" lic --skip-license-check
rm -rf runtime/state && mv "$TMP/state.licensed" runtime/state
t "compose.sh up refuses without a Teams or Enterprise key" fails_with "not licensed for Kody Runtime" ./scripts/runtime/compose.sh up -d --no-start
t "compose.sh config is not gated" ./scripts/runtime/compose.sh config -q
printf synthetic-admin-secret-id >"$TMP/admin-secret-id"
t "upgrade.sh refuses before stopping anything" fails_with "not licensed for Kody Runtime" ./scripts/runtime/upgrade.sh --release unreleased --no-backup --openbao-admin-secret-id "$TMP/admin-secret-id"
set_key "$KEY_RUNTIME"
t "a granting key: install.sh names it, never prints it" sh -c 'out=$(./scripts/runtime/install.sh --check --release unreleased 2>&1) && printf "%s" "$out" | grep -q "License: KODUS_LICENSE_KEY in .env runs Kody Runtime (plan enterprise, expires 2100-01-01)" && ! printf "%s" "$out" | grep -qF "$1"' _ "$KEY_RUNTIME"

# Uninstall parks compose.env (scripts/install.sh re-applies the Runtime env
# while it exists); the next install takes its profile and release from it.
cp runtime/state/compose.env "$TMP/compose.env.keep"
mv runtime/state/compose.env runtime/state/compose.env.uninstalled
t "install.sh after uninstall: profile and release from the parked compose.env" ./scripts/runtime/install.sh --check
t "  ... and the parked file is gone" test ! -e runtime/state/compose.env.uninstalled
cp "$TMP/compose.env.keep" runtime/state/compose.env

# An external RabbitMQ: the install stops before starting anything until the
# operator says kodus_runtime exists there.
cp .env "$TMP/env.keep"
sed -i.bak 's/^USE_LOCAL_RABBITMQ=.*/USE_LOCAL_RABBITMQ=false/' .env && rm -f .env.bak
grep -q '^USE_LOCAL_RABBITMQ=false' .env || echo 'USE_LOCAL_RABBITMQ=false' >>.env
t "external RabbitMQ: install.sh stops before starting anything" fails_with "re-run with --external-rabbitmq-ready. Nothing was started." \
    ./scripts/runtime/install.sh --release unreleased
cp "$TMP/env.keep" .env

# A release whose hub no cell release fits: refused before the worker stops.
printf 'unreleased\t1\tunreleased\t1\tgvisor\tnote\n9.9.9\t2\tunreleased\t1\tgvisor\tnote\n' >"$TMP/compat.tsv"
t "upgrade.sh refuses a release no cell fits, before stopping anything" fails_with "no cell release in runtime/compatibility.tsv speaks the protocol of the hub of 9.9.9" \
    env KODUS_RUNTIME_COMPAT_FILE="$TMP/compat.tsv" ./scripts/runtime/upgrade.sh --release 9.9.9 --no-backup --openbao-admin-secret-id "$TMP/admin-secret-id"

# Finding: install.sh (and upgrade.sh through it) recreated the product's API
# and worker on every run, cutting Kodus off for its users on a re-run that
# changed nothing. A docker that logs what it is asked stands in here.
mkdir -p "$TMP/stub"
cat >"$TMP/stub/docker" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB_LOG"
case "$*" in
    "compose version"*) echo "Docker Compose version v2.30.0" ;;
    *" config api worker") cat "$STUB_PRODUCT_CONFIG" ;;
    *"rabbitmqctl -q list_users"*) echo kodus_runtime ;;
esac
exit 0
STUB
chmod 755 "$TMP/stub/docker"
printf 'services:\n  api:\n    environment:\n      RUNTIME_ENABLED: "true"\n' >"$TMP/product-config"
stub_install() { # stub_install LOG: install.sh against the stub docker; LOG.out its output
    : >"$1"
    PATH="$TMP/stub:$PATH" STUB_LOG="$1" STUB_PRODUCT_CONFIG="$TMP/product-config" \
        ./scripts/runtime/install.sh --release unreleased >"$1.out" 2>&1 || { cat "$1.out"; return 1; }
}
recreated_and_warned() { # recreated_and_warned LOG
    grep -q -- "up -d --force-recreate api worker" "$1" && grep -q "the API and the worker restart" "$1.out" ||
        { cat "$1" "$1.out"; return 1; }
}
not_recreated() { # not_recreated LOG
    ! grep -q -- "--force-recreate" "$1" && grep -q -- "up -d --no-recreate api worker" "$1" && grep -q "not restarted" "$1.out" ||
        { cat "$1" "$1.out"; return 1; }
}
rm -f runtime/state/product.sha256
t "install.sh, first run: runs" stub_install "$TMP/run1.log"
t "  ... recreates the API and the worker, and says so first" recreated_and_warned "$TMP/run1.log"
t "install.sh re-run, nothing changed: runs" stub_install "$TMP/run2.log"
t "  ... the API and the worker are not recreated" not_recreated "$TMP/run2.log"
printf '      RUNTIME_NEW_SETTING: "1"\n' >>"$TMP/product-config"
t "install.sh re-run, their configuration changed: runs" stub_install "$TMP/run3.log"
t "  ... recreated" recreated_and_warned "$TMP/run3.log"
: >"$TMP/un.log"
PATH="$TMP/stub:$PATH" STUB_LOG="$TMP/un.log" ./scripts/runtime/uninstall.sh >"$TMP/un.log.out" 2>&1 || true
t "uninstall.sh says the API and the worker restart before restarting them" grep -q "the API and the worker restart" "$TMP/un.log.out"
t "  ... and the next install recreates them" test ! -e runtime/state/product.sha256
[ -e runtime/state/compose.env ] || mv runtime/state/compose.env.uninstalled runtime/state/compose.env

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
