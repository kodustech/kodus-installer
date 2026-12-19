#!/usr/bin/env bash
# Installs the Kody Runtime control plane next to a running Kodus compose
# install (docs/runtime.md): OpenBao, the hub and the runtime-worker, the
# Runtime's Postgres roles and RabbitMQ user, and the Runtime env of the API
# and the worker. Re-run it to upgrade (scripts/runtime/upgrade.sh does) or
# to change a setting; it keeps every generated secret.
#
# Usage: scripts/runtime/install.sh --hub-host <host> [options]
#   Cells run on Linux hosts under gVisor (scripts/runtime/cell-host.sh).
#   --release <r>     the product release whose Runtime images to pin
#                     (default: IMAGE_TAG of .env; `unreleased` for local builds)
#   --check           resolve and validate only; start nothing
#   --external-rabbitmq-ready  with an external RabbitMQ (USE_LOCAL_RABBITMQ=false):
#                     the user kodus_runtime exists there with the permissions
#                     of docs/runtime.md (RabbitMQ). Without it, the install
#                     stops before starting anything and says what to create.
#   --skip-license-check  go on without a license key that runs Kody Runtime
#                     (for a key stored in the app that this script cannot
#                     read: external Postgres). The API still refuses the
#                     Runtime to an organization whose license does not grant it.
#   --openbao-admin-secret-id <file>  the admin AppRole's secret id (kept
#                     offline): once OpenBao is up, re-applies the shipped
#                     policies, the claim token role and the AppRoles' settings
#                     with scripts/runtime/openbao-admin.sh apply, before the
#                     hub starts. initialize.hcl only runs on an empty
#                     OpenBao, so an upgrade needs it (upgrade.sh passes it).
#                     Needs curl and python3 on this host.
#   every option of scripts/runtime/generate.sh (--hub-host, --openbao-host, ...)
#
# Kody Runtime runs on the Teams and Enterprise plans: nothing is generated or started unless a
# license key of this install (KODUS_LICENSE_KEY of .env, or a key stored in
# the app) is on a Teams or Enterprise plan and has not expired (docs/runtime.md, License).
#
# Test hook (KODUS_RUNTIME_TEST_MODE=1 only): KODUS_RUNTIME_TEST_NO_PRODUCT=1 leaves
# the product's api and worker out (and so their read grants), for
# scripts/runtime/test-local-install.sh, which has no product images.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

usage() { sed -n '2,/^set -euo/p' "$0" | sed -e '/^set -euo/d' -e 's/^# \{0,1\}//'; }

PROFILE=docker-gvisor RELEASE="${KODUS_RUNTIME_RELEASE:-}" CHECK_ONLY=0 MQ_READY=0 GEN_ARGS=() ADMIN_SECRET_ID=''
while [ $# -gt 0 ]; do
    case "$1" in
        --release) RELEASE=${2:?}; shift 2 ;;
        --check) CHECK_ONLY=1; shift ;;
        --external-rabbitmq-ready) MQ_READY=1; shift ;;
        --skip-license-check) export KODUS_RUNTIME_SKIP_LICENSE_CHECK=1; shift ;;
        --openbao-admin-secret-id) ADMIN_SECRET_ID=${2:?}; shift 2 ;;
        -h | --help) usage; exit 0 ;;
        --rotate-certs | --evidence-insecure-http) GEN_ARGS+=("$1"); shift ;;
        --*) GEN_ARGS+=("$1" "${2:?$1 needs a value}"); shift 2 ;;
        *) rt_die "unknown argument $1 (see --help)" ;;
    esac
done

ENV_FILE="$RT_ROOT/.env"
[ -f "$ENV_FILE" ] || rt_die ".env not found: install Kodus first (docs/compose.md)"
docker compose version >/dev/null 2>&1 || rt_die "the Runtime needs Docker Compose v2 (docker compose)"
if [ -n "$ADMIN_SECRET_ID" ]; then
    [ -s "$ADMIN_SECRET_ID" ] || rt_die "--openbao-admin-secret-id $ADMIN_SECRET_ID: not found or empty"
    rt_require_cmds curl python3
fi
rt_license_require

# The last install's choices: compose.env, or the one uninstall.sh parked.
PREVIOUS="$RT_STATE/compose.env"
[ -f "$PREVIOUS" ] || PREVIOUS="$RT_STATE/compose.env.uninstalled"
PROFILE=docker-gvisor

[ -n "$RELEASE" ] || RELEASE=$(rt_env_get "$PREVIOUS" KODUS_RUNTIME_RELEASE)
[ -n "$RELEASE" ] || RELEASE=$(rt_env_get "$ENV_FILE" IMAGE_TAG)
case "$RELEASE" in
    '' | latest) rt_die "pin the product release: IMAGE_TAG=<release> in .env, or --release (the Runtime images are pinned per release; 'latest' has no row in runtime/compatibility.tsv)" ;;
esac

# --- the release and its images ---------------------------------------------
CELL_RELEASE=$(rt_cell_release_for "$RELEASE" "${KODUS_RUNTIME_CELL_RELEASE:-}")
[ -n "$CELL_RELEASE" ] || rt_die "no cell release in runtime/compatibility.tsv speaks the protocol of the hub of $RELEASE"
BACKENDS=$(rt_cell_backends "$CELL_RELEASE")
rt_protocol_fits gvisor "$BACKENDS" || rt_die "cell release $CELL_RELEASE has no gvisor backend (it has: $BACKENDS)"

HUB_IMAGE=$(rt_image "$RELEASE" hub)
WORKER_IMAGE=$(rt_image "$RELEASE" worker)
OPENBAO_IMAGE=$(rt_image "$RELEASE" openbao)
PSQL_IMAGE=$(rt_image "$RELEASE" psql)
case "$WORKER_IMAGE" in
    *@sha256:*) d=${WORKER_IMAGE##*@sha256:}; RELEASE_VERSION="$RELEASE-${d:0:12}" ;;
    *)
        id=$(docker image inspect --format '{{.Id}}' "$WORKER_IMAGE" 2>/dev/null) ||
            rt_die "$WORKER_IMAGE is not a digest and is not in the local Docker: build it first (docs/runtime.md)"
        id=${id#sha256:}
        RELEASE_VERSION="local-${id:0:12}"
        ;;
esac
rt_info "Release $RELEASE, cell release $CELL_RELEASE, profile $PROFILE"
rt_info "  hub     $HUB_IMAGE"
rt_info "  worker  $WORKER_IMAGE"
rt_info "  openbao $OPENBAO_IMAGE"

# --- generated material -----------------------------------------------------
"$RT_SCRIPTS_DIR/generate.sh" ${GEN_ARGS[@]+"${GEN_ARGS[@]}"}
umask 077
{
    cat "$RT_STATE/settings.env"
    echo "KODUS_RUNTIME_RELEASE=$RELEASE"
    echo "KODUS_RUNTIME_CELL_RELEASE=$CELL_RELEASE"
    echo "KODUS_RUNTIME_CELL_PROFILE=$PROFILE"
    echo "KODUS_RUNTIME_RELEASE_VERSION=$RELEASE_VERSION"
    echo "KODUS_RUNTIME_HUB_IMAGE=$HUB_IMAGE"
    echo "KODUS_RUNTIME_WORKER_IMAGE=$WORKER_IMAGE"
    echo "KODUS_RUNTIME_OPENBAO_IMAGE=$OPENBAO_IMAGE"
    echo "KODUS_RUNTIME_PSQL_IMAGE=$PSQL_IMAGE"
} | rt_write "$RT_STATE/compose.env"
rm -f "$RT_STATE/compose.env.uninstalled"
# The cell release that fits this hub, for cell-host.sh --bundle (once).
conf="$RT_STATE/cell-host/cell-host.conf"
{
    grep -v '^KODUS_RUNTIME_CELL_RELEASE=' "$conf" || true
    printf 'KODUS_RUNTIME_CELL_RELEASE=%s\n' "$CELL_RELEASE"
} | rt_write "$conf"

rt_compose config -q || rt_die "docker compose rejected the Runtime configuration"
rt_ok "Configuration valid."
[ "$CHECK_ONLY" = 1 ] && exit 0

# --- start ------------------------------------------------------------------
use_local_db=$(rt_env_get "$ENV_FILE" USE_LOCAL_DB)
use_local_mq=$(rt_env_get "$ENV_FILE" USE_LOCAL_RABBITMQ)
# An external RabbitMQ needs its user before anything starts: the hub and the
# runtime-worker would only crash-loop on it.
if [ "${use_local_mq:-true}" = false ] && [ "$MQ_READY" = 0 ]; then
    rt_die "external RabbitMQ: create the user kodus_runtime on vhost '$(rt_url_part "$(rt_env_get "$ENV_FILE" API_RABBITMQ_URI)" path)' with the password RUNTIME_MQ_PASSWORD of $RT_STATE/secrets.env and the permissions in docs/runtime.md (RabbitMQ), then re-run with --external-rabbitmq-ready. Nothing was started."
fi
docker network create shared-network >/dev/null 2>&1 || true
docker network create monitoring-network >/dev/null 2>&1 || true
docker network create kodus-backend-services >/dev/null 2>&1 || true
[ "${use_local_db:-true}" = false ] || rt_compose up -d --wait db_kodus_postgres
[ "${use_local_mq:-true}" = false ] || rt_compose up -d --wait rabbitmq

rt_info "Postgres roles and databases..."
RUNTIME_INIT_MODE=roles rt_compose run --rm runtime-init

rt_info "RabbitMQ user kodus_runtime..."
MQ_URI=$(rt_env_get "$ENV_FILE" API_RABBITMQ_URI)
VHOST=$(rt_url_part "$MQ_URI" path)
MQ_PW=$(rt_env_get "$RT_STATE/secrets.env" RUNTIME_MQ_PASSWORD)
Q='workflow\.jobs\.runtime_(run|control)\.queue'
# The retry exchange (kodus-ai libs/runtime/run RUNTIME_RUN_RETRY_EXCHANGE,
# declared by the product's API; no delayed-message plugin), and the
# dead-letter exchange its queues name: RabbitMQ
# checks write access to a queue's x-dead-letter-exchange at every declare.
D='workflow\.exchange\.runtime_retry|workflow\.exchange\.dlx'
if [ "${use_local_mq:-true}" = false ]; then
    rt_info "external RabbitMQ: kodus_runtime is yours to keep (--external-rabbitmq-ready)."
else
    if ! rt_compose exec -T rabbitmq rabbitmqctl -q list_users | grep -w kodus_runtime >/dev/null; then
        # The password goes in on stdin, never on this host's command line.
        # shellcheck disable=SC2016 # expanded by the container's shell
        printf '%s\n' "$MQ_PW" | rt_compose exec -T rabbitmq sh -c 'IFS= read -r pw && exec rabbitmqctl -q add_user kodus_runtime "$pw"' >/dev/null
    fi
    # configure, write, read: only its own queues; publish on the product
    # exchange only with the RUNTIME_PUBLISH routing key (kodus-ai
    # scripts/runtime/dev-runtime-users.sh).
    rt_compose exec -T rabbitmq rabbitmqctl -q set_permissions -p "$VHOST" kodus_runtime \
        "^(${Q}|amq\.gen-.*)\$" "^(workflow\.exchange|${D}|${Q}|amq\.gen-.*)\$" "^(workflow\.exchange|${Q}|amq\.gen-.*)\$" >/dev/null
    rt_compose exec -T rabbitmq rabbitmqctl -q set_topic_permissions -p "$VHOST" kodus_runtime workflow.exchange \
        '^workflow\.jobs\.created\.RUNTIME_PUBLISH$' '^workflow\.jobs\.(\*|created)\.RUNTIME_(RUN|CONTROL)$' >/dev/null
fi

rt_info "OpenBao..."
rt_compose up -d --wait runtime-openbao
if [ -n "$ADMIN_SECRET_ID" ]; then
    # From this host, on the port compose publishes; the certificate names
    # 127.0.0.1 and --openbao-host.
    ob_bind=$(rt_env_get "$RT_STATE/settings.env" RUNTIME_OPENBAO_BIND)
    ob_port=$(rt_env_get "$ENV_FILE" RUNTIME_OPENBAO_PORT)
    case "$ob_bind" in
        '' | 0.0.0.0 | 127.* | localhost) ob_addr="https://127.0.0.1:${ob_port:-8200}" ;;
        *) ob_addr="https://$(rt_env_get "$RT_STATE/settings.env" RUNTIME_OPENBAO_HOST):${ob_port:-8200}" ;;
    esac
    rt_info "OpenBao: re-applying the shipped policies and roles (openbao-admin.sh apply)..."
    BAO_ADDR=$ob_addr BAO_CACERT="$RT_STATE/openbao/ca.pem" BAO_ADMIN_ROLE_ID_FILE="$RT_STATE/openbao/server/admin-role-id" \
        BAO_ADMIN_SECRET_ID_FILE=$ADMIN_SECRET_ID "$RT_SCRIPTS_DIR/openbao-admin.sh" apply "$RT_STATE/openbao/policies" ||
        rt_die "openbao-admin.sh apply failed: the hub was not started on policies older than this release"
fi
rt_info "Runtime hub (applies the Runtime migrations)..."
rt_compose up -d --wait runtime-hub
if [ "$(rt_hook KODUS_RUNTIME_TEST_NO_PRODUCT 0)" = 1 ]; then
    rt_warn "test only (KODUS_RUNTIME_TEST_NO_PRODUCT): the product's api and worker are not started, nor their read grants"
else
    # Recreated only when what they run with changed (image, env, mounts: the
    # merged compose config of the two), so a re-run that changes nothing
    # leaves Kodus serving its users.
    product_hash=''
    if product_config=$(rt_compose config api worker 2>/dev/null) && [ -n "$product_config" ]; then
        product_hash=$(printf '%s\n' "$product_config" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)
    fi
    if [ -n "$product_hash" ] && [ "$product_hash" = "$(cat "$RT_STATE/product.sha256" 2>/dev/null || true)" ]; then
        rt_info "API and worker: their configuration is unchanged, not restarted."
        rt_compose up -d --no-recreate api worker
    else
        rt_warn "the API and the worker restart now (their Runtime env or image changed): Kodus is unavailable to its users for the minute they take to start, and the API applies the product migrations"
        rt_compose up -d --force-recreate api worker
        [ -z "$product_hash" ] || printf '%s\n' "$product_hash" >"$RT_STATE/product.sha256"
    fi

    rt_info "Read grants (waits for the Runtime and product tables)..."
    for i in $(seq 1 60); do
        rc=0
        RUNTIME_INIT_MODE=grants rt_compose run --rm runtime-init || rc=$?
        [ "$rc" = 0 ] && break
        [ "$rc" = 3 ] || rt_die "runtime-init grants failed (exit $rc)"
        [ "$i" = 60 ] && rt_die "the tables did not appear in 10 minutes: check scripts/runtime/compose.sh logs api runtime-hub"
        sleep 10
    done
fi

rt_info "Runtime worker..."
rt_compose up -d --wait runtime-worker

rt_info "Kody Runtime for every organization (release track alpha)..."
"$RT_SCRIPTS_DIR/release-track.sh" --all --track alpha >/dev/null ||
    rt_warn "could not set the release track: scripts/runtime/release-track.sh --all --track alpha"

rt_ok "Kody Runtime control plane is up."
if [ -s "$RT_STATE/openbao/server/admin-secret-id" ]; then
    rt_warn "OpenBao's admin AppRole secret id is still in $RT_STATE/openbao/server/admin-secret-id. OpenBao read it at its first start and never reads it again: move it offline now, next to the unseal key (it can rewrite the Runtime's OpenBao policies). upgrade.sh takes it back for a run (--openbao-admin-secret-id <file>)."
fi
cat <<EOF

An organization that signs up later: scripts/runtime/release-track.sh --all --track alpha

Next, on each cell host (docs/runtime.md, "Cell host"):
  1. Copy $RT_STATE/cell-host/ to the host (the hub's and OpenBao's CAs and
     their addresses; no credential: the cell's injector reads a claim's
     secrets with the token the hub mints for that claim).
  2. As the org owner: Kody Runtime > Settings > Cells > Create registration
     token (valid 15 minutes, once).
  3. sudo scripts/runtime/cell-host.sh install --bundle <copied dir> --token-file <file>
EOF
