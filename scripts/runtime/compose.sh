#!/usr/bin/env bash
# docker compose over docker-compose.yml + docker-compose.runtime.yml with the
# `runtime` profile and the settings scripts/runtime/install.sh generated.
#   scripts/runtime/compose.sh ps
#   scripts/runtime/compose.sh logs -f runtime-hub
# up, start, restart and create need a license key that grants kody-runtime
# (docs/runtime.md, License; KODUS_RUNTIME_SKIP_LICENSE_CHECK=1 skips it).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
for arg in "$@"; do
    case "$arg" in
        -*) continue ;;
        up | start | restart | create) rt_license_require ;;
    esac
    break
done
rt_compose "$@"
