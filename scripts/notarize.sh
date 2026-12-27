#!/usr/bin/env bash
set -euo pipefail

# Production Developer ID signing, notarization, and stapling script (PRD Section 4.4).
# Requires:
#   DEVELOPER_ID_APP="Developer ID Application: Your Org (TEAMID)"
#   ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Kestrel.app"
DMG="$ROOT/dist/Kestrel-0.1.0-arm64.dmg"

: "${DEVELOPER_ID_APP:?Set DEVELOPER_ID_APP environment variable}"
: "${ASC_KEY_PATH:?Set ASC_KEY_PATH environment variable}"
: "${ASC_KEY_ID:?Set ASC_KEY_ID environment variable}"
: "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID environment variable}"

echo "Signing with Developer ID & Hardened Runtime..."
codesign --force --options runtime --timestamp \
  --sign "$DEVELOPER_ID_APP" "$APP/Contents/Frameworks/libkestrel_core.dylib"

codesign --force --options runtime --timestamp \
  --entitlements "$ROOT/Resources/Kestrel.entitlements" \
  --sign "$DEVELOPER_ID_APP" "$APP/Contents/MacOS/kestrel"

codesign --force --options runtime --timestamp \
  --entitlements "$ROOT/Resources/Kestrel.entitlements" \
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
