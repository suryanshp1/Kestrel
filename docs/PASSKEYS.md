# Enabling Native macOS Passkeys (WebAuthn) in Kestrel

## Why Passkeys Are Blocked in Ad-Hoc Builds

On macOS 15+, Apple restricts WebAuthn / passkey prompts for arbitrary domains (like `accounts.google.com`) inside `WKWebView` and `ASAuthorizationController` to binaries that carry the **managed capability entitlement**:

```xml
<key>com.apple.developer.web-browser.public-key-credential</key>
<true/>
```

Because ad-hoc builds (`Signature=adhoc`, `TeamIdentifier=not set`) cannot embed an Apple-issued provisioning profile, macOS rejects every passkey call with `NotAllowedError` / `AuthorizationError code=1004` (and AMFI kills any ad-hoc binary that declares the entitlement directly).

Kestrel already detects this at runtime via `KestrelPasskeySupport.hasBrowserPasskeyEntitlement` in [WebScripts.swift](../Sources/KestrelApp/WebScripts.swift). When the entitlement is absent, Kestrel aligns `PublicKeyCredential.getClientCapabilities()` to `false` and offers a fallback sheet (**Don't show again for `<host>`** + **Open in Default Browser**). The moment Kestrel is signed with the entitlement below, that shim **automatically turns itself off**.

---

## Step-by-Step Setup

### 1. Enroll & Create Signing Identity
1. Enroll in the [Apple Developer Program](https://developer.apple.com/programs/).
2. Create a **Developer ID Application** certificate (for direct DMG distribution) or **Apple Development** certificate (for local testing) and install it in your login Keychain.
3. Verify it appears locally:
   ```bash
   security find-identity -v -p codesigning
   ```

### 2. Register App ID & Request Apple's Managed Capability
1. Open **Apple Developer → Certificates, Identifiers & Profiles → Identifiers**.
2. Create/select the explicit App ID: `dev.kestrel.browser`.
3. Under **Additional Capabilities**, request **Web Browser Public Key Credential Requests** (`com.apple.developer.web-browser.public-key-credential`).
4. Describe Kestrel as a native macOS web browser (URL bar, tabs, navigation, WebKit engine). Wait for Apple approval (status changes from *Submitted* to *Enabled*).

### 3. Generate Provisioning Profile
1. Create a **Developer ID Application** (macOS) provisioning profile tied to `dev.kestrel.browser` with the approved capability enabled.
2. Download it locally, e.g. `~/Downloads/Kestrel_Developer_ID.provisionprofile`.
3. Verify the profile actually contains the entitlement:
   ```bash
   security cms -D -i ~/Downloads/Kestrel_Developer_ID.provisionprofile | grep -A1 public-key-credential
   ```

### 4. Build, Sign & Verify (Already Pre-Wired)
- **Local signed build (no notarization yet):**
  ```bash
  KESTREL_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
  KESTREL_PROVISION_PROFILE="$HOME/Downloads/Kestrel_Developer_ID.provisionprofile" \
  ./scripts/build-app.sh
  ```
- **Production signed + notarized DMG:**
  ```bash
  DEVELOPER_ID_APP="Developer ID Application: Your Name (TEAMID)" \
  KESTREL_PROVISION_PROFILE="$HOME/Downloads/Kestrel_Developer_ID.provisionprofile" \
  ASC_KEY_PATH="/path/to/AuthKey_XXXXXX.p8" \
  ASC_KEY_ID="XXXXXX" \
  ASC_ISSUER_ID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" \
  ./scripts/notarize.sh
  ```

Both scripts validate the provisioning profile before signing, embed `Contents/embedded.provisionprofile`, and inject `com.apple.application-identifier`, `com.apple.developer.team-identifier`, and `com.apple.developer.web-browser.public-key-credential` from [Resources/Kestrel.passkeys.entitlements](../Resources/Kestrel.passkeys.entitlements) onto the outer app bundle only (helpers stay strictly minimal).

### 5. Confirm Native Passkeys Are Active
1. Inspect the signed app:
   ```bash
   codesign -d --entitlements - dist/Kestrel.app | grep public-key-credential
   ls -l dist/Kestrel.app/Contents/embedded.provisionprofile
   ```
2. Install `dist/Kestrel.app` into `/Applications/Kestrel.app` and relaunch.
3. Open `https://webauthn.io` or `https://accounts.google.com` — the fallback sheet will no longer appear and `PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable()` should return `true` on Touch ID Macs.

---

## Immediate Workarounds (Before Apple Approval)
- On Google Sign-In, click **Try another way** and sign in with your password + authenticator/2FA prompt (or check **Don't show again for accounts.google.com** on Kestrel's sheet).
- Or click **Open in Default Browser** to complete the passkey check in Safari/Chrome.
