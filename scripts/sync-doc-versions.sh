#!/usr/bin/env bash
# scripts/sync-doc-versions.sh — rewrites the chart and Kodus versions that the
# docs pin in copy-paste commands, so a release does not leave them installing
# an old one. bump-app-version.yml runs it on every bump.
#
# Usage: ./scripts/sync-doc-versions.sh <chart version> <kodus version>
#        ./scripts/sync-doc-versions.sh 0.4.1 2.2.13
set -euo pipefail

CHART=${1:?chart version}
APP=${2:?kodus version}
SEMVER='[0-9]+\.[0-9]+\.[0-9]+'
for v in "$CHART" "$APP"; do
    [[ $v =~ ^$SEMVER$ ]] || { echo "not a version: $v" >&2; exit 1; }
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Portable in-place edit: BSD and GNU sed disagree on -i.
edit() {
    local file=$1 script=$2 tmp
    tmp=$(mktemp)
    sed -E "$script" "$file" > "$tmp" && cat "$tmp" > "$file"
    rm -f "$tmp"
}

for f in readme.md charts/README.md; do
    # helm install/cosign/gh attestation: charts/kodus --version X, charts/kodus:X
    edit "$f" "s#(charts/kodus( --version |:))$SEMVER#\1$CHART#g"
    # "chart `X` installs `Y`"
    edit "$f" "s#\`$SEMVER\` installs \`$SEMVER\`#\`$CHART\` installs \`$APP\`#g"
done

# The sample output of the version annotations.
edit charts/README.md "s#(kodus\.io/chart-version=)$SEMVER#\1$CHART#;s#(kodus\.io/app-version=)$SEMVER#\1$APP#;/kodus\.io\/services=/s#=$SEMVER#=$APP#g"

# "pin a real tag like `X`" / "(e.g. `X`)"
edit docs/compose.md "s#(pin a real tag like \`)$SEMVER#\1$APP#"
edit coolify/README.md "s#(Pin a release tag \(e\.g\. \`)$SEMVER#\1$APP#"
