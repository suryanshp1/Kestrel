#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "1/4 Building Rust workspace (release: libkestrel_core.a + kestrel CLI)..."
MACOSX_DEPLOYMENT_TARGET=15.4 cargo build --release --workspace

echo "2/4 Building Swift 6 native macOS app (KestrelApp)..."
swift build -c release

SWIFT_BIN="$(swift build -c release --show-bin-path)/KestrelApp"
CLI_BIN="$ROOT/target/release/kestrel"
APP_DIR="$ROOT/dist/Kestrel.app"

echo "3/4 Assembling Kestrel.app bundle..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/web" "$APP_DIR/Contents/Resources/extensions"

if [ ! -f "$ROOT/Resources/AppIcon.icns" ]; then
  python3 "$ROOT/scripts/make-icon.py"
fi
cp "$ROOT/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$SWIFT_BIN" "$APP_DIR/Contents/MacOS/KestrelApp"
cp "$CLI_BIN" "$APP_DIR/Contents/MacOS/kestrel"
cp "$ROOT/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
cp -R "$ROOT/Resources/web/"* "$APP_DIR/Contents/Resources/web/"
if [ -d "$ROOT/Resources/extensions" ]; then
  cp -R "$ROOT/Resources/extensions/"* "$APP_DIR/Contents/Resources/extensions/"
fi
chmod +x "$APP_DIR/Contents/MacOS/KestrelApp" "$APP_DIR/Contents/MacOS/kestrel"
strip -x "$APP_DIR/Contents/MacOS/KestrelApp"

echo "4/4 Ad-hoc signing with Hardened Runtime & minimal entitlements..."
codesign --force --options runtime --entitlements "$ROOT/Resources/Kestrel.entitlements" --sign - "$APP_DIR/Contents/MacOS/kestrel"
codesign --force --options runtime --entitlements "$ROOT/Resources/Kestrel.entitlements" --sign - "$APP_DIR"

echo ""
echo "Bundle complete:"
du -sh "$APP_DIR"
ls -lh "$APP_DIR/Contents/MacOS/"
