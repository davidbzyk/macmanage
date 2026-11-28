#!/usr/bin/env bash
# check-color-discipline.sh — CI invariant: no hardcoded Color.black / Color.white /
# Color(red:) / Color(.sRGB ...) literals in App/Views/. Use semantic colors so dark mode
# adapts correctly. The ColorPalette in Packages/Visualization is the exception — it
# constructs colors from hue values, which is intentional.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

violations=$(
  grep -rn --include="*.swift" \
    -e 'Color\.black' \
    -e 'Color\.white' \
    -e 'Color(red:' \
    -e 'Color(\.sRGB' \
    "$REPO_ROOT/App/Views" \
    2>/dev/null || true
)

if [[ -n "$violations" ]]; then
    echo "FAIL: hardcoded color literals found in App/Views/. Use semantic colors:"
    echo "$violations"
    exit 1
fi

echo "PASS: no hardcoded Color.black/Color.white literals in App/Views/"
