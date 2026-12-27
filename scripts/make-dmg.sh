#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Kestrel.app"
DMG="$ROOT/dist/Kestrel-0.1.0-arm64.dmg"

if [ ! -d "$APP" ]; then
  echo "Building Kestrel.app first..."
  "$ROOT/scripts/build-app.sh"
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/Kestrel.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
hdiutil create -volname "Kestrel" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

echo "DMG created:"
ls -lh "$DMG"
