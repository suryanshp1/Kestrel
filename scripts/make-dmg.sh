#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(awk -F'"' '/^version = / { print $2; exit }' "$ROOT/Cargo.toml")"
APP="$ROOT/dist/Kestrel.app"
OUT_DIR="$ROOT/dist"
DMG_NAME="Kestrel-${VERSION}-arm64.dmg"
DMG="$OUT_DIR/$DMG_NAME"
SIGN_IDENTITY="${APPLE_SIGNING_IDENTITY:-${DEVELOPER_ID_APP:-}}"
[[ -z "${SIGN_IDENTITY//[[:space:]]/}" ]] && SIGN_IDENTITY=""

if [ ! -d "$APP" ]; then
  echo "Building Kestrel.app first..."
  "$ROOT/scripts/build-app.sh"
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Kestrel.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG" "$DMG.sha256"
hdiutil create -volname "Kestrel" -srcfolder "$STAGE" -ov \
  -format UDZO -imagekey zlib-level=9 "$DMG" >/dev/null

if [ -n "$SIGN_IDENTITY" ]; then
  echo "Signing DMG with Developer ID..."
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
fi

(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
echo "DMG:    $DMG ($(du -sh "$DMG" | awk '{print $1}'))"
echo "SHA256: $(cat "${DMG}.sha256")"
