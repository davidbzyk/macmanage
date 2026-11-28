#!/usr/bin/env bash
# sign-and-notarize-dryrun.sh — CI-gated configuration validation.
# Checks the source Info.plist and entitlements file; it does not build, sign or notarize
# anything and never contacts Apple's notary service.
#
# Checks:
#   1. App/Info.plist has the required usage-description keys and LSMinimumSystemVersion.
#   2. App/MacManage.entitlements exists and does not enable the App Sandbox.
#
# Safe to run on every commit.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "==> Checking Info.plist required keys and the entitlements file (no build, no signing)."

INFO_PLIST="$REPO_ROOT/App/Info.plist"
ENTITLEMENTS="$REPO_ROOT/App/MacManage.entitlements"

if [[ ! -f "$INFO_PLIST" ]]; then
    echo "FAIL: Info.plist not found at $INFO_PLIST"
    exit 1
fi

REQUIRED_KEYS=(
    "NSDesktopFolderUsageDescription"
    "NSDocumentsFolderUsageDescription"
    "NSDownloadsFolderUsageDescription"
    "NSRemovableVolumesUsageDescription"
    "NSNetworkVolumesUsageDescription"
    "LSMinimumSystemVersion"
)
for key in "${REQUIRED_KEYS[@]}"; do
    if ! /usr/libexec/PlistBuddy -c "Print :$key" "$INFO_PLIST" >/dev/null 2>&1; then
        echo "FAIL: Info.plist missing required key: $key"
        exit 1
    fi
done
echo "PASS: Info.plist contains all required keys"

if [[ ! -f "$ENTITLEMENTS" ]]; then
    echo "FAIL: Entitlements file not found at $ENTITLEMENTS"
    exit 1
fi
if /usr/libexec/PlistBuddy -c "Print :com.apple.security.app-sandbox" "$ENTITLEMENTS" >/dev/null 2>&1; then
    echo "FAIL: Entitlements file declares the app-sandbox key (the app is distributed non-sandboxed with Developer ID)"
    exit 1
fi
echo "PASS: Entitlements file is non-sandboxed as expected"

echo "==> Dryrun OK"
exit 0
