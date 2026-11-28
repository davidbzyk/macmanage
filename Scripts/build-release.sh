#!/usr/bin/env bash
# build-release.sh — local Release build, signed with the Developer ID from project.yml.
#
# Output:
#   build/MacManage.app          — Release, Developer ID signed, hardened runtime
#   build/MacManage-<arch>.zip   — the same app zipped for copying to another Mac
#                                  (<arch> is "universal" for a fat binary, else the single arch)
#
# Not notarized. For personal installs: cp -R build/MacManage.app /Applications/
# On a different Mac, first launch needs right-click → Open (or xattr -d com.apple.quarantine).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

BUILD_DIR="$REPO_ROOT/build"
DERIVED="$BUILD_DIR/DerivedData"
PRODUCT="$DERIVED/Build/Products/Release/MacManage.app"
APP_OUT="$BUILD_DIR/MacManage.app"

echo "==> xcodegen generate"
xcodegen generate --quiet

echo "==> xcodebuild Release"
xcodebuild -project macmanage.xcodeproj -scheme MacManage -configuration Release \
  -destination 'platform=macOS' -derivedDataPath "$DERIVED" build -quiet

echo "==> stage $APP_OUT"
rm -rf "$APP_OUT" "$BUILD_DIR"/MacManage-*.zip
ditto "$PRODUCT" "$APP_OUT"

ARCHS="$(lipo -archs "$APP_OUT/Contents/MacOS/MacManage")"
case "$ARCHS" in *" "*) ARCH_TAG=universal ;; *) ARCH_TAG="$ARCHS" ;; esac
ZIP_OUT="$BUILD_DIR/MacManage-$ARCH_TAG.zip"

echo "==> verify signature"
codesign --verify --deep --strict "$APP_OUT"
codesign -dvv "$APP_OUT" 2>&1 | grep -E '^(Authority=Developer ID|TeamIdentifier)'

echo "==> zip $ZIP_OUT"
ditto -c -k --keepParent "$APP_OUT" "$ZIP_OUT"

echo "==> done"
echo "    app: $APP_OUT"
echo "    zip: $ZIP_OUT"
