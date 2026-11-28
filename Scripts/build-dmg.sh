#!/usr/bin/env bash
# build-dmg.sh — package the notarized build/MacManage.app into build/MacManage-<version>.dmg.
# Run after sign-and-notarize.sh. The DMG holds the app and an /Applications link to drag it onto.
#
# The DMG is signed with the app's own Developer ID, then notarized and stapled, so it opens on any Mac
# without a Gatekeeper warning. NOTARY_PROFILE is the same keychain profile sign-and-notarize.sh uses.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$REPO_ROOT/build"
APP="$BUILD_DIR/MacManage.app"
PROFILE="${NOTARY_PROFILE:-notarytool-profile}"

[ -d "$APP" ] || { echo "error: $APP not found; run Scripts/build-release.sh first" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
xcrun stapler validate -q "$APP" \
  || { echo "error: $APP is not notarized; run Scripts/sign-and-notarize.sh first" >&2; exit 1; }

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
IDENTITY="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p' | head -1)"
[ -n "$IDENTITY" ] || { echo "error: $APP is not signed with a Developer ID" >&2; exit 1; }
DMG="$BUILD_DIR/MacManage-$VERSION.dmg"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/MacManage.app"
ln -s /Applications "$STAGE/Applications"

echo "==> hdiutil create $DMG"
rm -f "$DMG"
hdiutil create -quiet -volname "MacManage $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"

echo "==> sign and verify"
codesign --sign "$IDENTITY" --timestamp "$DMG"
codesign --verify "$DMG"
hdiutil verify -quiet "$DMG"

echo "==> notarize $DMG (profile $PROFILE)"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait

echo "==> staple and assess"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature -vv "$DMG"

echo "==> done"
echo "    dmg: $DMG"
