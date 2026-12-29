#!/usr/bin/env bash
set -euo pipefail

# Production Developer ID signing, notarization, and stapling script (PRD Section 4.4).
# Requires:
#   DEVELOPER_ID_APP="Developer ID Application: Your Org (TEAMID)"
#   ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID
# Optional (for native macOS WebAuthn / Passkeys once approved by Apple):
#   KESTREL_PROVISION_PROFILE="/path/to/Kestrel_Developer_ID.provisionprofile"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(awk -F'"' '/^version = / { print $2; exit }' "$ROOT/Cargo.toml")"
APP="$ROOT/dist/Kestrel.app"
DMG="$ROOT/dist/Kestrel-${VERSION}-arm64.dmg"

: "${DEVELOPER_ID_APP:?Set DEVELOPER_ID_APP environment variable}"
: "${ASC_KEY_PATH:?Set ASC_KEY_PATH environment variable}"
: "${ASC_KEY_ID:?Set ASC_KEY_ID environment variable}"
: "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID environment variable}"

APP_ENTITLEMENTS="$ROOT/Resources/Kestrel.entitlements"
TEMP_ENT=""
cleanup() {
  [ -n "${TEMP_ENT:-}" ] && rm -f "$TEMP_ENT"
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
    rm -f "$PROFILE_PLIST"
    echo "FAIL: Provisioning profile does not grant com.apple.developer.web-browser.public-key-credential." >&2
    exit 1
  fi
  APP_ID="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$PROFILE_PLIST")"
  TEAM_ID="$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "$PROFILE_PLIST")"
  rm -f "$PROFILE_PLIST"

  cp "$ROOT/Resources/Kestrel.passkeys.entitlements" "$TEMP_ENT"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $APP_ID" "$TEMP_ENT" >/dev/null
  /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$TEMP_ENT" >/dev/null
  cp "$KESTREL_PROVISION_PROFILE" "$APP/Contents/embedded.provisionprofile"
  APP_ENTITLEMENTS="$TEMP_ENT"
  echo "Embedded provisioning profile with WebAuthn Passkey entitlement ($APP_ID)."
else
  rm -f "$APP/Contents/embedded.provisionprofile"
fi

echo "Signing with Developer ID & Hardened Runtime..."
codesign --force --options runtime --timestamp \
  --sign "$DEVELOPER_ID_APP" "$APP/Contents/Frameworks/libkestrel_core.dylib"

codesign --force --options runtime --timestamp \
  --entitlements "$ROOT/Resources/Kestrel.entitlements" \
  --sign "$DEVELOPER_ID_APP" "$APP/Contents/MacOS/kestrel"

codesign --force --options runtime --timestamp \
  --entitlements "$APP_ENTITLEMENTS" \
  --sign "$DEVELOPER_ID_APP" "$APP"

"$ROOT/scripts/make-dmg.sh"

echo "Submitting to Apple notarytool..."
xcrun notarytool submit "$DMG" \
  --key "$ASC_KEY_PATH" \
  --key-id "$ASC_KEY_ID" \
  --issuer "$ASC_ISSUER_ID" \
  --wait

echo "Stapling tickets..."
xcrun stapler staple "$APP"
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"
echo "Notarization complete."
