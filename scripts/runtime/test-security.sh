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
    tm env KODUS_RUNTIME_HUB_IMAGE="$HUB_IMG" KODUS_RUNTIME_WORKER_IMAGE="$WORKER_IMG" \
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

# --- runtime/state: root's; only what a container mounts is group-readable ----
# (in test mode the caller stands in for root: same modes, no chgrp)
ST=runtime/state
t "threat: the login user (uid 1000) is handed runtime/state (chown 1000)" sh -c '
    [ -d runtime/state/pki ] || { echo "no runtime/state generated"; exit 1; }
    other=$(find runtime/state ! -user "$(id -u)" | head -n3)
    [ -z "$other" ] || { echo "not the installer'"'"'s (root'"'"'s): $other"; exit 1; }'
expected_shared() { # the files a container mounts, and every file of the dirs OpenBao mounts
    printf '%s\n' pki/ca.pem pki/ca.key pki/hub.pem pki/hub.key pki/worker-ca.pem pki/worker.pem pki/worker.key openbao/ca.pem pki/pg-ca.pem
    (cd "$ST" && find openbao/server openbao/policies -type f)
}
t "threat: uid 1000 or any other user reads the unseal key, CA keys or secrets (mode)" sh -c '
    [ -z "$(find runtime/state -perm -004 -o -type f -perm -020 -o -type d -perm -020)" ]'
t "threat: a state file no container mounts is readable beyond root" sh -c '
    shared=$(cd runtime/state && find . -type f -perm -040 | sed "s|^\./||" | sort)
    [ "$shared" = "$(printf "%s\n" "$1" | sort)" ] || { printf "group-readable:\n%s\nexpected:\n%s\n" "$shared" "$1"; exit 1; }
    [ -z "$(cd runtime/state && find . -type f ! -perm -040 ! -perm 600)" ]' _ "$(expected_shared)"
t "  ... the worker CA key, OpenBao's CA key, secrets.env and the cell-host bundle are root's only" sh -c '
    for f in pki/worker-ca.key openbao/openbao-ca.key openbao/tls.key secrets.env settings.env init.env hub.env cell-host/cell-host.conf; do
        [ "$(ls -n "runtime/state/$f" | cut -c1-10)" = "-rw-------" ] || { echo "$f"; ls -n "runtime/state/$f"; exit 1; }
    done'
t "  ... directories are 0700, the two OpenBao mounts 0750" sh -c '
    [ -z "$(cd runtime/state && find . -type d ! -perm 700 ! -path ./openbao/server ! -path ./openbao/policies)" ] &&
    [ "$(ls -nd runtime/state/openbao/server | cut -c1-10)" = drwxr-x--- ]'
./scripts/runtime/compose.sh config --format json >"$TMP/config.json" 2>/dev/null
t "threat: the containers read their files as uid 1000 (no dedicated group)" sh -c '
    gid=$(bash -c ". scripts/runtime/lib.sh && printf %s \"\$RT_FILES_GID\"") && [ "$gid" -ge 60000 ] &&
    jq -e --arg g "$gid" "[.services[\"api\",\"runtime-hub\",\"runtime-worker\",\"runtime-openbao\"].group_add // [] | map(tostring) | index(\$g) != null] | all" "$1/config.json"' _ "$TMP"
t "threat: generate.sh does not hand the mounted files to the container group as root" sh -c '
    grep -n "chgrp" scripts/runtime/lib.sh | grep -F "RT_FILES_GID" >/dev/null && grep -n "chown -R -h 0:0" scripts/runtime/lib.sh >/dev/null'

regen() { install_check --hub-host runtime.example.internal --evidence-url https://runtime-evidence.example.internal; }
refused_untouched() { # refused_untouched TARGET: regen refuses for a symbolic link and TARGET stays absent or empty
    local out
    out=$(regen 2>&1) && { echo "not refused"; return 1; }
    if [ -e "$1" ] && { [ ! -d "$1" ] || [ -n "$(ls -A "$1")" ]; }; then echo "written through the link: $1"; return 1; fi
    printf '%s' "$out" | grep -F "symbolic link" >/dev/null || { echo "refused for another reason: $out"; return 1; }
}
ln -s "$TMP/cron-target" "$ST/cell-host/cell-host.conf.new"
t "threat: root writes through a symlink planted at cell-host/cell-host.conf.new (/etc/cron.d)" refused_untouched "$TMP/cron-target"
rm -f "$ST/cell-host/cell-host.conf.new"
mv "$ST/settings.env" "$TMP/settings.keep" && ln -s "$TMP/settings-target" "$ST/settings.env"
t "threat: root writes through a symlink planted at settings.env" refused_untouched "$TMP/settings-target"
rm -f "$ST/settings.env" && mv "$TMP/settings.keep" "$ST/settings.env"
: >"$TMP/outside" && ln "$TMP/outside" "$ST/hardlink"
t "threat: a hard link in runtime/state to a file elsewhere gets root's chmod/chgrp" fails_with "hard link" regen
rm -f "$ST/hardlink"
chmod o+w runtime
t "threat: a parent of runtime/state writable by others lets them swap it" fails_with "writable by other users" regen
chmod o-w runtime
mv "$ST" "$TMP/state.keep" && mkdir "$TMP/evil-state" && ln -s "$TMP/evil-state" "$ST"
t "threat: runtime/state is a symlink to another user's directory" refused_untouched "$TMP/evil-state"
rm -f "$ST" && mv "$TMP/state.keep" "$ST"
t "threat: runtime/state owned by another user than root" fails_with "is owned by uid" \
    bash -c '. scripts/runtime/lib.sh && rt_check_dir runtime/state 0'
t "threat: generate.sh runs for a non-root caller outside test mode" fails_with "run as root" \
    ./scripts/runtime/generate.sh --hub-host runtime.example.internal
t "  ... and compose.sh says so instead of a missing compose.env" sh -c '
    if [ "$(id -u)" = 0 ]; then exit 0; fi; chmod 000 runtime/state
    out=$(./scripts/runtime/compose.sh config -q 2>&1); rc=$?; chmod 700 runtime/state
    [ "$rc" != 0 ] && printf "%s" "$out" | grep -F "run it with sudo" >/dev/null || { echo "$out"; exit 1; }'

# A backup archive is data: an entry that is a link or leaves the directory is refused.
mkdir -p "$TMP/bk/src/cell-host" "$TMP/rs-parent"
printf x >"$TMP/bk/kodus_runtime.dump" && printf x >"$TMP/bk/kodus_openbao.dump"
ln -s "$TMP/restore-target" "$TMP/bk/src/cell-host/cell-host.conf"
tar -C "$TMP/bk/src" -czf "$TMP/bk/runtime-state.tar.gz" .
openssl rand -out "$TMP/bk.key" 32
t "threat: a backup archive with a symlink makes restore write outside runtime/state" sh -c '
    out=$(KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_STATE="$0/rs-parent/state" ./scripts/runtime/restore.sh --from "$0/bk" --unseal-key "$0/bk.key" 2>&1)
    [ ! -e "$0/rs-parent/state/cell-host/cell-host.conf" ] && [ ! -e "$0/restore-target" ] || { echo "the link was restored"; exit 1; }
    printf "%s" "$out" | grep -F "not a regular file or directory" >/dev/null || { echo "not refused: $out"; exit 1; }' "$TMP"

# --- the evidence server speaks plain HTTP: loopback unless said otherwise -------
gen_at() { local dir=$1; shift; tm env KODUS_RUNTIME_STATE="$TMP/$dir" ./scripts/runtime/generate.sh --hub-host kodus-hub "$@"; }
./scripts/runtime/compose.sh config --format json >"$TMP/config.json" 2>/dev/null
t "threat: the evidence server listens on every interface over plain HTTP by default" sh -c '
    grep -qx RUNTIME_EVIDENCE_BIND=127.0.0.1 runtime/state/settings.env &&
    jq -e "[.services[\"runtime-worker\"].ports[] | select(.target == 3420) | .host_ip] == [\"127.0.0.1\"]" "$1/config.json" >/dev/null' _ "$TMP"
t "  ... and compose's own default is loopback too" sh -c 'grep -F "\${RUNTIME_EVIDENCE_BIND:-127.0.0.1}:" docker-compose.runtime.yml >/dev/null'
t "threat: a plain-HTTP evidence URL is taken without the operator saying so" fails_with "--evidence-insecure-http" \
    gen_at ev1 --evidence-url http://kodus-evidence:3420
t "threat: the default evidence URL is plain HTTP on every interface" fails_with "--evidence-insecure-http" gen_at ev2
t "threat: the evidence server is bound beyond loopback without the operator saying so" fails_with "--evidence-insecure-http" \
    gen_at ev3 --evidence-url https://runtime-evidence.example.internal --evidence-bind 0.0.0.0
t "  ... --evidence-insecure-http exposes it, with a warning" sh -c '
    out=$(KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_STATE="$1/ev4" ./scripts/runtime/generate.sh --hub-host kodus-hub --evidence-insecure-http 2>&1) &&
    printf "%s" "$out" | grep -F "Warning: the evidence server" >/dev/null &&
    grep -qx RUNTIME_EVIDENCE_BIND=0.0.0.0 "$1/ev4/settings.env" && grep -qx RUNTIME_EVIDENCE_PUBLIC_URL=http://kodus-hub:3420 "$1/ev4/settings.env"' _ "$TMP"

# --- runtime-init: a pinned image, and only the Postgres admin of .env ----------
install_check --hub-host runtime.example.internal --evidence-url https://runtime-evidence.example.internal >/dev/null 2>&1
./scripts/runtime/compose.sh config --format json >"$TMP/config.json" 2>/dev/null
t "threat: runtime-init runs a moving tag (pgvector:pg16) with the admin password" sh -c '
    lock=$(awk -F "\t" "\$1 == \"any\" && \$2 == \"psql\" && \$4 == \"published\" { print \$3 }" runtime/images.lock)
    case "$lock" in *@sha256:????????????????????????????????????????????????????????????????) ;; *) echo "no psql pin in images.lock: $lock"; exit 1 ;; esac
    jq -e --arg l "$lock" ".services[\"runtime-init\"].image == \$l" "$1/config.json" >/dev/null &&
    grep -F "\${KODUS_RUNTIME_PSQL_IMAGE:-$lock}" docker-compose.runtime.yml >/dev/null' _ "$TMP"
t "threat: a KODUS_RUNTIME_PSQL_IMAGE in the caller's env swaps the image that gets the admin password" sh -c '
    KODUS_RUNTIME_PSQL_IMAGE=evil.invalid/psql:latest ./scripts/runtime/compose.sh config --format json 2>/dev/null |
        jq -e ".services[\"runtime-init\"].image | test(\"@sha256:\")" >/dev/null'
t "threat: runtime-init gets every secret of .env (env_file: .env)" sh -c '
    ! awk "/^  runtime-init:/ { on = 1; next } /^  [a-z]/ { on = 0 } on" docker-compose.runtime.yml | grep -E "^ *- *\.env *$|^ *- *path: *\.env" &&
    jq -e "[.services[\"runtime-init\"].environment | keys[] | select(test(\"^(API_PG_DB_(HOST|PORT|USERNAME|PASSWORD|DATABASE)|RUNTIME_INIT_[A-Z_]+|RUNTIME_(PG|READER_PG|SECRETS_READER_PG|OPENBAO_PG)_PASSWORD)$\") | not)] == []" "$1/config.json" >/dev/null &&
    jq -e ".services[\"runtime-init\"].environment | has(\"API_PG_DB_PASSWORD\") and has(\"API_PG_DB_HOST\")" "$1/config.json" >/dev/null' _ "$TMP"

# --- OpenBao: no standing identity reads org secrets; the hub mints a token per claim
# (kodus-ai docker/openbao/config/initialize.hcl, docs/runtime/sandbox.md "Secrets: OpenBao")
wildcard_reads() { # no policy, vendored or generated, reads any org's or environment's path (a + org segment)
    local f bad=0
    for f in runtime/openbao/policies/*.hcl runtime/state/openbao/policies/*.hcl; do
        awk '/^path / { p = $2 } /capabilities/ && /"read"/ && p ~ /(orgs|runtime)\/\+/ { print FILENAME ": " p; bad = 1 } END { exit bad }' "$f" || bad=1
    done
    return "$bad"
}
init_inputs() { # every file initialize.hcl reads is generated
    local f
    for f in $(grep -v '^ *#' runtime/openbao/config/initialize.hcl | grep -o '/openbao/secrets/[a-z-]*' | sort -u); do
        [ -s "runtime/state/openbao/server/${f#/openbao/secrets/}" ] || { echo "initialize.hcl reads $f: not generated"; return 1; }
    done
    for f in $(grep -v '^ *#' runtime/openbao/config/initialize.hcl | grep -o '/openbao/policies/[a-z-]*\.hcl' | sort -u); do
        [ -s "runtime/state/openbao/policies/${f#/openbao/policies/}" ] || { echo "initialize.hcl reads $f: not generated"; return 1; }
    done
}
install_check --hub-host runtime.example.internal --evidence-url https://runtime-evidence.example.internal >"$TMP/install.log" 2>&1 || cat "$TMP/install.log"
./scripts/runtime/compose.sh config --format json >"$TMP/config.json" 2>/dev/null
t "threat: an OpenBao policy reads every org's (or environment's) secrets (a + path)" wildcard_reads
t "threat: every cell host holds one AppRole that reads every org's secrets (bundle)" sh -c '
    ! ls runtime/state/cell-host | grep -E "role-id|secret-id" &&
    [ ! -e runtime/state/openbao/server/injector-role-id ] && [ ! -e runtime/state/openbao/server/injector-secret-id ]'
t "threat: the hub has no OpenBao AppRole, so cells get no per-claim token" sh -c '
    for k in RUNTIME_OPENBAO_ADDR=https://runtime-openbao:8200 RUNTIME_OPENBAO_MOUNT=runtime-kv RUNTIME_OPENBAO_CA_FILE=/runtime/openbao/ca.pem \
        RUNTIME_OPENBAO_ROLE_ID_FILE=/runtime/openbao/hub-role-id RUNTIME_OPENBAO_SECRET_ID_FILE=/runtime/openbao/hub-secret-id; do
        grep -qx "$k" runtime/state/hub.env || { echo "hub.env: no $k"; exit 1; }
    done
    jq -e "[.services[\"runtime-hub\"].volumes[] | select(.target | startswith(\"/runtime/openbao/\")) | [.target, .read_only, (.source | sub(\".*/runtime/state/\"; \"\"))]] | sort ==
        [[\"/runtime/openbao/ca.pem\",true,\"openbao/ca.pem\"],[\"/runtime/openbao/hub-role-id\",true,\"openbao/server/hub-role-id\"],[\"/runtime/openbao/hub-secret-id\",true,\"openbao/server/hub-secret-id\"]]" "$1/config.json"' _ "$TMP"
t "threat: self-init makes no admin AppRole, so a leaked secret id can never be rotated or revoked" sh -c '
    for f in api-role-id api-secret-id hub-role-id hub-secret-id admin-role-id admin-secret-id; do
        p=runtime/state/openbao/server/$f; [ -s "$p" ] || { echo "$f missing"; exit 1; }
        [ "$(tail -c1 "$p" | od -An -c | tr -d " ")" != "\n" ] || { echo "$f ends with a newline (self-init reads it as is)"; exit 1; }
    done'
t "  ... every file initialize.hcl reads is generated" init_inputs
t "threat: a service other than OpenBao mounts the admin AppRole's secret id" \
    jq -e '[.services | to_entries[] | select(.key != "runtime-openbao") | .value.volumes // [] | .[] | select((.source // "") | test("admin-|openbao/server$"))] == []' "$TMP/config.json"
t "threat: the admin secret id stays online next to OpenBao, and nobody says so" says "admin-secret-id" cat "$TMP/install.log"
t "threat: claims fail environment_binding_unavailable (the API cannot write environment credentials)" \
    grep -qx 'path "runtime-kv/data/runtime/+/+/+" {' runtime/state/openbao/policies/kodus-runtime-api.hcl
t "threat: --injector-org gives cells a standing AppRole on an org's secrets" fails_with "per-claim token" \
    gen_at io1 --evidence-url https://runtime-evidence.example.internal --injector-org org-1
mkdir -p "$TMP/old-model/openbao/server" && printf rid >"$TMP/old-model/openbao/server/injector-role-id"
t "threat: an OpenBao made with the shared injector AppRole half-works after an upgrade" fails_with "kodus_openbao" \
    gen_at old-model --evidence-url https://runtime-evidence.example.internal
t "threat: an upgrade leaves an existing OpenBao on the old policies (initialize.hcl runs on empty storage only)" \
    fails_with "--openbao-admin-secret-id" ./scripts/runtime/upgrade.sh --release unreleased --no-backup
t "  ... and the upgrade re-applies them with openbao-admin.sh apply" sh -c '
    grep -n "openbao-admin.sh\" apply" scripts/runtime/install.sh >/dev/null && grep -n -- "--openbao-admin-secret-id" scripts/runtime/upgrade.sh >/dev/null &&
    [ -x scripts/runtime/openbao-admin.sh ]'
t "threat: the installer vendors the shared injector policy kodus-ai removed" sh -c '
    ! grep -n "kodus-runtime-injector" scripts/runtime/sync-from-kodus-ai.sh && [ ! -e runtime/openbao/policies/kodus-runtime-injector.hcl ] &&
    for p in api hub admin claim-org claim-environment; do grep -q "docker/openbao/policies/kodus-runtime-$p.hcl" scripts/runtime/sync-from-kodus-ai.sh || { echo "$p not synced"; exit 1; }; done'

# --- upgrade.sh: nothing stops before every refusal; a later failure restarts the worker
mkdir -p "$TMP/upbin"
cat >"$TMP/upbin/docker" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >>"\$UPGRADE_DOCKER_LOG"
case " \$* " in *" runtime-init"*) echo 0 ;; esac
[ -z "\${UPGRADE_FAIL:-}" ] || case " \$* " in *"\$UPGRADE_FAIL"*) exit 1 ;; esac
exit 0
STUB
chmod 755 "$TMP/upbin/docker"
printf 'admin-sid\n' >"$TMP/admin-sid"
upgrade_at() { # upgrade_at STATE_DIR ARGS...: a test-mode upgrade with a stub docker and a stub install.sh outcome
    local st=$1; shift
    : >"$TMP/upgrade-docker.log"
    tm env PATH="$TMP/upbin:$PATH" UPGRADE_FAIL="${UPGRADE_FAIL:-}" UPGRADE_DOCKER_LOG="$TMP/upgrade-docker.log" KODUS_RUNTIME_STATE="$st" \
        KODUS_RUNTIME_HUB_IMAGE="$HUB_IMG" KODUS_RUNTIME_WORKER_IMAGE="$WORKER_IMG" \
        ./scripts/runtime/upgrade.sh --release unreleased --no-backup --wait-claims 1 \
        --openbao-admin-secret-id "$TMP/admin-sid" "$@"
}
gen_at up-ok --evidence-url https://runtime-evidence.example.internal >"$TMP/up.log" 2>&1 || cat "$TMP/up.log"
printf 'KODUS_RUNTIME_RELEASE=unreleased\n' >"$TMP/up-ok/compose.env"
cp -R "$TMP/up-ok" "$TMP/up-shared" && chmod g+w "$TMP/up-shared"
stopped_worker() { grep -n "stop runtime-worker" "$TMP/upgrade-docker.log" >/dev/null; }
upgrade_refused_running() { # upgrade_refused_running TEXT STATE ARGS...: refuses, says TEXT, never stopped the worker
    local text=$1; shift
    ! upgrade_at "$@" >"$TMP/up.out" 2>&1 || { echo "upgrade succeeded"; return 1; }
    grep -F -- "$text" "$TMP/up.out" >/dev/null || { cat "$TMP/up.out"; return 1; }
    ! stopped_worker || { echo "the worker was stopped:"; cat "$TMP/upgrade-docker.log"; return 1; }
}
t "threat: an upgrade on a runtime/state it then refuses (owner, modes) leaves the runtime-worker stopped" \
    upgrade_refused_running "writable by other users" "$TMP/up-shared"
cp -R "$TMP/up-ok" "$TMP/up-http"
sed -i.bak -e 's|^RUNTIME_EVIDENCE_PUBLIC_URL=.*|RUNTIME_EVIDENCE_PUBLIC_URL=http://kodus-hub:3420|' -e 's|^RUNTIME_EVIDENCE_BIND=.*|RUNTIME_EVIDENCE_BIND=0.0.0.0|' \
    -e '/^RUNTIME_EVIDENCE_INSECURE_HTTP=/d' "$TMP/up-http/settings.env" && rm -f "$TMP/up-http/settings.env.bak"
t "threat: an upgrade of an install with plain-HTTP evidence stops the worker, then generate.sh refuses" \
    upgrade_refused_running "plain HTTP" "$TMP/up-http"
upgrade_insecure_ok() { # past every check: the worker stops and install.sh runs (OpenBao is not there to answer)
    upgrade_at "$TMP/up-http" --evidence-insecure-http >"$TMP/up.out" 2>&1 || true
    stopped_worker && grep -F "OpenBao..." "$TMP/up.out" >/dev/null || { cat "$TMP/up.out"; return 1; }
}
t "  ... --evidence-insecure-http reaches generate.sh through upgrade.sh" upgrade_insecure_ok
upgrade_fails_after_stop() {
    ! UPGRADE_FAIL="--wait runtime-hub" upgrade_at "$TMP/up-ok" >"$TMP/up.out" 2>&1 || { echo "upgrade succeeded"; return 1; }
    stopped_worker || { echo "worker never stopped:"; cat "$TMP/up.out"; return 1; }
    sed -n "/stop runtime-worker/,\$p" "$TMP/upgrade-docker.log" | grep -n "up -d runtime-worker" >/dev/null ||
        { cat "$TMP/upgrade-docker.log" "$TMP/up.out"; return 1; }
}
t "threat: a failure after the runtime-worker stopped leaves it stopped" upgrade_fails_after_stop

# Crafted archives (python's tarfile writes what tar refuses to): each entry
# kind check_archive must refuse, next to valid dumps and the unseal key.
craft() { # craft DIR KIND: DIR/runtime-state.tar.gz with one bad entry of KIND
    mkdir -p "$1" && printf d >"$1/kodus_runtime.dump" && printf d >"$1/kodus_openbao.dump"
    python3 -I - "$1/runtime-state.tar.gz" "$2" <<'PY'
import io, sys, tarfile
out, kind = sys.argv[1], sys.argv[2]
with tarfile.open(out, "w:gz") as t:
    def add(name, data=b"x", **kw):
        i = tarfile.TarInfo(name); i.size = len(data); i.uid = kw.get("uid", 0); i.mode = kw.get("mode", 0o600)
        t.addfile(i, io.BytesIO(data))
    add("./openbao/server/api-secret-id", uid=1000, mode=0o666)
    add("./settings.env", b"RUNTIME_HUB_HOST=kodus-hub\n", uid=1000, mode=0o666)
    add("./compose.env", b"KODUS_RUNTIME_RELEASE=unreleased\n", uid=1000, mode=0o666)
    if kind == "hardlink":
        i = tarfile.TarInfo("./cell-host/cell-host.conf"); i.type = tarfile.LNKTYPE; i.linkname = "../../outside"; t.addfile(i)
    elif kind == "absolute":
        add("/tmp/kodus-runtime-restore-escape")
    elif kind == "dotdot":
        add("./../restore-escape")
PY
}
restore_from() { tm env PATH="$TMP/upbin:$PATH" UPGRADE_DOCKER_LOG="$TMP/restore-docker.log" KODUS_RUNTIME_STATE="$TMP/$1-state" \
    ./scripts/runtime/restore.sh --from "$TMP/$1" --unseal-key "$TMP/bk.key" --credentials "$TMP/no-such-credentials"; }
restore_refuses() { # restore_refuses KIND TEXT
    craft "$TMP/arch-$1" "$1"
    fails_with "$2" restore_from "arch-$1" || return 1
    [ ! -e "$TMP/arch-$1-state/settings.env" ] || { echo "extracted"; return 1; }
}
t "threat: a backup archive with a hard link makes restore write outside runtime/state" restore_refuses hardlink "not a regular file or directory"
t "threat: a backup archive with an absolute path makes restore write outside runtime/state" restore_refuses absolute "outside the state directory"
t "threat: a backup archive with a .. path makes restore write outside runtime/state" restore_refuses dotdot "outside the state directory"
restore_owner_modes() { # a valid archive of uid 1000, mode 0666 files: restored as root's (here: the caller's), unreadable by others
    craft "$TMP/arch-ok" none
    restore_from arch-ok >"$TMP/restore.out" 2>&1 || { cat "$TMP/restore.out"; return 1; }
    local f=$TMP/arch-ok-state/settings.env
    [ -f "$f" ] || { echo "not restored"; cat "$TMP/restore.out"; return 1; }
    [ -z "$(find "$TMP/arch-ok-state" ! -user "$(id -u)")" ] || { echo "a file keeps the archive's owner"; return 1; }
    [ -z "$(find "$TMP/arch-ok-state" -type f -perm -004)" ] && [ -z "$(find "$TMP/arch-ok-state" -perm -002)" ] ||
        { echo "a restored file is readable or writable by others"; ls -lR "$TMP/arch-ok-state"; return 1; }
}
t "threat: restore keeps the archive's owner (uid 1000) and modes on the restored files" restore_owner_modes

# --- db-init.sh: passwords through psql's environment, never its argv ---------
mkdir -p "$TMP/stubbin"
cat >"$TMP/stubbin/psql" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$TMP/psql-argv.log"
case " \$* " in *" -f - "*) cat >>"$TMP/psql-stdin.log" ;; esac
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' >"$TMP/stubbin/pg_isready"
chmod 755 "$TMP/stubbin/psql" "$TMP/stubbin/pg_isready"
dbinit_roles() {
    env PATH="$TMP/stubbin:$PATH" RUNTIME_INIT_MODE=roles API_PG_DB_HOST=db API_PG_DB_USERNAME=admin \
        API_PG_DB_PASSWORD=admin-pw-LEAK0 API_PG_DB_DATABASE=kodus_db RUNTIME_PG_PASSWORD=rt-pw-LEAK1 \
        RUNTIME_READER_PG_PASSWORD=reader-pw-LEAK2 RUNTIME_SECRETS_READER_PG_PASSWORD=secrets-pw-LEAK3 \
        RUNTIME_OPENBAO_PG_PASSWORD=openbao-pw-LEAK4 bash scripts/runtime/db-init.sh </dev/null
}
dbinit_roles >"$TMP/dbinit.log" 2>&1 || cat "$TMP/dbinit.log"
t "threat: a Runtime role's password is on psql's command line (visible in ps)" sh -c '
    [ -s "$0/psql-argv.log" ] && ! grep -n "LEAK" "$0/psql-argv.log"' "$TMP"
t "  ... psql reads each password with \\getenv" sh -c '
    for v in "pw_runtime RUNTIME_PG_PASSWORD" "pw_reader RUNTIME_READER_PG_PASSWORD" "pw_secrets RUNTIME_SECRETS_READER_PG_PASSWORD" "pw RUNTIME_OPENBAO_PG_PASSWORD"; do
        grep -Fx "\\getenv $v" "$0/psql-stdin.log" >/dev/null || { echo "no \\getenv $v"; cat "$0/psql-stdin.log"; exit 1; }
    done' "$TMP"

# --- backup: the AppRole secret-ids travel with the unseal key, not the dumps ---
mkdir -p "$TMP/dockerstub"
printf '#!/bin/sh\ncase " $* " in *" run "*) echo synthetic-dump ;; esac\nexit 0\n' >"$TMP/dockerstub/docker"
chmod 755 "$TMP/dockerstub/docker"
mkdir -p "$TMP/keys"
tm env PATH="$TMP/dockerstub:$PATH" ./scripts/runtime/backup.sh --out "$TMP/bko" --unseal-key-out "$TMP/keys/unseal.key" >"$TMP/backup.log" 2>&1 ||
    { echo "backup.sh failed:"; cat "$TMP/backup.log"; }
SECRET_IDS="openbao/server/api-secret-id openbao/server/hub-secret-id openbao/server/admin-secret-id"
t "threat: the state archive next to the vault dump holds the AppRole secret-ids and pgpass" sh -c '
    list=$(tar -tzf "$0/bko/runtime-state.tar.gz") || exit 1
    for f in $1 openbao/server/pgpass openbao/server/unseal.key; do
        printf "%s\n" "$list" | grep -E "(^|/)$f\$" >/dev/null && { echo "$f is in runtime-state.tar.gz"; exit 1; }
    done
    printf "%s\n" "$list" | grep -E "(^|/)secrets.env\$" >/dev/null' "$TMP" "$SECRET_IDS"
t "  ... they are written apart, next to the unseal key (0600)" sh -c '
    c="$0/keys/unseal.key.credentials.tar.gz"; [ -s "$c" ] && [ "$(ls -n "$c" | cut -c1-10)" = "-rw-------" ] || { ls -l "$0/keys"; exit 1; }
    list=$(tar -tzf "$c"); for f in $1; do printf "%s\n" "$list" | grep -E "(^|/)$f\$" >/dev/null || { echo "$f missing"; exit 1; }; done
    ! printf "%s\n" "$list" | grep -E "pgpass|unseal" >/dev/null' "$TMP" "$SECRET_IDS"
t "  ... restore puts them back from there (and writes the pgpass again)" sh -c '
    KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_STATE="$0/rs-ok" PATH="$0/dockerstub:$PATH" ./scripts/runtime/restore.sh --from "$0/bko" --unseal-key "$0/keys/unseal.key" >/dev/null 2>&1 || exit 1
    for f in $1; do cmp "runtime/state/$f" "$0/rs-ok/$f" || exit 1; done
    cmp runtime/state/openbao/server/unseal.key "$0/rs-ok/openbao/server/unseal.key" &&
    cmp runtime/state/openbao/server/pgpass "$0/rs-ok/openbao/server/pgpass"' "$TMP" "$SECRET_IDS"
mv "$TMP/keys/unseal.key.credentials.tar.gz" "$TMP/credentials.keep" 2>/dev/null || true
t "  ... and refuses to restore without them" fails_with "credentials" \
    env KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_STATE="$TMP/rs-nocred" PATH="$TMP/dockerstub:$PATH" ./scripts/runtime/restore.sh --from "$TMP/bko" --unseal-key "$TMP/keys/unseal.key"
mv "$TMP/credentials.keep" "$TMP/keys/unseal.key.credentials.tar.gz" 2>/dev/null || true
# After the first start the operator keeps the admin secret id offline, next to the unseal key.
mv runtime/state/openbao/server/admin-secret-id "$TMP/admin-secret-id.offline" 2>/dev/null || true
t "  ... a backup once the admin secret id is offline keeps the other secret ids" sh -c '
    KODUS_RUNTIME_TEST_MODE=1 PATH="$0/dockerstub:$PATH" ./scripts/runtime/backup.sh --out "$0/bko2" --unseal-key-out "$0/keys2/unseal.key" >/dev/null 2>&1 || exit 1
    list=$(tar -tzf "$0/keys2/unseal.key.credentials.tar.gz") || exit 1
    printf "%s\n" "$list" | grep -E "(^|/)openbao/server/hub-secret-id\$" >/dev/null && ! printf "%s\n" "$list" | grep -E "admin-secret-id" >/dev/null' "$TMP"
mv "$TMP/admin-secret-id.offline" runtime/state/openbao/server/admin-secret-id 2>/dev/null || true

# --- Postgres TLS: verify-full to an external Postgres, off only for the bundled one
regen >/dev/null 2>&1
./scripts/runtime/compose.sh config --format json >"$TMP/config.json" 2>/dev/null
t "  bundled Postgres: sslmode=disable, said explicitly" sh -c '
    grep -qx RUNTIME_PG_SSLMODE=disable runtime/state/settings.env &&
    grep -q "^RUNTIME_DATABASE_URL=postgres://.*@db_kodus_postgres:5432/kodus_runtime?sslmode=disable$" runtime/state/hub.env &&
    jq -e ".services[\"runtime-openbao\"].environment.PGSSLMODE == \"disable\"" "$1/config.json" >/dev/null' _ "$TMP"
cp .env "$TMP/env.keep"
sed -i.bak -e 's/^USE_LOCAL_DB=.*/USE_LOCAL_DB=false/' -e 's/^API_PG_DB_HOST=.*/API_PG_DB_HOST=pg.example.internal/' .env && rm -f .env.bak
regen >"$TMP/regen.log" 2>&1 || cat "$TMP/regen.log"
./scripts/runtime/compose.sh config --format json >"$TMP/config.json" 2>/dev/null
t "threat: OpenBao talks to an external Postgres without TLS (PGSSLMODE=disable)" sh -c '
    grep -qx RUNTIME_PG_SSLMODE=verify-full runtime/state/settings.env &&
    jq -e ".services[\"runtime-openbao\"].environment.PGSSLMODE == \"verify-full\"" "$1/config.json" >/dev/null' _ "$TMP"
t "threat: the Runtime's database URLs to an external Postgres carry no sslmode" sh -c '
    for f in hub.env runtime-worker.env product-api.env product-worker.env; do
        urls=$(grep -E "^RUNTIME_[A-Z_]*URL=postgres://" "runtime/state/$f") || continue
        printf "%s\n" "$urls" | grep -v "sslmode=verify-full" | grep . && { echo "in $f"; exit 1; }
    done
    grep -q "^RUNTIME_PRODUCT_SECRETS_READ_URL=.*sslmode=verify-full" runtime/state/hub.env'
t "threat: runtime-init sends the Postgres admin password without verifying the server" sh -c '
    jq -e ".services[\"runtime-init\"].environment.RUNTIME_INIT_PGSSLMODE == \"verify-full\"" "$1/config.json" >/dev/null &&
    grep -F "PGSSLROOTCERT" scripts/runtime/db-init.sh >/dev/null' _ "$TMP"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$TMP/pgca.key" -out "$TMP/pgca.pem" -subj /CN=pg-ca -days 2 >/dev/null 2>&1
install_check --hub-host runtime.example.internal --evidence-url https://runtime-evidence.example.internal --pg-ca-file "$TMP/pgca.pem" >"$TMP/regen.log" 2>&1 || cat "$TMP/regen.log"
./scripts/runtime/compose.sh config --format json >"$TMP/config.json" 2>/dev/null
t "  ... --pg-ca-file: the CA every client verifies the server with" sh -c '
    cmp "$1/pgca.pem" runtime/state/pki/pg-ca.pem &&
    grep -q "^RUNTIME_DATABASE_URL=.*sslmode=verify-full&sslrootcert=/runtime/pki/pg-ca.pem$" runtime/state/hub.env &&
    jq -e ".services[\"runtime-openbao\"].environment.PGSSLROOTCERT == \"/openbao/pg-ca.pem\"" "$1/config.json" >/dev/null &&
    jq -e "[.services[\"runtime-hub\",\"runtime-worker\",\"api\",\"worker\",\"runtime-openbao\",\"runtime-init\"].volumes[] | select(.source | endswith(\"/pki/pg-ca.pem\"))] | length == 6" "$1/config.json" >/dev/null' _ "$TMP"
cp "$TMP/env.keep" .env

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
