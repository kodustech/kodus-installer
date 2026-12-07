# shellcheck shell=sh
# scripts/license-lib.sh: reads a Kodus self-hosted license key, for the
# installer's Kody Runtime scripts and the doctor (sourced, never run). POSIX
# sh: it runs under dash, bash 3.2 (macOS) and busybox.
#
# The key is a JWT (header.payload.signature). Its payload carries `plan`,
# `seats`, `features` and `exp`. Kody Runtime is a paid add-on: a key grants it
# only when `features` lists "kody-runtime" and the key has not expired; no
# plan and no catch-all (`all`) implies it (kodus-ai docs/runtime/licensing.md).
#
# The payload is decoded, not verified: the signature is the API's job, and the
# API is the real gate (an unlicensed organization gets 404 and cannot create a
# cell registration token). This check spares an honest admin a Runtime that
# would never serve. Nothing here prints the key.

KODUS_LICENSE_FEATURE=kody-runtime

# The keys stored through the app (Settings > License), one per organization:
# `<organization id>|<key>` per line. The API reads these first, then
# KODUS_LICENSE_KEY of its environment.
# shellcheck disable=SC2034 # read by the scripts that source this file
KODUS_LICENSE_DB_SQL="SELECT organization_id, COALESCE(\"configValue\"->>'key', \"configValue\" #>> '{}') FROM organization_parameters WHERE \"configKey\" = 'license_key'"

# _kodus_b64d: standard base64 on stdin, decoded on stdout (GNU, BSD, OpenSSL).
_kodus_b64d() {
    _kodus_in=$(cat)
    printf '%s' "$_kodus_in" | base64 -d 2>/dev/null && return 0
    printf '%s' "$_kodus_in" | base64 -D 2>/dev/null && return 0
    printf '%s\n' "$_kodus_in" | openssl base64 -d -A 2>/dev/null
}

# _kodus_date EPOCH: YYYY-MM-DD (UTC), GNU or BSD date.
_kodus_date() {
    date -u -d "@$1" +%Y-%m-%d 2>/dev/null || date -u -r "$1" +%Y-%m-%d 2>/dev/null || printf '%s' "$1"
}

# kodus_license_read KEY
#   Sets KODUS_LICENSE_STATE, one of
#     granted       lists kody-runtime and has not expired
#     not_granted   valid payload, no kody-runtime in `features`
#     expired       `exp` is in the past (whatever it lists)
#     malformed     not header.payload.signature with a JSON object payload
#     absent        empty
#   and KODUS_LICENSE_EXP (epoch seconds; empty when the key has none),
#   KODUS_LICENSE_EXPIRES (YYYY-MM-DD), KODUS_LICENSE_PLAN, KODUS_LICENSE_FEATURES
#   (comma list). Returns 0 only when granted. KODUS_LICENSE_NOW (epoch
#   seconds) replaces the clock, for tests.
kodus_license_read() {
    KODUS_LICENSE_STATE=absent KODUS_LICENSE_EXP='' KODUS_LICENSE_EXPIRES='' KODUS_LICENSE_PLAN='' KODUS_LICENSE_FEATURES=''
    _kodus_key=$(printf '%s' "${1:-}" | tr -d ' \t\r\n')
    [ -n "$_kodus_key" ] || return 1
    KODUS_LICENSE_STATE=malformed
    case "$_kodus_key" in
        *.*.*.*) unset _kodus_key; return 1 ;;
        ?*.?*.*) ;;
        *) unset _kodus_key; return 1 ;;
    esac
    _kodus_p=${_kodus_key#*.}
    _kodus_p=${_kodus_p%%.*}
    unset _kodus_key
    case "$_kodus_p" in *[!A-Za-z0-9_-]*) return 1 ;; esac
    case $((${#_kodus_p} % 4)) in
        1) return 1 ;;
        2) _kodus_p="$_kodus_p==" ;;
        3) _kodus_p="$_kodus_p=" ;;
    esac
    _kodus_json=$(printf '%s' "$_kodus_p" | tr '_-' '/+' | _kodus_b64d | tr -d '\r\n') || return 1
    _kodus_json=$(printf '%s' "$_kodus_json" | sed 's/^[[:space:]]*//')
    case "$_kodus_json" in '{'*'}'*) ;; *) return 1 ;; esac

    KODUS_LICENSE_PLAN=$(printf '%s' "$_kodus_json" | sed -n 's/.*"plan"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    KODUS_LICENSE_EXP=$(printf '%s' "$_kodus_json" | sed -n 's/.*"exp"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')
    # Only string entries of an array count, as in the API (entitlementsOf).
    KODUS_LICENSE_FEATURES=$(printf '%s' "$_kodus_json" | sed -n 's/.*"features"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p' |
        tr ',' '\n' | sed -n 's/^[[:space:]]*"\([^"]*\)"[[:space:]]*$/\1/p' | paste -s -d , -)
    unset _kodus_json _kodus_p
    [ -z "$KODUS_LICENSE_EXP" ] || KODUS_LICENSE_EXPIRES=$(_kodus_date "$KODUS_LICENSE_EXP")

    if [ -n "$KODUS_LICENSE_EXP" ] && [ "$KODUS_LICENSE_EXP" -lt "${KODUS_LICENSE_NOW:-$(date +%s)}" ]; then
        KODUS_LICENSE_STATE=expired
        return 1
    fi
    case ",$KODUS_LICENSE_FEATURES," in
        *",$KODUS_LICENSE_FEATURE,"*) KODUS_LICENSE_STATE=granted; return 0 ;;
    esac
    KODUS_LICENSE_STATE=not_granted
    return 1
}

# kodus_license_describe: one sentence on the last kodus_license_read, never the key.
kodus_license_describe() {
    case "$KODUS_LICENSE_STATE" in
        granted)
            if [ -n "$KODUS_LICENSE_EXPIRES" ]; then
                printf 'grants kody-runtime (plan %s, expires %s)' "${KODUS_LICENSE_PLAN:-unknown}" "$KODUS_LICENSE_EXPIRES"
            else
                printf 'grants kody-runtime (plan %s, no expiry date)' "${KODUS_LICENSE_PLAN:-unknown}"
            fi ;;
        not_granted)
            printf 'does not grant kody-runtime (features: %s; a plan or "all" does not include it)' "${KODUS_LICENSE_FEATURES:-none}" ;;
        expired) printf 'expired on %s' "$KODUS_LICENSE_EXPIRES" ;;
        malformed) printf 'cannot be read (not a Kodus license key)' ;;
        *) printf 'is not set' ;;
    esac
}

# kodus_license_env_key ENV_FILE: KODUS_LICENSE_KEY of a dotenv file (quotes removed).
kodus_license_env_key() {
    [ -f "$1" ] || return 0
    { grep -E '^[[:space:]]*(export[[:space:]]+)?KODUS_LICENSE_KEY=' "$1" || true; } | tail -n1 |
        sed -E 's/^[[:space:]]*(export[[:space:]]+)?KODUS_LICENSE_KEY=//; s/^"(.*)"[[:space:]]*$/\1/; s/^'"'"'(.*)'"'"'[[:space:]]*$/\1/'
}

# kodus_license_scan ENV_FILE [DB_KEYS]
#   Reads KODUS_LICENSE_KEY of ENV_FILE and each `<org id>|<key>` line of
#   DB_KEYS (the output of KODUS_LICENSE_DB_SQL). Prints one line per key found,
#   `<state>|<where>|<sentence>`, never the key. Returns 0 when a key grants
#   kody-runtime (call it in $(...) and read $?: no variable survives that).
kodus_license_scan() {
    KODUS_LICENSE_GRANTED=0
    _kodus_k=$(kodus_license_env_key "$1")
    if [ -n "$_kodus_k" ]; then
        kodus_license_read "$_kodus_k" && KODUS_LICENSE_GRANTED=1
        printf '%s|KODUS_LICENSE_KEY in %s|%s\n' "$KODUS_LICENSE_STATE" "$(basename "$1")" "$(kodus_license_describe)"
    fi
    if [ -n "${2:-}" ]; then
        _kodus_ifs=$IFS
        IFS='
'
        for _kodus_line in $2; do
            IFS=$_kodus_ifs
            _kodus_org=${_kodus_line%%|*}
            _kodus_k=${_kodus_line#*|}
            [ -n "$_kodus_k" ] && [ "$_kodus_k" != "$_kodus_line" ] || continue
            kodus_license_read "$_kodus_k" && KODUS_LICENSE_GRANTED=1
            printf '%s|key stored in the app for organization %s|%s\n' "$KODUS_LICENSE_STATE" "$_kodus_org" "$(kodus_license_describe)"
        done
        IFS=$_kodus_ifs
    fi
    unset _kodus_k _kodus_line _kodus_org _kodus_ifs
    [ "$KODUS_LICENSE_GRANTED" = 1 ]
}
