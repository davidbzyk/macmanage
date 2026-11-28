#!/usr/bin/env bash
# sign-and-notarize.sh — notarize and staple build/MacManage.app. Run after build-release.sh,
# before build-dmg.sh. Release-only: CI must not call it (use sign-and-notarize-dryrun.sh).
#
# NOTARY_PROFILE names the notarytool keychain profile (default "notarytool-profile"), created once with
#   xcrun notarytool store-credentials notarytool-profile --apple-id <apple id> --team-id 8QFRX3LKFF

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$REPO_ROOT/build/MacManage.app"
PROFILE="${NOTARY_PROFILE:-notarytool-profile}"

[ -d "$APP" ] || { echo "error: $APP not found; run Scripts/build-release.sh first" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
if codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q "get-task-allow"; then
  echo "error: $APP has the debug get-task-allow entitlement, which notarization rejects" >&2
  exit 1
fi

ZIP="$(mktemp -d)/MacManage.zip"
trap 'rm -rf "$(dirname "$ZIP")"' EXIT
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> notarize $APP (profile $PROFILE)"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait

echo "==> staple and assess"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute -vv "$APP"

echo "==> done"
