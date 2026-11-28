#!/usr/bin/env bash
# make-iconset.sh — regenerates App/Assets.xcassets/AppIcon.appiconset and docs/images/icon.png
# from Scripts/make-icon.swift.
#
#   Scripts/make-iconset.sh [dark|light|burst]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STYLE="${1:-dark}"
SET="$REPO_ROOT/App/Assets.xcassets/AppIcon.appiconset"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
MASTER="$TMP_DIR/icon-1024.png"

swift "$REPO_ROOT/Scripts/make-icon.swift" "$MASTER" "$STYLE"

mkdir -p "$SET" "$REPO_ROOT/docs/images"
cat > "$REPO_ROOT/App/Assets.xcassets/Contents.json" <<'JSON'
{
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON

images=""
for pt in 16 32 128 256 512; do
  for scale in 1 2; do
    px=$((pt * scale))
    suffix=""
    if [ "$scale" = 2 ]; then suffix="@2x"; fi
    name="icon_${pt}x${pt}${suffix}.png"
    sips -z "$px" "$px" "$MASTER" --out "$SET/$name" >/dev/null
    images+="    { \"idiom\" : \"mac\", \"scale\" : \"${scale}x\", \"size\" : \"${pt}x${pt}\", \"filename\" : \"$name\" },"$'\n'
  done
done

{
  echo '{'
  echo '  "images" : ['
  printf '%s' "${images%,$'\n'}"
  echo
  echo '  ],'
  echo '  "info" : { "author" : "xcode", "version" : 1 }'
  echo '}'
} > "$SET/Contents.json"

sips -z 256 256 "$MASTER" --out "$REPO_ROOT/docs/images/icon.png" >/dev/null
echo "Wrote $SET and docs/images/icon.png ($STYLE)."
