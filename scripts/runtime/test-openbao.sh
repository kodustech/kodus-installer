#!/usr/bin/env bash
# shellcheck disable=SC2016 # single-quoted scripts run in sh -c and in the OpenBao container
# Runs the Runtime's data side for real, isolated from anything else on this
# Docker (its own project, networks, container names and volume; no published
# port), in a throwaway copy of this checkout with a synthetic .env:
#   - runtime-init creates the Runtime's and OpenBao's roles and databases on
#     the bundled Postgres, twice (idempotent); the read grants wait for the
#     tables and then give each reader exactly its columns;
#   - OpenBao starts from the generated files: Postgres storage, static
#     unseal, self-init (KV v2, policies, the api, hub and admin AppRoles, the
#     runtime-claim token role), no root token;
#   - the API's AppRole writes a secret and cannot read it back; the hub's
#     reads no secret but mints a claim token (as the hub does per claim:
#     kodus-ai apps/runtime/src/hub/claims/claim-secret-tokens.ts) that reads
#     that org's secrets, not another org's, and writes nothing;
#   - the admin AppRole reads no secret; openbao-admin.sh apply re-applies the
#     shipped policies (what upgrade.sh runs);
#   - after a restart OpenBao unseals by itself and still holds the secret;
#   - backup.sh puts the unseal key apart; after the database volume is
#     destroyed, restore.sh brings the vault back and the secret reads again;
#   - openbao-admin.sh rotates the hub's secret id and revokes the old one.
# Usage: scripts/runtime/test-openbao.sh   (needs Docker, curl and python3; pulls pgvector and OpenBao)
set -euo pipefail
# The installer honours its test hooks (KODUS_RUNTIME_*) only in test mode.
export KODUS_RUNTIME_TEST_MODE=1
SRC="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
P=krtest$$
export COMPOSE_PROJECT_NAME=$P
cleanup() { # everything of the test's own compose project, by its label
    local f="label=com.docker.compose.project=$P"
    docker ps -aq --filter "$f" | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker volume ls -q --filter "$f" | xargs -r docker volume rm >/dev/null 2>&1 || true
    docker network ls -q --filter "$f" | xargs -r docker network rm >/dev/null 2>&1 || true
    rm -rf "$TMP"
}
[ "${KEEP:-}" = 1 ] || trap cleanup EXIT
(cd "$SRC" && git ls-files -co --exclude-standard -z | grep -zv '^runtime/state/' | xargs -0 tar -cf - --) | tar -C "$TMP" -xf -
cd "$TMP"
cp .env.example .env
# A synthetic Enterprise key (install.sh refuses without one; scripts/runtime/test-security.sh).
b64url() { printf '%s' "$1" | openssl base64 -A | tr '+/' '-_' | tr -d '='; }
sed -i.bak '/^KODUS_LICENSE_KEY=/d' .env && rm -f .env.bak
printf 'KODUS_LICENSE_KEY="%s.%s.c2ln"\n' "$(b64url '{"alg":"EdDSA"}')" "$(b64url '{"plan":"enterprise","seats":5,"exp":4102444800}')" >>.env
UID_GID="$(id -u):$(id -g)"
cat >isolate.yml <<EOF
services:
  db_kodus_postgres:
    container_name: $P-db
    ports: !reset []
  runtime-openbao:
    container_name: $P-openbao
    # In test mode the generated files are owned by whoever ran generate.sh.
    user: "$UID_GID"
    # A free loopback port, for openbao-admin.sh from this host.
    ports: !override ["127.0.0.1::8200"]
  runtime-init:
    container_name: $P-init
networks:
  shared-network: { external: false, name: $P-shared }
  kodus-backend-services: { external: false, name: $P-backend }
  monitoring-network: { external: false, name: $P-monitoring }
volumes:
  pgdata: { name: $P-pgdata }
  runtime-evidence: { name: $P-evidence }
EOF
export KODUS_RUNTIME_COMPOSE_EXTRA="$TMP/isolate.yml"
d() { printf 'example.invalid/kodus-runtime-%s@sha256:%064d' "$1" 0; }
export KODUS_RUNTIME_HUB_IMAGE KODUS_RUNTIME_WORKER_IMAGE
KODUS_RUNTIME_HUB_IMAGE=$(d hub) KODUS_RUNTIME_WORKER_IMAGE=$(d worker)
./scripts/runtime/install.sh --check --release unreleased --hub-host hub.example.internal --evidence-url https://runtime-evidence.example.internal >/dev/null
C=./scripts/runtime/compose.sh

pass=0 fail=0
t() {
    local name=$1
    shift
    if "$@" >"$TMP/out" 2>&1; then
        pass=$((pass + 1)); printf 'ok    %s\n' "$name"
    else
        fail=$((fail + 1)); printf 'FAIL  %s\n' "$name"; sed 's/^/      /' "$TMP/out" | tail -15
    fi
}
# shellcheck source=/dev/null
. ./runtime/state/init.env
PRODUCT_DB=$(grep '^API_PG_DB_DATABASE=' .env | cut -d= -f2)
sql() { # sql USER PASSWORD DB QUERY
    $C exec -T -e PGPASSWORD="$2" db_kodus_postgres psql -h 127.0.0.1 -U "$1" -d "$3" -v ON_ERROR_STOP=1 -Atc "$4"
}
admin() { sql "$(grep '^API_PG_DB_USERNAME=' .env | cut -d= -f2)" "$(grep '^API_PG_DB_PASSWORD=' .env | cut -d= -f2)" "$@"; }
refused() { ! "$@"; }

echo "== Postgres roles and databases"
t "the bundled Postgres starts" $C up -d --wait db_kodus_postgres
t "runtime-init roles" env RUNTIME_INIT_MODE=roles $C run --rm runtime-init
t "runtime-init roles again (idempotent)" env RUNTIME_INIT_MODE=roles $C run --rm runtime-init
t "grants wait for the tables (exit 3)" sh -c "RUNTIME_INIT_MODE=grants $C run --rm runtime-init; [ \$? = 3 ]"
# The tables the hub's first boot and the API's migration would create.
sql kodus_runtime "$RUNTIME_PG_PASSWORD" kodus_runtime "CREATE SCHEMA IF NOT EXISTS runtime; CREATE TABLE IF NOT EXISTS runtime.runtime_runs (id text); CREATE TABLE IF NOT EXISTS runtime.runtime_claims (id text, state text)" >/dev/null
admin "$PRODUCT_DB" "CREATE TABLE IF NOT EXISTS public.runtime_secrets (organization_id text, secret_id text, name text, hosts text[], created_by text)" >/dev/null
t "grants apply once the tables exist" env RUNTIME_INIT_MODE=grants $C run --rm runtime-init
t "reader: SELECT on the Run projection" sql kodus_runtime_reader "$RUNTIME_READER_PG_PASSWORD" kodus_runtime "SELECT count(*) FROM runtime.runtime_runs"
t "reader: no write" refused sql kodus_runtime_reader "$RUNTIME_READER_PG_PASSWORD" kodus_runtime "INSERT INTO runtime.runtime_runs VALUES ('x')"
t "secrets reader: id, name and hosts" sql kodus_runtime_secrets_reader "$RUNTIME_SECRETS_READER_PG_PASSWORD" "$PRODUCT_DB" "SELECT organization_id, secret_id, name, hosts FROM runtime_secrets"
t "secrets reader: no other column" refused sql kodus_runtime_secrets_reader "$RUNTIME_SECRETS_READER_PG_PASSWORD" "$PRODUCT_DB" "SELECT created_by FROM runtime_secrets"
t "Runtime owner: no product table" refused sql kodus_runtime "$RUNTIME_PG_PASSWORD" "$PRODUCT_DB" "SELECT name FROM runtime_secrets"
t "openbao role: no Runtime database" refused sql openbao "$RUNTIME_OPENBAO_PG_PASSWORD" kodus_runtime "SELECT 1"
# The product's organizations, as its migrations leave them.
admin "$PRODUCT_DB" "CREATE TYPE organizations_release_track_enum AS ENUM ('stable','beta','alpha'); CREATE TABLE public.organizations (uuid uuid PRIMARY KEY, name text, release_track organizations_release_track_enum NOT NULL DEFAULT 'stable', \"createdAt\" timestamp NOT NULL DEFAULT now()); INSERT INTO public.organizations (uuid, name) VALUES ('11111111-1111-4111-8111-111111111111','one'), ('22222222-2222-4222-8222-222222222222','two')" >/dev/null
rt() { $C run --rm -T -e RUNTIME_INIT_MODE=release-track -e RUNTIME_INIT_ORG="${1:-}" -e RUNTIME_INIT_TRACK="${2:-}" runtime-init; }
track_of() { admin "$PRODUCT_DB" "SELECT release_track FROM public.organizations WHERE uuid = '$1'"; }
ORG1=11111111-1111-4111-8111-111111111111 ORG2=22222222-2222-4222-8222-222222222222
lists_stable() { [ "$(rt 2>/dev/null | cut -f2 | sort -u)" = stable ] && [ "$(rt 2>/dev/null | grep -c .)" = 2 ]; }
sets_one() { rt "$ORG1" alpha 2>/dev/null | grep -x "$ORG1	alpha	one" >/dev/null && [ "$(track_of "$ORG1")" = alpha ] && [ "$(track_of "$ORG2")" = stable ]; }
says_missing() { ! rt 33333333-3333-4333-8333-333333333333 alpha >"$TMP/missing" 2>&1 && grep -q 'no organization 33333333' "$TMP/missing"; }
sets_all() { rt all alpha >/dev/null 2>&1 && [ "$(track_of "$ORG2")" = alpha ]; }
t "release-track lists the organizations, on stable" lists_stable
t "release-track puts one organization on alpha, the other keeps stable" sets_one
t "release-track refuses an unknown track" refused rt "$ORG1" gamma
t "release-track refuses an id that is not one" refused rt "x' OR true --" alpha
t "release-track says an organization does not exist" says_missing
t "release-track --all puts every organization on alpha" sets_all
t "live-claims mode counts claims" sh -c "[ \"\$(RUNTIME_INIT_MODE=live-claims $C run --rm -T runtime-init | tr -d '[:space:]')\" = 0 ]"

echo "== OpenBao"
t "OpenBao starts unsealed and self-initialized" $C up -d --wait runtime-openbao
STATE_DIR="$TMP/runtime/state"
OB_IMAGE=$(grep '^KODUS_RUNTIME_OPENBAO_IMAGE=' runtime/state/compose.env | cut -d= -f2)
bao() { # bao ROLE SCRIPT [SECRET_ID_FILE]: a one-off OpenBao CLI on the test network as the AppRole ROLE (api|hub|admin)
    docker run --rm --network "$P-backend" --user "$UID_GID" -e BAO_ADDR=https://runtime-openbao:8200 -e BAO_CACERT=/ca.pem \
        -v "$STATE_DIR/openbao/ca.pem:/ca.pem:ro" -v "$STATE_DIR/openbao/server/$1-role-id:/role-id:ro" \
        -v "${3:-$STATE_DIR/openbao/server/$1-secret-id}:/secret-id:ro" --entrypoint sh "$OB_IMAGE" -c \
        'tok=$(bao write -field=token auth/approle/login role_id=@/role-id secret_id=@/secret-id) && export BAO_TOKEN="$tok" && '"$2"
}
as_token() { # as_token TOKEN SCRIPT: the CLI with a token (a synthetic claim token, never a real one)
    docker run --rm --network "$P-backend" --user "$UID_GID" -e BAO_ADDR=https://runtime-openbao:8200 -e BAO_CACERT=/ca.pem \
        -e BAO_TOKEN="$1" -v "$STATE_DIR/openbao/ca.pem:/ca.pem:ro" --entrypoint sh "$OB_IMAGE" -c "$2"
}
# mint ORG: what the hub does for a claim of ORG: the claim entity (metadata
# org), its alias on the token mount, a token through the runtime-claim role.
mint() {
    bao hub '
        acc=$(bao read -format=json sys/auth | grep -o "auth_token_[a-z0-9]*" | head -n1)
        n=runtime-claim-org-'"$1"'
        echo "{\"name\":\"$n\",\"metadata\":{\"org\":\"'"$1"'\"}}" | bao write identity/entity - >/dev/null
        id=$(bao read -field=id identity/entity/name/$n)
        bao write identity/entity-alias name=$n canonical_id=$id mount_accessor=$acc >/dev/null 2>&1 || true
        bao write -field=token auth/token/create/runtime-claim policies=kodus-runtime-claim-org entity_alias=$n ttl=10m'
}
# The injector's read: GET /v1/<mount>/data/... and the record's value.
value_of() { sed -n 's/.*"value": *"\([^"]*\)".*/\1/p'; }
read_value() { as_token "$(mint org-test 2>/dev/null)" "bao read -format=json -field=data $P_SECRET" 2>/dev/null | value_of; }
VALUE=synthetic-$(openssl rand -hex 8)
REC='{"data":{"value":"'"$VALUE"'","hosts":["registry.example.com"],"organizationId":"org-test","secretId":"npm_token"}}'
REC2='{"data":{"value":"other-'"$VALUE"'","hosts":["registry.example.com"],"organizationId":"org-other","secretId":"npm_token"}}'
P_SECRET=runtime-kv/data/orgs/org-test/secrets/npm_token
P_OTHER=runtime-kv/data/orgs/org-other/secrets/npm_token
t "API AppRole writes a secret" bao api "echo '$REC' | bao write $P_SECRET -"
t "API AppRole writes another org's secret" bao api "echo '$REC2' | bao write $P_OTHER -"
t "API AppRole cannot read it back" refused bao api "bao read $P_SECRET"
t "API AppRole writes an environment credential (environment bindings)" bao api "echo '{\"data\":{\"value\":\"x\"}}' | bao write runtime-kv/data/runtime/org-test/env-1/11111111-1111-4111-8111-111111111111-v1 -"
t "hub AppRole reads no secret" refused bao hub "bao read $P_SECRET"
t "hub AppRole cannot mint a token with another policy" refused bao hub "bao write auth/token/create/runtime-claim policies=kodus-runtime-api"
t "hub AppRole writes no policy" refused bao hub "echo 'path \"runtime-kv/*\" { capabilities = [\"read\"] }' | bao policy write runtime-org-evil -"
CLAIM=$(mint org-test 2>/dev/null || true)
t "hub mints a claim token for org-test" test -n "$CLAIM"
t "the claim token reads org-test's secret" sh -c '[ "$1" = "$2" ]' _ "$(as_token "$CLAIM" "bao read -format=json -field=data $P_SECRET" 2>/dev/null | value_of)" "$VALUE"
t "the claim token cannot read another org's secret" refused as_token "$CLAIM" "bao read $P_OTHER"
t "the claim token cannot write" refused as_token "$CLAIM" "echo '$REC' | bao write $P_SECRET -"
t "the claim token cannot mint another token" refused as_token "$CLAIM" "bao token create -policy=kodus-runtime-claim-org"
t "admin AppRole reads no secret" refused bao admin "bao read $P_SECRET"
admin_sh() { # admin_sh ARGS...: scripts/runtime/openbao-admin.sh from this host (on the port Docker gave this container)
    local port
    port=$(docker port "$P-openbao" 8200/tcp | head -n1 | sed 's/.*://')
    BAO_ADDR="https://127.0.0.1:$port" BAO_CACERT="$STATE_DIR/openbao/ca.pem" BAO_ADMIN_ROLE_ID_FILE="$STATE_DIR/openbao/server/admin-role-id" \
        BAO_ADMIN_SECRET_ID_FILE="$STATE_DIR/openbao/server/admin-secret-id" ./scripts/runtime/openbao-admin.sh "$@"
}
t "openbao-admin.sh apply re-applies the shipped policies (upgrade.sh)" admin_sh apply "$STATE_DIR/openbao/policies"
t "  ... and the claim token still reads after it" sh -c '[ "$1" = "$2" ]' _ "$(read_value)" "$VALUE"
docker logs "$P-openbao" 2>&1 | grep -i 'root token' | sed 's/^/      log: /' || true
t "no root token printed by OpenBao" sh -c "! docker logs $P-openbao 2>&1 | grep -Eqi 'initial root token|root token: '"
# After the first start the operator keeps the admin secret id offline.
mv "$STATE_DIR/openbao/server/admin-secret-id" "$TMP/admin-secret-id.offline"
t "OpenBao restarts and unseals by itself, the admin secret id offline" sh -c "$C restart runtime-openbao >/dev/null && $C up -d --wait runtime-openbao"
mv "$TMP/admin-secret-id.offline" "$STATE_DIR/openbao/server/admin-secret-id"
t "the secret survives the restart (Postgres storage)" sh -c '[ "$1" = "$2" ]' _ "$(read_value)" "$VALUE"

echo "== backup, disaster, restore"
mkdir -p "$TMP/backup" "$TMP/keys"
t "backup.sh refuses the key next to the dumps" refused ./scripts/runtime/backup.sh --out "$TMP/backup" --unseal-key-out "$TMP/backup/unseal.key"
t "backup.sh" ./scripts/runtime/backup.sh --out "$TMP/backup" --unseal-key-out "$TMP/keys/unseal.key"
t "the state archive holds no unseal key" sh -c "! tar -tzf $TMP/backup/runtime-state.tar.gz | grep -q unseal.key"
t "the unseal key is 32 bytes, apart" sh -c "[ \$(wc -c <$TMP/keys/unseal.key | tr -d ' ') = 32 ]"
$C down -v >/dev/null 2>&1
rm -rf runtime/state
# Restored on another path, as on a new machine (and so no bind mount of the
# old directory is reused).
export KODUS_RUNTIME_STATE="$TMP/restored-state" STATE_DIR="$TMP/restored-state"
t "restore.sh into an empty Postgres" ./scripts/runtime/restore.sh --from "$TMP/backup" --unseal-key "$TMP/keys/unseal.key"
up_or_logs() { $C up -d --wait runtime-openbao || { docker logs --tail 25 "$P-openbao" 2>&1; return 1; }; }
t "OpenBao starts on the restored vault" up_or_logs
t "the secret reads again after restore" sh -c '[ "$1" = "$2" ]' _ "$(read_value)" "$VALUE"
t "the Runtime database came back" sql kodus_runtime_reader "$RUNTIME_READER_PG_PASSWORD" kodus_runtime "SELECT count(*) FROM runtime.runtime_runs"

echo "== break-glass: rotate and revoke the hub's secret id"
t "openbao-admin.sh rotates the hub's secret id" admin_sh rotate-secret-id kodus-runtime-hub "$TMP/hub-secret-id.new"
t "  ... the new one logs in" bao hub "true" "$TMP/hub-secret-id.new"
t "  ... revoke-other-secret-ids keeps only it" admin_sh revoke-other-secret-ids kodus-runtime-hub "$TMP/hub-secret-id.new.accessor"
t "  ... the old one is refused" refused bao hub "true"
t "  ... the new one still logs in" bao hub "true" "$TMP/hub-secret-id.new"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
