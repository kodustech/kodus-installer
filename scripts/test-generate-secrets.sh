#!/usr/bin/env bash
# scripts/test-generate-secrets.sh — tests generate-secrets.sh against
# .env files with and without trailing newlines.
#
# Usage: ./scripts/test-generate-secrets.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/kodus-generate-secrets-test.XXXXXX")
trap '[ -n "${KEEP_WORK:-}" ] || rm -rf "$WORK"' EXIT
failed=0

mkdir -p "$WORK/run/scripts"
cp "$ROOT/scripts/generate-secrets.sh" "$ROOT/scripts/schema-vars.sh" "$WORK/run/scripts/"

# shellcheck source=schema-vars.sh
. "$WORK/run/scripts/schema-vars.sh"

check_all_keys() {
    local name=$1 env_file=$2
    local entry key
    for entry in "${KODUS_AUTOGEN_SECRETS[@]}"; do
        key="${entry%%=*}"
        if ! grep -q "^${key}=.\+" "$env_file"; then
            failed=1
            echo "FAIL $name (missing key on its own line: $key)"
            cat "$env_file"
            return 1
        fi
    done
    return 0
}

# 1. .env without trailing newline and missing secrets
printf 'WEB_PORT=3000\nAPI_PG_DB_PASSWORD=hunter22' > "$WORK/run/.env"
code=0
(cd "$WORK/run" && ./scripts/generate-secrets.sh >"$WORK/out" 2>&1) || code=$?
if [ "$code" != 0 ]; then
    failed=1
    echo "FAIL no trailing newline (exit $code)"
    cat "$WORK/out"
elif check_all_keys 'no trailing newline' "$WORK/run/.env"; then
    # Ensure API_PG_DB_PASSWORD was not concatenated with another KEY=
    pg_line=$(grep '^API_PG_DB_PASSWORD=' "$WORK/run/.env")
    if [[ "$pg_line" == *"API_MG_DB_PASSWORD="* ]]; then
        failed=1
        echo "FAIL no trailing newline (API_PG_DB_PASSWORD concatenated: $pg_line)"
    else
        echo "ok   no trailing newline: appended keys start on their own line"
    fi
fi

# 2. .env with trailing newline: no extra blank lines added
printf 'WEB_PORT=3000\nAPI_PG_DB_PASSWORD=hunter22\n' > "$WORK/run/.env"
code=0
(cd "$WORK/run" && ./scripts/generate-secrets.sh >"$WORK/out" 2>&1) || code=$?
if [ "$code" != 0 ]; then
    failed=1
    echo "FAIL with trailing newline (exit $code)"
    cat "$WORK/out"
elif check_all_keys 'with trailing newline' "$WORK/run/.env"; then
    if grep -q '^$' "$WORK/run/.env"; then
        failed=1
        echo "FAIL with trailing newline (unexpected blank line inserted)"
        cat "$WORK/run/.env"
    else
        echo "ok   with trailing newline: no extra blank lines"
    fi
fi

# 3. Empty .env: no leading blank line
: > "$WORK/run/.env"
code=0
(cd "$WORK/run" && ./scripts/generate-secrets.sh >"$WORK/out" 2>&1) || code=$?
if [ "$code" != 0 ]; then
    failed=1
    echo "FAIL empty .env (exit $code)"
    cat "$WORK/out"
elif check_all_keys 'empty .env' "$WORK/run/.env"; then
    if [ -z "$(head -n1 "$WORK/run/.env")" ]; then
        failed=1
        echo "FAIL empty .env (unexpected leading blank line)"
        cat "$WORK/run/.env"
    else
        echo "ok   empty .env: no leading blank line"
    fi
fi

exit "$failed"
