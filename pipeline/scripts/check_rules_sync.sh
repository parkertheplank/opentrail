#!/usr/bin/env bash
# Fails when the Flutter-bundled public-lands ruleset copy has drifted from
# the pipeline source of truth (pipeline/rules/). Run in CI and before
# touching either file:
#   pipeline/scripts/check_rules_sync.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

pipeline_rules="pipeline/rules/us-public-lands-v1.json"
flutter_asset="app/flutter/assets/us-public-lands-v1.json"

for f in "$pipeline_rules" "$flutter_asset"; do
    if [[ ! -f $f ]]; then
        echo "error: missing $f" >&2
        exit 1
    fi
done

if ! cmp -s "$pipeline_rules" "$flutter_asset"; then
    echo "error: $flutter_asset differs from $pipeline_rules" >&2
    echo "The Flutter app bundles the pipeline ruleset as an asset; keep the" >&2
    echo "two copies identical: cp pipeline/rules/us-public-lands-v1.json \\" >&2
    echo "  app/flutter/assets/us-public-lands-v1.json" >&2
    exit 1
fi

echo "OK: $flutter_asset matches $pipeline_rules"
