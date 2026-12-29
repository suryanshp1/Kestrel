#!/usr/bin/env bash
set -euo pipefail

# Production Developer ID signing, notarization, and stapling script.
# Standard env vars (aligned with DiskForge / Slipstream / Lumen):
#   APPLE_SIGNING_IDENTITY="Developer ID Application: Your Org (TEAMID)"  (or legacy DEVELOPER_ID_APP)
#   APPLE_API_KEY_P8_PATH="/path/to/AuthKey.p8"                           (or legacy ASC_KEY_PATH)
#   APPLE_API_KEY_ID="..."                                                (or legacy ASC_KEY_ID)
#   APPLE_API_ISSUER="..."                                                (or legacy ASC_ISSUER_ID)
# Optional (for native macOS WebAuthn / Passkeys once approved by Apple):
#   KESTREL_PROVISION_PROFILE="/path/to/Kestrel_Developer_ID.provisionprofile"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(awk -F'"' '/^version = / { print $2; exit }' "$ROOT/Cargo.toml")"
APP="$ROOT/dist/Kestrel.app"
OUT_DIR="$ROOT/dist"
DMG_NAME="Kestrel-${VERSION}-arm64.dmg"
DMG="$OUT_DIR/$DMG_NAME"

SIGN_IDENTITY="${APPLE_SIGNING_IDENTITY:-${DEVELOPER_ID_APP:-}}"
API_KEY_PATH="${APPLE_API_KEY_P8_PATH:-${ASC_KEY_PATH:-}}"
API_KEY_ID="${APPLE_API_KEY_ID:-${ASC_KEY_ID:-}}"
API_ISSUER="${APPLE_API_ISSUER:-${ASC_ISSUER_ID:-}}"

: "${SIGN_IDENTITY:?Set APPLE_SIGNING_IDENTITY (or DEVELOPER_ID_APP)}"
: "${API_KEY_PATH:?Set APPLE_API_KEY_P8_PATH (or ASC_KEY_PATH)}"
: "${API_KEY_ID:?Set APPLE_API_KEY_ID (or ASC_KEY_ID)}"
: "${API_ISSUER:?Set APPLE_API_ISSUER (or ASC_ISSUER_ID)}"

APP_ENTITLEMENTS="$ROOT/Resources/Kestrel.entitlements"
TEMP_ENT=""
PROFILE_PLIST=""
cleanup() {
  [ -n "${TEMP_ENT:-}" ] && rm -f "$TEMP_ENT"
  [ -n "${PROFILE_PLIST:-}" ] && rm -f "$PROFILE_PLIST"
}
trap cleanup EXIT

if [ -n "${KESTREL_PROVISION_PROFILE:-}" ]; then
  if [ ! -f "$KESTREL_PROVISION_PROFILE" ]; then
    echo "FAIL: KESTREL_PROVISION_PROFILE not found: $KESTREL_PROVISION_PROFILE" >&2
    exit 1
  fi
  PROFILE_PLIST="$(mktemp -t kestrel-profile.XXXXXX.plist)"
  TEMP_ENT="$(mktemp -t kestrel-passkeys-ent.XXXXXX.plist)"
  security cms -D -i "$KESTREL_PROVISION_PROFILE" > "$PROFILE_PLIST"
  HAS_PKC="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.web-browser.public-key-credential" "$PROFILE_PLIST" 2>/dev/null || echo "false")"
  if [ "$HAS_PKC" != "true" ]; then
    echo "FAIL: Provisioning profile does not grant com.apple.developer.web-browser.public-key-credential." >&2
    exit 1
  fi
  APP_ID="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$PROFILE_PLIST")"
  TEAM_ID="$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "$PROFILE_PLIST")"

  cp "$ROOT/Resources/Kestrel.passkeys.entitlements" "$TEMP_ENT"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $APP_ID" "$TEMP_ENT" >/dev/null
  /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$TEMP_ENT" >/dev/null
  cp "$KESTREL_PROVISION_PROFILE" "$APP/Contents/embedded.provisionprofile"
  APP_ENTITLEMENTS="$TEMP_ENT"
  echo "Embedded provisioning profile with WebAuthn Passkey entitlement ($APP_ID)."
else
  rm -f "$APP/Contents/embedded.provisionprofile"
fi

echo "Signing Kestrel.app inside-out with Developer ID & Hardened Runtime..."
codesign --force --options runtime --timestamp \
  --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/libkestrel_core.dylib"

codesign --force --options runtime --timestamp \
  --entitlements "$ROOT/Resources/Kestrel.entitlements" \
  --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/kestrel"

codesign --force --options runtime --timestamp \
  --entitlements "$APP_ENTITLEMENTS" \
  --sign "$SIGN_IDENTITY" "$APP"

codesign --verify --strict --verbose=2 "$APP"
if codesign -d --entitlements - "$APP" 2>/dev/null | grep -q "disable-library-validation"; then
  echo "FAIL: disable-library-validation must not be present in Developer ID builds." >&2
  exit 1
fi

APPLE_SIGNING_IDENTITY="$SIGN_IDENTITY" "$ROOT/scripts/make-dmg.sh"

echo "Submitting DMG to Apple notarytool..."
xcrun notarytool submit "$DMG" \
  --key "$API_KEY_PATH" \
  --key-id "$API_KEY_ID" \
  --issuer "$API_ISSUER" \
  --wait

echo "Stapling notarization ticket to DMG..."
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -vv "$DMG"

# Stapling modifies the DMG bytes, so regenerate SHA-256 strictly afterward.
(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
echo "SHA256 (post-staple): $(cat "${DMG}.sha256")"
echo "Notarization complete."
