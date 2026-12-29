#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "1/4 Building Rust workspace (release: shared libkestrel_core.dylib + thin kestrel CLI)..."
rm -f "$ROOT/target/release/libkestrel_core.a"
MACOSX_DEPLOYMENT_TARGET=15.4 cargo build --release -p kestrel-core
MACOSX_DEPLOYMENT_TARGET=15.4 cargo build --release -p kestrel-cli

echo "2/4 Building Swift 6 native macOS app (KestrelApp, -Osize)..."
rm -f "$(swift build -c release --show-bin-path 2>/dev/null || true)/KestrelApp"
swift build -c release -Xswiftc -Osize

SWIFT_BIN="$(swift build -c release --show-bin-path)/KestrelApp"
DYLIB_BIN="$ROOT/target/release/libkestrel_core.dylib"
CLI_BIN="$ROOT/target/release/kestrel"
APP_DIR="$ROOT/dist/Kestrel.app"

echo "3/4 Assembling Kestrel.app bundle..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" "$APP_DIR/Contents/Resources/web" "$APP_DIR/Contents/Resources/extensions"

if [ ! -f "$ROOT/Resources/AppIcon.icns" ]; then
  python3 "$ROOT/scripts/make-icon.py"
fi
cp "$ROOT/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$DYLIB_BIN" "$APP_DIR/Contents/Frameworks/libkestrel_core.dylib"
cp "$SWIFT_BIN" "$APP_DIR/Contents/MacOS/KestrelApp"
cp "$CLI_BIN" "$APP_DIR/Contents/MacOS/kestrel"
cp "$ROOT/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
cp -R "$ROOT/Resources/web/"* "$APP_DIR/Contents/Resources/web/"
if [ -d "$ROOT/Resources/extensions" ]; then
  cp -R "$ROOT/Resources/extensions/"* "$APP_DIR/Contents/Resources/extensions/"
fi
chmod +x "$APP_DIR/Contents/MacOS/KestrelApp" "$APP_DIR/Contents/MacOS/kestrel" "$APP_DIR/Contents/Frameworks/libkestrel_core.dylib"
install_name_tool -id "@rpath/libkestrel_core.dylib" "$APP_DIR/Contents/Frameworks/libkestrel_core.dylib"
# Ensure @executable_path/../Frameworks is present and strip any build-machine LC_RPATH entries.
if ! otool -l "$APP_DIR/Contents/MacOS/KestrelApp" | grep -q "@executable_path/../Frameworks"; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_DIR/Contents/MacOS/KestrelApp"
fi
while IFS= read -r rpath; do
  case "$rpath" in
    /Library/Developer/*|"$ROOT/target/release")
      install_name_tool -delete_rpath "$rpath" "$APP_DIR/Contents/MacOS/KestrelApp"
      ;;
  esac
done < <(otool -l "$APP_DIR/Contents/MacOS/KestrelApp" | awk '/cmd LC_RPATH/{f=1} f && /path /{print $2; f=0}')
if otool -l "$APP_DIR/Contents/MacOS/kestrel" | grep -q "$ROOT/target/release"; then
  install_name_tool -delete_rpath "$ROOT/target/release" "$APP_DIR/Contents/MacOS/kestrel"
fi
# Archive debug symbols outside the .app bundle so release crashes stay symbolicated without bloating dist/.app.
DSYM_DIR="$ROOT/dist/dSYM"
rm -rf "$DSYM_DIR"
mkdir -p "$DSYM_DIR"
if ! dsymutil "$APP_DIR/Contents/MacOS/KestrelApp" -o "$DSYM_DIR/KestrelApp.dSYM"; then
  echo "WARNING: dsymutil failed for KestrelApp" >&2
fi
if ! dsymutil "$APP_DIR/Contents/Frameworks/libkestrel_core.dylib" -o "$DSYM_DIR/libkestrel_core.dylib.dSYM"; then
  echo "WARNING: dsymutil failed for libkestrel_core.dylib" >&2
fi
strip "$APP_DIR/Contents/MacOS/KestrelApp"
strip -x "$APP_DIR/Contents/Frameworks/libkestrel_core.dylib"

if [ -n "${KESTREL_SIGN_IDENTITY:-}" ] && [ -n "${KESTREL_PROVISION_PROFILE:-}" ]; then
  echo "4/4 Signing with provided identity & provisioning profile (native Passkeys enabled)..."
  if [ ! -f "$KESTREL_PROVISION_PROFILE" ]; then
    echo "FAIL: KESTREL_PROVISION_PROFILE not found: $KESTREL_PROVISION_PROFILE" >&2
    exit 1
  fi
  PROFILE_PLIST="$(mktemp -t kestrel-profile.XXXXXX.plist)"
  SIGNED_ENT="$(mktemp -t kestrel-passkeys-ent.XXXXXX.plist)"
  trap 'rm -f "$PROFILE_PLIST" "$SIGNED_ENT"' EXIT
  security cms -D -i "$KESTREL_PROVISION_PROFILE" > "$PROFILE_PLIST"
  HAS_PKC="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.web-browser.public-key-credential" "$PROFILE_PLIST" 2>/dev/null || echo "false")"
  if [ "$HAS_PKC" != "true" ]; then
    echo "FAIL: Provisioning profile does not grant com.apple.developer.web-browser.public-key-credential." >&2
    exit 1
  fi
  APP_ID="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$PROFILE_PLIST")"
  TEAM_ID="$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "$PROFILE_PLIST")"
  cp "$ROOT/Resources/Kestrel.passkeys.entitlements" "$SIGNED_ENT"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $APP_ID" "$SIGNED_ENT" >/dev/null
  /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$SIGNED_ENT" >/dev/null
  cp "$KESTREL_PROVISION_PROFILE" "$APP_DIR/Contents/embedded.provisionprofile"
  codesign --force --options runtime --sign "$KESTREL_SIGN_IDENTITY" "$APP_DIR/Contents/Frameworks/libkestrel_core.dylib"
  codesign --force --options runtime --entitlements "$ROOT/Resources/Kestrel.entitlements" --sign "$KESTREL_SIGN_IDENTITY" "$APP_DIR/Contents/MacOS/kestrel"
  codesign --force --options runtime --entitlements "$SIGNED_ENT" --sign "$KESTREL_SIGN_IDENTITY" "$APP_DIR"
  rm -f "$PROFILE_PLIST" "$SIGNED_ENT"
  trap - EXIT
else
  echo "4/4 Ad-hoc signing with Hardened Runtime & minimal entitlements..."
  # Ad-hoc (--sign -) builds carry no Team ID, so macOS Library Validation blocks loading our own
  # bundled libkestrel_core.dylib under --options runtime unless allowed solely for local ad-hoc runs.
  # Production Developer ID builds (scripts/notarize.sh) use Resources/Kestrel.entitlements strictly.
  ADHOC_ENT="$(mktemp -t kestrel-adhoc-ent.XXXXXX.plist)"
  trap 'rm -f "$ADHOC_ENT"' EXIT
  cp "$ROOT/Resources/Kestrel.entitlements" "$ADHOC_ENT"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "$ADHOC_ENT" >/dev/null
  codesign --force --options runtime --sign - "$APP_DIR/Contents/Frameworks/libkestrel_core.dylib"
  codesign --force --options runtime --entitlements "$ADHOC_ENT" --sign - "$APP_DIR/Contents/MacOS/kestrel"
  codesign --force --options runtime --entitlements "$ADHOC_ENT" --sign - "$APP_DIR"
  rm -f "$ADHOC_ENT"
  trap - EXIT
fi

echo ""
echo "Bundle complete:"
du -sh "$APP_DIR"
ls -lh "$APP_DIR/Contents/MacOS/" "$APP_DIR/Contents/Frameworks/"
