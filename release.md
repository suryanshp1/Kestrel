# Kestrel Release Plan (macOS)

**App Repository:** `https://github.com/suryanshp1/Kestrel` (local: `/Users/surajpandey/Documents/personal/browser`)  
**Web & Docs Repository:** `https://github.com/suryanshp1/Kestrel-web` (local: `/Users/surajpandey/Documents/personal/Kestrel-web`, currently empty with untracked `DESIGN.md`)  
**Homebrew Tap:** `https://github.com/suryanshp1/homebrew-tap` (local: `/Users/surajpandey/Documents/personal/homebrew-tap`, hosts `slipstream`, `diskforge`, `lumen`)  
**Website:** `https://kestrel-web.pages.dev` (Cloudflare Pages, Astro 5 static)  
**Bundle ID:** `dev.kestrel.browser`  
**Target Platform:** macOS 15.4+ (Sequoia) on Apple Silicon (`arm64`)  
**First Release:** `v0.1.0` *(matches `Cargo.toml`, `Resources/Info.plist`, `CHANGELOG.md`, `SECURITY.md`, `Packaging/homebrew/kestrel.rb`, and local `dist/Kestrel-0.1.0-arm64.dmg`)*

This plan mirrors the three-repo release pipeline used by **DiskForge** (`DiskForge-app` → GitHub Release → `homebrew-tap` → `DiskForge-web`) and **Slipstream** / **Lumen**, adapted for Kestrel's differences: a **Swift 6 + Rust `cdylib` (`libkestrel_core.dylib`) + standalone `kestrel` CLI** bundle, **macOS 15.4 minimum**, **optional Passkeys/WebAuthn provisioning profile**, **opt-in `appcast.xml`**, **SLA verification (`scripts/verify-metrics.sh`)**, and **`Kestrel-web` built with Astro 5 + `DESIGN.md` + `Leonxlnx/taste-skill`**.

> **Assumptions:** First public tag is `v0.1.0` (change to `v1.0.0` before Phase 0 if you prefer a `1.0` launch), DMG filename stays `Kestrel-${VERSION}-arm64.dmg` (matches existing `scripts/make-dmg.sh`, `scripts/verify-metrics.sh`, and `README.md`), website deploys to `https://kestrel-web.pages.dev`, and `v0.1.0` ships **ad-hoc signed** until Apple Developer ID secrets (and optional Passkey provisioning profile) are added.

---

## 1. Release Topology

```mermaid
flowchart LR
    dev["Maintainer: bump version + push tag vX.Y.Z"] --> gha["Kestrel: .github/workflows/release.yml (macos-15)"]
    gha --> check["Verify tag == Cargo.toml == Info.plist"]
    check --> test["ABI check + Rust tests + Swift tests"]
    test --> build["build-app.sh + make-dmg.sh: dylib + KestrelApp + kestrel CLI, sign, DMG, sha256, appcast.xml"]
    build --> sla["verify-metrics.sh: size, signature, bench, redteam, telemetry=0"]
    sla --> rel["GitHub Release vX.Y.Z (published, NOT draft): DMG + .sha256 + appcast.xml"]
    rel --> tap["homebrew-tap: Casks/kestrel.rb (version + sha256)"]
    rel --> disp["repository_dispatch: release_published"]
    disp --> web["Kestrel-web: Astro build + wrangler pages deploy"]
    web --> site["kestrel-web.pages.dev shows vX.Y.Z"]
    tap --> users["brew install --cask suryanshp1/tap/kestrel"]
```

| Repo | Owns | Updated by |
| :--- | :--- | :--- |
| `suryanshp1/Kestrel` | Source, `scripts/build-app.sh`, `scripts/make-dmg.sh`, `scripts/notarize.sh`, `scripts/bump-version.sh`, `Packaging/homebrew/kestrel.rb` (template), `Packaging/sparkle/appcast.xml`, `.github/workflows/release.yml` | Maintainer |
| `suryanshp1/homebrew-tap` | `Casks/slipstream.rb`, `Casks/diskforge.rb`, `Casks/lumen.rb`, **`Casks/kestrel.rb`**, tap CI (`brew style` + `brew audit --cask --strict`) | `Kestrel` CI via `HOMEBREW_TAP_TOKEN` |
| `suryanshp1/Kestrel-web` | Astro 5 static site (built with `DESIGN.md` + `taste-skill`), docs, download page fetching latest release at build time | `repository_dispatch` → Wrangler deploy (or manual `npm run deploy`) |

### Local Seed Artifact (Verified)

A local `v0.1.0` build already exists at `/Users/surajpandey/Documents/personal/browser/dist/Kestrel-0.1.0-arm64.dmg`:
- **Size:** `3.2 MB` (`3,292 KB`)
- **SHA-256:** `4cb6b99c4e51d09b3da208a69562c092e519ec39ae7b891d66e11b59649bdae8`

*(Seed `FALLBACK_SHA256` in `Kestrel-web` with this for offline dev, then replace with the CI-built `v0.1.0` release checksum after tagging.)*

---

## 2. Gap Analysis: Kestrel vs DiskForge / Tap / Web Release Setup

Verified directly across all local repos and GitHub remotes. **Blockers (B) must be resolved before tagging `v0.1.0`.**

| # | Sev | Finding | Evidence | Fix (§) |
| :-- | :-- | :--- | :--- | :--- |
| G1 | B | `Kestrel-web` has **0 commits** and no Astro project (only untracked `DESIGN.md`) | `git log` → *no commits yet*; `ls Kestrel-web` | §6 |
| G2 | B | `release.yml` publishes with `draft: true` → GitHub `releases/latest` ignores drafts, breaking `homebrew-tap` `livecheck`, `Kestrel-web` `getLatestRelease()`, and in-app `UpdateChecker` | `.github/workflows/release.yml:68` | §4.5 |
| G3 | B | `release.yml` lacks `workflow_dispatch` dry-run, `HOMEBREW_TAP_TOKEN` tap-bump step, and `WEB_DISPATCH_TOKEN` `repository_dispatch` step | `.github/workflows/release.yml` | §4.5 |
| G4 | B | `release.yml` checks only `Cargo.toml` against the tag — it ignores `Resources/Info.plist` (`CFBundleShortVersionString`). No `scripts/bump-version.sh` exists | `.github/workflows/release.yml:27-32` | §4.1, §4.5 |
| G5 | B | `Packaging/homebrew/kestrel.rb` has `sha256 :no_check` (fails `brew audit --strict`), GitHub `homepage` instead of `https://kestrel-web.pages.dev/`, no `livecheck`, no `uninstall quit`, incomplete `zap trash`, no `caveats`, and `depends_on macos: ">= :sequoia"` instead of `:sequoia` (tap style convention) | `Packaging/homebrew/kestrel.rb` vs `homebrew-tap/Casks/*.rb` | §4.4, §5 |
| G6 | B | `scripts/make-dmg.sh` uses `cp -R` (not `ditto`), omits `-imagekey zlib-level=9`, does not write `.sha256`, and does not codesign the DMG when Developer ID is configured | `scripts/make-dmg.sh` | §4.2 |
| G7 | B | `release.yml` / `scripts/notarize.sh` use non-standard secret names (`DEVELOPER_ID_APP`, `ASC_KEY_PATH` file path) instead of the `DiskForge`/`Slipstream`/`Lumen` base64 keychain pattern (`APPLE_CERTIFICATE_P12_BASE64`, `APPLE_SIGNING_IDENTITY`, `APPLE_API_KEY_P8_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER`) | `.github/workflows/release.yml:41-52`, `scripts/notarize.sh` | §3.2, §4.3, §4.5 |
| G8 | M | `scripts/notarize.sh` staples `$APP` *after* creating `$DMG` (the DMG copy of `.app` lacks the stapled ticket, though the DMG itself is stapled) and doesn't verify `codesign --verify --strict` cleanly on both nested binaries and bundle | `scripts/notarize.sh:70-81` | §4.3 |
| G9 | M | `Packaging/sparkle/appcast.xml` has stale placeholders (`updates.kestrel.local`, `github.com/kestrel-browser/kestrel/...zip`, `length="0"`), while `UpdateChecker.swift:165` fetches `https://github.com/suryanshp1/Kestrel/releases/latest/download/appcast.xml` — and `release.yml` never uploads `appcast.xml` | `Packaging/sparkle/appcast.xml`, `Sources/KestrelApp/UpdateChecker.swift:165` | §4.5, §4.6 |
| G10 | M | `crates/kestrel-cli/src/main.rs` has no `--version` / `-V` / `version` subcommand (only JSON inside `kestrel status`) | `crates/kestrel-cli/src/main.rs:17,283,614` | §4.7 |
| G11 | M | Local `/Users/surajpandey/Documents/personal/homebrew-tap` is 1 commit behind `origin/main` (`5161f50` vs `f7ec6ca`, which bumped `lumen.rb` sha256) | `git log` vs `gh api` | §5.1 |
| G12 | L | `.github/CODEOWNERS` still references `@kestrel-browser/maintainers` instead of `@suryanshp1` | `.github/CODEOWNERS` | §4.8 |
| G13 | L | `Kestrel-web/DESIGN.md` is derived from `sandbox.cloudflare.com` (contains Cloudflare logo and generic testimonial patterns). Replace with Kestrel's own mark and verifiable facts to satisfy `taste-skill` 2.6 | `Kestrel-web/DESIGN.md` | §6.2 |
| G14 | L | `scripts/build-app.sh` adds `com.apple.security.cs.disable-library-validation` for ad-hoc local runs (needed to load unsigned-Team-ID `libkestrel_core.dylib`). CI must assert this entitlement is **absent** on Developer ID builds | `scripts/build-app.sh:91-101` | §4.5, §7.4 |

**DiskForge/Slipstream lessons applied:**
1. One canonical homepage URL everywhere (`https://kestrel-web.pages.dev`).
2. Wire a **real** `repository_dispatch` listener in `Kestrel-web/.github/workflows/deploy.yml` (unlike older `SlipStream-web` setups).
3. Use a rebase-and-retry push loop on `homebrew-tap` because **four** apps (`slipstream`, `diskforge`, `lumen`, `kestrel`) now push to the same tap.
4. Keep `depends_on macos: :sequoia` in `Casks/kestrel.rb` to match `brew style` on `homebrew-tap` CI, and state the exact `15.4+` requirement in `caveats` and docs.

---

## 3. Phase 0 — One-Time Setup (~1 h)

### 3.1 Verify Remotes & Sync Local Tap

```bash
# 1. Confirm Kestrel remote
git -C /Users/surajpandey/Documents/personal/browser remote -v
# expect: https://github.com/suryanshp1/Kestrel.git

# 2. Confirm Kestrel-web remote (currently empty, 0 commits)
git -C /Users/surajpandey/Documents/personal/Kestrel-web remote -v
# expect: https://github.com/suryanshp1/Kestrel-web.git

# 3. Pull latest homebrew-tap (local is behind f7ec6ca)
git -C /Users/surajpandey/Documents/personal/homebrew-tap pull --rebase origin main
```

### 3.2 GitHub Actions Secrets

**`suryanshp1/Kestrel` → Settings → Secrets and variables → Actions**

| Secret | Purpose | Required for `v0.1.0` |
| :--- | :--- | :---: |
| `HOMEBREW_TAP_TOKEN` | Fine-grained PAT, `Contents: Read and write` on `suryanshp1/homebrew-tap` only (reusable from `DiskForge-app` / `SlipStream-app`) | Yes |
| `WEB_DISPATCH_TOKEN` | Fine-grained PAT, `Contents: Read and write` on `suryanshp1/Kestrel-web` only (`/dispatches` requires contents write) | Yes |
| `APPLE_CERTIFICATE_P12_BASE64` | Developer ID Application `.p12`, base64-encoded | Optional |
| `APPLE_CERTIFICATE_PASSWORD` | Password for `.p12` | Optional |
| `APPLE_SIGNING_IDENTITY` | `Developer ID Application: Name (TEAMID)` | Optional |
| `APPLE_API_KEY_P8_BASE64` | App Store Connect API key `.p8`, base64-encoded | Optional |
| `APPLE_API_KEY_ID` | App Store Connect key ID | Optional |
| `APPLE_API_ISSUER` | App Store Connect issuer UUID | Optional |
| `KESTREL_PROVISION_PROFILE_BASE64` | Developer ID provisioning profile granting `com.apple.developer.web-browser.public-key-credential` (enables native Passkeys/WebAuthn — see `docs/PASSKEYS.md`) | Optional |
| `KESTREL_UPDATE_ED25519_PRIVATE_KEY` | Raw/base64 Curve25519 signing seed for `appcast.xml` `sparkle:edSignature` (paired with `KestrelUpdatePublicKey` in `Info.plist`) | Optional (defer) |

**`suryanshp1/Kestrel-web` → Settings → Secrets and variables → Actions**

| Secret | Purpose |
| :--- | :--- |
| `CLOUDFLARE_API_TOKEN` | Cloudflare API token with `Account → Cloudflare Pages → Edit` |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare account ID |

*(Note: `GITHUB_TOKEN` is injected automatically by GitHub Actions — no manual secret needed in `Kestrel-web`.)*

### 3.3 Cloudflare Pages Project

```bash
cd /Users/surajpandey/Documents/personal/Kestrel-web
npx wrangler login
npx wrangler pages project create kestrel-web --production-branch=main
```

---

## 4. Phase 1 — `suryanshp1/Kestrel` Changes (~0.5–1 day)

### 4.1 Add `scripts/bump-version.sh` (fixes G4)

Keeps `Cargo.toml`, `Cargo.lock`, `Resources/Info.plist` (`CFBundleShortVersionString` + incremented integer `CFBundleVersion`), and `Packaging/homebrew/kestrel.rb` in sync.

```bash
#!/usr/bin/env bash
set -euo pipefail

V="${1:?usage: scripts/bump-version.sh X.Y.Z}"
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Error: '$V' is not semver X.Y.Z" >&2; exit 1; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 1. Cargo.toml ([workspace.package] version)
perl -0pi -e "s/(\[workspace\.package\][^\[]*?\nversion\s*=\s*\")[^\"]+/\${1}$V/" "$ROOT/Cargo.toml"

# 2. Resources/Info.plist (CFBundleShortVersionString + increment CFBundleVersion)
PLIST="$ROOT/Resources/Info.plist"
CURRENT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
NEXT_BUILD="$((CURRENT_BUILD + 1))"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $V" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEXT_BUILD" "$PLIST"

# 3. Packaging/homebrew/kestrel.rb template version
sed -i '' -E "s/^([[:space:]]*version \")[^\"]+(\")/\1${V}\2/" "$ROOT/Packaging/homebrew/kestrel.rb"

# 4. Refresh Cargo.lock
(cd "$ROOT" && cargo check --workspace --quiet)

# 5. Verify all manifests match
CARGO_V="$(awk -F'"' '/^\[workspace\.package\]/{p=1;next} /^\[/{p=0} p&&/^version *=/{print $2; exit}' "$ROOT/Cargo.toml")"
PLIST_V="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
[[ "$CARGO_V" == "$V" ]] || { echo "Error: Cargo.toml=$CARGO_V != $V" >&2; exit 1; }
[[ "$PLIST_V" == "$V" ]] || { echo "Error: Info.plist=$PLIST_V != $V" >&2; exit 1; }
grep -qE "^[[:space:]]*version \"${V}\"$" "$ROOT/Packaging/homebrew/kestrel.rb" || { echo "Error: kestrel.rb not bumped" >&2; exit 1; }

echo "Bumped Kestrel to v${V} (CFBundleVersion=${NEXT_BUILD})"
```

Remember to `chmod +x scripts/bump-version.sh`. Note: on initial `v0.1.0`, leave `CFBundleVersion` at `1` instead of bumping it unnecessarily.

### 4.2 Update `scripts/make-dmg.sh` (fixes G6)

Replace `cp -R` with `ditto`, compress with `zlib-level=9`, optionally codesign the DMG when `DEVELOPER_ID_APP` / `APPLE_SIGNING_IDENTITY` is set, and always emit `Kestrel-${VERSION}-arm64.dmg.sha256`.

```bash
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
```

### 4.3 Update `scripts/notarize.sh` (fixes G7, G8)

Align env vars with the rest of your apps while keeping backwards compatibility:
- Accept `APPLE_SIGNING_IDENTITY` *(fallback: `DEVELOPER_ID_APP`)*
- Accept `APPLE_API_KEY_P8_PATH` *(fallback: `ASC_KEY_PATH`)*, `APPLE_API_KEY_ID` *(fallback: `ASC_KEY_ID`)*, `APPLE_API_ISSUER` *(fallback: `ASC_ISSUER_ID`)*
- Sign inside-out (`libkestrel_core.dylib` → `kestrel` CLI → `Kestrel.app`) with `--options runtime --timestamp` and **strict** `Resources/Kestrel.entitlements` (or `Kestrel.passkeys.entitlements` when `KESTREL_PROVISION_PROFILE` is set) — **never** `disable-library-validation`.
- Verify `codesign --verify --strict --verbose=2 "$APP"`.
- Build DMG via `scripts/make-dmg.sh`, submit to `notarytool --wait`, **staple `$DMG`** (and verify with `spctl --assess --type open --context context:primary-signature -vv "$DMG"`). Optionally staple `$APP` first via a `.zip` submission only if you also distribute a standalone `.app.zip`.
- Regenerate `Kestrel-${VERSION}-arm64.dmg.sha256` **after** stapling (stapling mutates the DMG bytes — critical!).

### 4.4 Update `Packaging/homebrew/kestrel.rb` (fixes G5)

Template synced by CI to `suryanshp1/homebrew-tap/Casks/kestrel.rb`. Verified `zap` paths come from `Sources/KestrelApp/Models.swift` (`Library/Application Support/Kestrel`) and bundle ID `dev.kestrel.browser`.

```ruby
cask "kestrel" do
  version "0.1.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/suryanshp1/Kestrel/releases/download/v#{version}/Kestrel-#{version}-arm64.dmg"
  name "Kestrel"
  desc "Native macOS browser with adblock-rust shields and CaMeL agent security"
  homepage "https://kestrel-web.pages.dev/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "Kestrel.app"
  binary "#{appdir}/Kestrel.app/Contents/MacOS/kestrel"

  uninstall quit: "dev.kestrel.browser"

  zap trash: [
    "~/Library/Application Support/Kestrel",
    "~/Library/Caches/dev.kestrel.browser",
    "~/Library/Preferences/dev.kestrel.browser.plist",
    "~/Library/Saved Application State/dev.kestrel.browser.savedState",
    "~/Library/WebKit/dev.kestrel.browser",
  ]

  caveats <<~EOS
    Kestrel requires macOS 15.4+ (Sequoia) on Apple Silicon (arm64).

    Kestrel is currently ad-hoc signed (not notarized with an Apple Developer ID).
    If macOS Gatekeeper blocks #{token} on first launch, run:
      xattr -cr #{appdir}/Kestrel.app

    Native macOS Passkeys (WebAuthn) require Apple's provisioned browser entitlement
    and are disabled in ad-hoc builds; use Kestrel's Keychain autofill or password vault.
  EOS
end
```

### 4.5 Replace `.github/workflows/release.yml` (fixes G2, G3, G4, G7, G9, G14)

Key upgrades over current `release.yml`:
1. Adds `workflow_dispatch` for safe dry-run artifact builds before tagging.
2. Verifies tag matches **both** `Cargo.toml` and `Resources/Info.plist` (`CFBundleShortVersionString`).
3. Runs `scripts/check-abi.sh`, Rust release tests, `make dmg`, Swift Testing suite, and `scripts/verify-metrics.sh --skip-tests`.
4. Uses the standard base64 `.p12` + `.p8` keychain import pattern (plus optional `KESTREL_PROVISION_PROFILE_BASE64`).
5. Asserts `com.apple.security.cs.disable-library-validation` is **absent** when Developer ID signing runs.
6. Generates `dist/appcast.xml` with exact release URL, `CFBundleVersion`, `CFBundleShortVersionString`, `LSMinimumSystemVersion=15.4`, and byte length of `Kestrel-${VERSION}-arm64.dmg`.
7. Publishes GitHub Release with `draft: false` (so `releases/latest` works for `homebrew-tap`, `Kestrel-web`, and `UpdateChecker`).
8. Updates `suryanshp1/homebrew-tap/Casks/kestrel.rb` with a 3-attempt rebase-and-retry loop.
9. Dispatches `release_published` to `suryanshp1/Kestrel-web`.
10. Uploads `dist/dSYM` as a private workflow artifact (retained 30 days) for crash symbolication without bloating the DMG.

```yaml
name: Kestrel macOS Release

on:
  push:
    tags: ["v*.*.*"]
  workflow_dispatch:

permissions:
  contents: write

concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false

env:
  MACOSX_DEPLOYMENT_TARGET: "15.4"
  CARGO_TERM_COLOR: always

jobs:
  build-sign-release:
    name: Build, Verify & Publish macOS arm64 DMG
    runs-on: macos-15
    timeout-minutes: 45
    steps:
      - uses: actions/checkout@v4

      - uses: dtolnay/rust-toolchain@stable

      - name: Verify tag matches Cargo.toml and Info.plist
        if: startsWith(github.ref, 'refs/tags/v')
        run: |
          set -euo pipefail
          TAG="${GITHUB_REF_NAME#v}"
          CARGO="$(awk -F'"' '/^\[workspace\.package\]/{p=1;next} /^\[/{p=0} p&&/^version *=/{print $2; exit}' Cargo.toml)"
          PLIST="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
          BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist)"
          if [[ "$TAG" != "$CARGO" || "$TAG" != "$PLIST" ]]; then
            echo "::error::Tag v$TAG mismatches Cargo.toml=$CARGO Info.plist=$PLIST"
            exit 1
          fi
          echo "VERSION=$TAG" >> "$GITHUB_ENV"
          echo "BUILD_NUMBER=$BUILD" >> "$GITHUB_ENV"

      - name: Resolve version (manual dry-run)
        if: "!startsWith(github.ref, 'refs/tags/v')"
        run: |
          set -euo pipefail
          echo "VERSION=$(awk -F'"' '/^\[workspace\.package\]/{p=1;next} /^\[/{p=0} p&&/^version *=/{print $2; exit}' Cargo.toml)" >> "$GITHUB_ENV"
          echo "BUILD_NUMBER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist)" >> "$GITHUB_ENV"

      - name: Verify C ABI header parity
        run: |
          chmod +x scripts/check-abi.sh
          ./scripts/check-abi.sh

      - name: Build & test (Rust + Swift)
        env:
          KESTREL_AUDIT_PATH: ${{ runner.temp }}/kestrel-release-audit.jsonl
        run: |
          set -euo pipefail
          cargo build --release -p kestrel-core
          cargo test --workspace --release
          make dmg
          make test-swift

      - name: Import Developer ID cert, API key & optional Passkeys profile
        env:
          APPLE_CERTIFICATE_P12_BASE64: ${{ secrets.APPLE_CERTIFICATE_P12_BASE64 }}
          APPLE_CERTIFICATE_PASSWORD: ${{ secrets.APPLE_CERTIFICATE_PASSWORD }}
          APPLE_API_KEY_P8_BASE64: ${{ secrets.APPLE_API_KEY_P8_BASE64 }}
          KESTREL_PROVISION_PROFILE_BASE64: ${{ secrets.KESTREL_PROVISION_PROFILE_BASE64 }}
        run: |
          set -euo pipefail
          if [[ -z "${APPLE_CERTIFICATE_P12_BASE64:-}" ]]; then
            echo "::notice::No Developer ID certificate configured; release will be ad-hoc signed."
            exit 0
          fi
          KEYCHAIN_PATH="$RUNNER_TEMP/build.keychain-db"
          KEYCHAIN_PASSWORD="$(openssl rand -hex 16)"
          echo "$APPLE_CERTIFICATE_P12_BASE64" | base64 --decode > "$RUNNER_TEMP/cert.p12"
          security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
          security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
          security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
          security import "$RUNNER_TEMP/cert.p12" -P "$APPLE_CERTIFICATE_PASSWORD" -A -t cert -f pkcs12 -k "$KEYCHAIN_PATH"
          security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
          security list-keychains -d user -s "$KEYCHAIN_PATH" login.keychain-db
          rm -f "$RUNNER_TEMP/cert.p12"
          echo "KEYCHAIN_PATH=$KEYCHAIN_PATH" >> "$GITHUB_ENV"
          if [[ -n "${APPLE_API_KEY_P8_BASE64:-}" ]]; then
            echo "$APPLE_API_KEY_P8_BASE64" | base64 --decode > "$RUNNER_TEMP/AuthKey.p8"
            chmod 600 "$RUNNER_TEMP/AuthKey.p8"
            echo "APPLE_API_KEY_P8_PATH=$RUNNER_TEMP/AuthKey.p8" >> "$GITHUB_ENV"
          fi
          if [[ -n "${KESTREL_PROVISION_PROFILE_BASE64:-}" ]]; then
            echo "$KESTREL_PROVISION_PROFILE_BASE64" | base64 --decode > "$RUNNER_TEMP/Kestrel.provisionprofile"
            echo "KESTREL_PROVISION_PROFILE=$RUNNER_TEMP/Kestrel.provisionprofile" >> "$GITHUB_ENV"
          fi

      - name: Developer ID sign, notarize & staple (when configured)
        env:
          APPLE_SIGNING_IDENTITY: ${{ secrets.APPLE_SIGNING_IDENTITY }}
          APPLE_API_KEY_ID: ${{ secrets.APPLE_API_KEY_ID }}
          APPLE_API_ISSUER: ${{ secrets.APPLE_API_ISSUER }}
        run: |
          set -euo pipefail
          if [[ -n "${APPLE_SIGNING_IDENTITY:-}" && -n "${APPLE_API_KEY_P8_PATH:-}" ]]; then
            chmod +x scripts/notarize.sh
            ./scripts/notarize.sh
            # Guard against G14: Developer ID builds must NOT carry disable-library-validation
            if codesign -d --entitlements - dist/Kestrel.app 2>/dev/null | grep -q "disable-library-validation"; then
              echo "::error::disable-library-validation leaked into Developer ID build!"
              exit 1
            fi
          fi

      - name: Verify release SLAs & generate SHA-256
        env:
          KESTREL_AUDIT_PATH: ${{ runner.temp }}/kestrel-release-metrics.jsonl
        run: |
          set -euo pipefail
          chmod +x scripts/verify-metrics.sh
          ./scripts/verify-metrics.sh --skip-tests
          cd dist
          DMG="Kestrel-${VERSION}-arm64.dmg"
          shasum -a 256 "$DMG" > "${DMG}.sha256"
          cat "${DMG}.sha256"

      - name: Generate appcast.xml
        run: |
          set -euo pipefail
          DMG="dist/Kestrel-${VERSION}-arm64.dmg"
          LENGTH="$(stat -f%z "$DMG")"
          cat > dist/appcast.xml <<EOF
          <?xml version="1.0" encoding="utf-8"?>
          <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
            <channel>
              <title>Kestrel Updates</title>
              <link>https://github.com/suryanshp1/Kestrel/releases/latest/download/appcast.xml</link>
              <description>Signed release feed for Kestrel macOS browser.</description>
              <language>en</language>
              <item>
                <title>Kestrel ${VERSION}</title>
                <sparkle:version>${BUILD_NUMBER}</sparkle:version>
                <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
                <sparkle:minimumSystemVersion>15.4</sparkle:minimumSystemVersion>
                <enclosure
                  url="https://github.com/suryanshp1/Kestrel/releases/download/v${VERSION}/Kestrel-${VERSION}-arm64.dmg"
                  length="${LENGTH}"
                  type="application/octet-stream" />
              </item>
            </channel>
          </rss>
          EOF

      - name: Clean up keychain, API key & profile
        if: always()
        run: |
          [[ -n "${KEYCHAIN_PATH:-}" && -f "$KEYCHAIN_PATH" ]] && security delete-keychain "$KEYCHAIN_PATH" || true
          rm -f "$RUNNER_TEMP/cert.p12" "$RUNNER_TEMP/AuthKey.p8" "$RUNNER_TEMP/Kestrel.provisionprofile"

      - name: Upload dSYMs (private workflow artifact)
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: Kestrel-${{ env.VERSION }}-arm64-dSYM
          path: dist/dSYM
          retention-days: 30

      - name: Upload dry-run artifact
        if: "!startsWith(github.ref, 'refs/tags/v')"
        uses: actions/upload-artifact@v4
        with:
          name: Kestrel-${{ env.VERSION }}-arm64
          path: |
            dist/Kestrel-*-arm64.dmg
            dist/Kestrel-*-arm64.dmg.sha256
            dist/appcast.xml

      - name: Publish GitHub Release
        if: startsWith(github.ref, 'refs/tags/v')
        uses: softprops/action-gh-release@v2
        with:
          generate_release_notes: true
          draft: false
          files: |
            dist/Kestrel-*-arm64.dmg
            dist/Kestrel-*-arm64.dmg.sha256
            dist/appcast.xml

      - name: Update Homebrew tap (Casks/kestrel.rb)
        if: startsWith(github.ref, 'refs/tags/v')
        env:
          HOMEBREW_TAP_TOKEN: ${{ secrets.HOMEBREW_TAP_TOKEN }}
        run: |
          set -euo pipefail
          if [[ -z "${HOMEBREW_TAP_TOKEN:-}" ]]; then
            echo "::notice::HOMEBREW_TAP_TOKEN not set; skipping tap update."
            exit 0
          fi
          SHA256="$(awk '{print $1}' "dist/Kestrel-${VERSION}-arm64.dmg.sha256")"
          [[ "$SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "::error::invalid sha256 '$SHA256'"; exit 1; }

          TAP_DIR="$RUNNER_TEMP/homebrew-tap"
          GIT_TERMINAL_PROMPT=0 git clone "https://x-access-token:${HOMEBREW_TAP_TOKEN}@github.com/suryanshp1/homebrew-tap.git" "$TAP_DIR"
          CASK="$TAP_DIR/Casks/kestrel.rb"
          mkdir -p "$TAP_DIR/Casks"
          cp Packaging/homebrew/kestrel.rb "$CASK"
          sed -i '' -E "s/^([[:space:]]*version \")[^\"]+(\")/\1${VERSION}\2/" "$CASK"
          sed -i '' -E "s/^([[:space:]]*sha256 \")[^\"]+(\")/\1${SHA256}\2/" "$CASK"
          grep -qE "^[[:space:]]*version \"${VERSION}\"$" "$CASK"
          grep -qE "^[[:space:]]*sha256 \"${SHA256}\"$" "$CASK"
          ruby -c "$CASK"

          cd "$TAP_DIR"
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          git add Casks/kestrel.rb
          git diff --cached --quiet && { echo "Cask unchanged"; exit 0; }
          git commit -m "chore(cask): bump kestrel to v${VERSION}"
          for i in 1 2 3; do
            git push origin HEAD:main && exit 0
            git pull --rebase origin main
            sleep $((i * 5))
          done
          echo "::error::Failed to push tap after 3 attempts"
          exit 1

      - name: Trigger Kestrel-web rebuild
        if: startsWith(github.ref, 'refs/tags/v')
        env:
          WEB_DISPATCH_TOKEN: ${{ secrets.WEB_DISPATCH_TOKEN }}
        run: |
          if [[ -z "${WEB_DISPATCH_TOKEN:-}" ]]; then
            echo "::notice::WEB_DISPATCH_TOKEN not set; run 'npm run deploy' in Kestrel-web manually."
            exit 0
          fi
          curl -fsSL -X POST \
            -H "Accept: application/vnd.github+json" \
            -H "Authorization: Bearer ${WEB_DISPATCH_TOKEN}" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            "https://api.github.com/repos/suryanshp1/Kestrel-web/dispatches" \
            -d "{\"event_type\":\"release_published\",\"client_payload\":{\"version\":\"${VERSION}\"}}"
```

### 4.6 Update `Packaging/sparkle/appcast.xml` (fixes G9)

Replace the stale `updates.kestrel.local` and `kestrel-browser/kestrel` URLs with `suryanshp1/Kestrel` and `.dmg`, matching `Sources/KestrelApp/UpdateChecker.swift:165`. If you later enable `KestrelUpdatePublicKey` in `Info.plist`, sign the canonical payload with Ed25519 and add `sparkle:edSignature="..."` in the CI step above.

### 4.7 Add `--version` to `crates/kestrel-cli/src/main.rs` (fixes G10)

Add alongside `"help" | "-h" | "--help"` (line 614):

```rust
"version" | "-V" | "--version" => {
    println!("{}", env!("CARGO_PKG_VERSION"));
}
```

### 4.8 Fix `.github/CODEOWNERS` (fixes G12)

Replace `@kestrel-browser/maintainers` with `@suryanshp1`.

### 4.9 Update `README.md` and `CHANGELOG.md`

- `README.md`: add Homebrew install (`brew install --cask suryanshp1/tap/kestrel`), direct download link (`https://kestrel-web.pages.dev/download`), and ad-hoc Gatekeeper command (`xattr -cr /Applications/Kestrel.app`).
- `CHANGELOG.md`: move unreleased release-engineering additions under `[0.1.0]` before tagging (or cut `0.1.0` cleanly with the release date).

---

## 5. Phase 2 — `/Users/surajpandey/Documents/personal/homebrew-tap` Changes (~45 min)

### 5.1 Sync with Remote First (fixes G11)

```bash
cd /Users/surajpandey/Documents/personal/homebrew-tap
git pull --rebase origin main
```

### 5.2 Add `Casks/kestrel.rb` (Bootstrap Commit)

Copy the template from `browser/Packaging/homebrew/kestrel.rb` into `Casks/kestrel.rb` with the real `v0.1.0` `sha256` from the published GitHub Release (or seed initially with CI right after tagging). **No CI workflow change is needed** — `.github/workflows/ci.yml` already loops over `Casks/*.rb` and runs `brew style --display-cop-names`, `ruby -c`, `brew info --cask`, and `brew audit --cask --strict`.

Run locally before pushing:

```bash
brew style --display-cop-names Casks/kestrel.rb
ruby -c Casks/kestrel.rb
brew audit --cask --strict suryanshp1/tap/kestrel
```

*(Note: verify `depends_on macos: :sequoia` passes `brew style` on `macos-15`.)*

### 5.3 Update `homebrew-tap/README.md`

1. Add row to the **Casks** table:
   ```markdown
   | `kestrel` | Native macOS browser with adblock-rust shields and CaMeL agent security | macOS 15.4+ (Sequoia) | `arm64` | [Kestrel](https://github.com/suryanshp1/Kestrel) |
   ```
2. Add a **`## Kestrel`** section matching the format of Slipstream / DiskForge / Lumen:
   - Website: `[kestrel-web.pages.dev](https://kestrel-web.pages.dev)`
   - App Repository: `[suryanshp1/Kestrel](https://github.com/suryanshp1/Kestrel)`
   - Requirements: macOS 15.4+ (Sequoia or later) on Apple Silicon (`arm64`)
   - Install: `brew install --cask suryanshp1/tap/kestrel` (installs `Kestrel.app` and links `kestrel` CLI on `PATH`)
   - First-Launch Gatekeeper notice: `xattr -cr /Applications/Kestrel.app`
   - Passkeys/WebAuthn note: disabled in ad-hoc builds (requires Apple's managed browser entitlement)
   - Upgrade & Uninstall (`brew update && brew upgrade --cask kestrel`, `brew uninstall --cask kestrel`, `brew uninstall --cask --zap kestrel`)
3. Add bullet to **Release Automation**:
   - `` `Casks/kestrel.rb` is automatically updated by the [Kestrel release workflow](https://github.com/suryanshp1/Kestrel/blob/main/.github/workflows/release.yml) whenever a `v*.*.*` tag is published. ``
   - Change "All three workflows" → "All four workflows".
4. Update the GitHub repo description to include Kestrel.

---

## 6. Phase 3 — `/Users/surajpandey/Documents/personal/Kestrel-web` (Astro 5 + `DESIGN.md` + `taste-skill`, ~1.5–2 days)

### 6.1 Bootstrap Toolchain (`taste-skill` + Astro 5)

```bash
cd /Users/surajpandey/Documents/personal/Kestrel-web

# 1. Install Leonxlnx/taste-skill (design-taste-frontend is also already installed globally)
npx skills add Leonxlnx/taste-skill

# 2. Scaffold Astro 5 static site + MDX (preserve existing DESIGN.md)
npm create astro@latest . -- --template minimal --no-install --no-git
npm install astro@^5.16.0 @astrojs/mdx@^4.3.13

# 3. Node version pin (matches DiskForge-web CI)
echo "22" > .nvmrc
```

> **Note:** Check `npm create astro@latest` doesn't overwrite `DESIGN.md`. Verify `Inter` and `IBM Plex Mono` licensing/self-hosting (`OFL.txt` + `font.css` under `public/fonts/`, avoiding runtime Google Fonts CDN requests to keep Kestrel's zero-external-requests privacy posture intact!).

### 6.2 Design System Contract: Reconciling `DESIGN.md` + `taste-skill` 2.6 (fixes G13)

| Concern | From `Kestrel-web/DESIGN.md` (Preserve) | Adaptation for Kestrel + `taste-skill` 2.6 |
| :--- | :--- | :--- |
| **Color tokens** | Single dark mode: `--canvas: #0a0a0a`, `--surface: #111111`, `--surface-elevated: #1a1a1a`, `--ink: #e8e8e8`, `--ink-muted: #7a7a7a`, `--accent: #f5a623`, `--border: #333333`, `--border-subtle: #222222` | Strictly keep this palette. No light toggle, no neon/purple presets, no extra hues. Surface value steps instead of drop shadows |
| **Typography** | `Inter` (display `6rem` hero / `4.5rem` section, tight `-0.03em` / `-0.02em` tracking; body `1rem`, `1.6` leading) + `IBM Plex Mono` (`0.875rem` / `0.75rem`) | Self-host WOFF2s in `public/fonts/` with `font.css` + `OFL.txt`. Scale display smoothly (`clamp(2.5rem, 8vw, 6rem)`) for mobile |
| **Layout & Geometry** | Visible `1px solid #222222` structural grid; `0px` radius on panels/cards/code blocks; `9999px` pill buttons & install command; `0.25rem` base unit | Left-aligned grid cells, intentional asymmetry, sidebar-panel switcher for CLI/MCP/CaMeL examples |
| **Motifs** | Wireframe semi-circular arc patterns behind monumental hero wordmark `"kestrel"`, diagonal hash fills in inactive grid cells, subtle dotted grids | Swap Cloudflare orange logo for Kestrel's own mark from `browser/docs/assets/icon.png` (accent monochrome treatment). Hide/simplify arcs on narrow viewports with `prefers-reduced-motion` respected |
| **Content Honesty** | `DESIGN.md` shows a "Testimonials" section | **Do NOT invent testimonials, users, or claims.** Repurpose that staggered-grid band as **"Verified Specs & Evidence"** (real measured numbers: `~6.19 MB` `.app`, `3.8 MB` `.dmg`, `0 B` telemetry, `adblock-rust` 0.13 microbenchmark SLA `< 15 µs/lookup`, OWASP ASI01–ASI10 red-team `0%` bypass SLA, Apache-2.0 source links) |
| **Section Count** | Editorial marketing structure | Include **≥ 8 distinct sections** on `index.astro` (excluding nav/footer/notes) per `taste-skill` 2.6 |
| **Restraint** | Clean mechanical look | Skip `01/02` numbering, eyebrows, glow effects, generic card trios, uppercase mono labels outside real code/headers |
| **Verification** | — | Run `taste-skill`'s `look.mjs` against `dist/index.html --kind software --full` and `dist/download/index.html`, inspect desktop & phone screenshots, verify copy button & keyboard tab/focus states |

### 6.3 Site Architecture & Files to Mirror from `DiskForge-web`

```text
Kestrel-web/
├── .github/
│   ├── workflows/
│   │   ├── ci.yml                # PR build + output smoke check
│   │   └── deploy.yml            # repository_dispatch: release_published -> wrangler pages deploy
│   └── dependabot.yml
├── public/
│   ├── _headers                  # CSP (self + self-hosted fonts), X-Frame-Options, immutable /_astro/*
│   ├── copy.js                   # Progressive-enhancement clipboard copy handler
│   ├── fonts/                    # Inter & IBM Plex Mono WOFF2 + OFL.txt + font.css
│   ├── favicon.png               # from browser/docs/assets/icon.png
│   ├── icon.png
│   ├── og-image.png              # 1200x630 dark grid + "kestrel" wordmark + orange accent
│   └── robots.txt                # Sitemap: https://kestrel-web.pages.dev/sitemap.xml
├── src/
│   ├── components/
│   │   ├── BrandMark.astro
│   │   ├── CopyCommand.astro     # Pill-shaped 9999px monospace install command
│   │   ├── CodePanel.astro       # Sharp 0px-radius bordered syntax panel
│   │   ├── GridCell.astro        # Structural 1px #222222 grid module (plain / hash / dot)
│   │   └── WireframeArcs.astro   # Hero SVG arc field (aria-hidden, reduced-motion safe)
│   ├── content/docs/
│   │   ├── getting-started.mdx   # Start (order 1)
│   │   ├── installation.mdx      # Start (order 2) — Homebrew, DMG, Gatekeeper xattr -cr
│   │   ├── agent-transports.mdx  # Workflows (order 3) — MCP stdio/HTTP, CDP, BiDi, WebMCP
│   │   ├── camel-security.mdx    # Safety (order 4) — Dual-LLM, taint tracking, HITL Touch ID
│   │   ├── shields-and-proxy.mdx # Safety (order 5) — adblock-rust, WKContentRuleList, DLP proxy
│   │   ├── vault-and-import.mdx  # Workflows (order 6) — AES-256-GCM vault, offline browser import
│   │   ├── passkeys.mdx          # Safety (order 7) — Why ad-hoc disables WebAuthn + Developer ID flow
│   │   └── release-guide.mdx     # Maintainers (order 8) — copy of §7 from this file
│   ├── content.config.ts         # Zod schema: title, description, section, order
│   ├── layouts/BaseLayout.astro
│   ├── lib/github.ts             # Build-time GitHub release fetcher + fallback constants
│   ├── pages/
│   │   ├── 404.astro
│   │   ├── download.astro        # Live version, DMG size, SHA-256, macOS 15.4+, Gatekeeper steps
│   │   ├── index.astro           # 8+ distinct sections following DESIGN.md + taste-skill
│   │   ├── sitemap.xml.ts
│   │   └── docs/
│   │       ├── index.astro
│   │       └── [...slug].astro
│   └── styles/global.css         # DESIGN.md tokens, 1px grid rules, responsive breakpoints
├── DESIGN.md
├── astro.config.mjs
├── package.json
├── tsconfig.json
├── wrangler.toml
├── .env.example
└── .nvmrc
```

### 6.4 Key Config Files for `Kestrel-web`

**`package.json`:**
```json
{
  "name": "kestrel-web",
  "type": "module",
  "version": "0.1.0",
  "private": true,
  "scripts": {
    "dev": "astro dev",
    "build": "astro build",
    "preview": "astro preview",
    "check": "astro check",
    "deploy": "npm run build && npx wrangler pages deploy dist --project-name kestrel-web"
  },
  "dependencies": {
    "@astrojs/mdx": "^4.3.13",
    "astro": "^5.16.0"
  }
}
```

**`wrangler.toml`:**
```toml
name = "kestrel-web"
compatibility_date = "2025-12-01"
pages_build_output_dir = "dist"
```

**`astro.config.mjs`:**
```js
import { defineConfig } from 'astro/config';
import mdx from '@astrojs/mdx';

export default defineConfig({
  site: process.env.SITE_URL || 'https://kestrel-web.pages.dev',
  output: 'static',
  integrations: [mdx()],
  build: {
    assets: '_astro',
    inlineStylesheets: 'never',
  },
  markdown: {
    shikiConfig: {
      theme: 'github-dark-default',
      wrap: true,
    },
  },
});
```

**`public/_headers`:**
```text
/*
  X-Content-Type-Options: nosniff
  X-Frame-Options: DENY
  Referrer-Policy: strict-origin-when-cross-origin
  Permissions-Policy: camera=(), microphone=(), geolocation=()
  Content-Security-Policy: default-src 'self'; font-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; connect-src 'none'

/_astro/*
  Cache-Control: public, max-age=31536000, immutable

/fonts/*
  Cache-Control: public, max-age=31536000, immutable
```

**`src/lib/github.ts`:**
Clone `DiskForge-web/src/lib/github.ts` and swap these exact constants:
- `REPO_SLUG = 'suryanshp1/Kestrel'`
- `TAP_REPO_SLUG = 'suryanshp1/homebrew-tap'`
- `CASK_PATH = 'Casks/kestrel.rb'`
- `SITE_URL = 'https://kestrel-web.pages.dev'`
- `HOMEBREW_ONELINE_CMD = 'brew install --cask suryanshp1/tap/kestrel'`
- `HOMEBREW_UPGRADE_CMD = 'brew update && brew upgrade --cask kestrel'`
- `GATEKEEPER_CMD = 'xattr -cr /Applications/Kestrel.app'`
- `FALLBACK_VERSION = '0.1.0'`
- `FALLBACK_DMG_NAME = 'Kestrel-0.1.0-arm64.dmg'` *(note: hyphen format, NOT underscore!)*
- `FALLBACK_DMG_SIZE = '3.2 MB'`
- `FALLBACK_SHA256 = '4cb6b99c4e51d09b3da208a69562c092e519ec39ae7b891d66e11b59649bdae8'`
- Asset matcher: `a.name === expectedDmg ?? a.name.endsWith('-arm64.dmg')`
- `User-Agent`: `'kestrel-web-build'`

**`.github/workflows/deploy.yml`:**
```yaml
name: Deploy to Cloudflare Pages

on:
  repository_dispatch:
    types: [release_published]
  push:
    branches: [main]
  workflow_dispatch:

concurrency:
  group: pages-deploy
  cancel-in-progress: true

jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version-file: ".nvmrc"
          cache: npm
      - run: npm ci
      - run: npm run build
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
      - run: |
          test -f dist/index.html
          test -f dist/download/index.html
          test -f dist/docs/index.html
          test -f dist/sitemap.xml
          test -f dist/_headers
      - run: npx wrangler pages deploy dist --project-name kestrel-web --branch main
        env:
          CLOUDFLARE_API_TOKEN: ${{ secrets.CLOUDFLARE_API_TOKEN }}
          CLOUDFLARE_ACCOUNT_ID: ${{ secrets.CLOUDFLARE_ACCOUNT_ID }}
```

*(Add matching `.github/workflows/ci.yml` on `pull_request` / `workflow_dispatch` running `npm ci`, `npm run build`, and the static output assertions without deploying.)*

### 6.5 Landing Page (`index.astro`) — 8 Distinct Sections Blueprint

1. **Hero (`kestrel` monumental wordmark + wireframe arcs)** — one-line value prop, pill CTA `"Download v0.1.0"` + pill install command `brew install --cask suryanshp1/tap/kestrel`, right-aligned `CodePanel` snippet (`kestrel mcp --slim`).
2. **Comparison Grid (Footprint & Privacy)** — Kestrel (`~6.19 MB` `.app`, `0 B` telemetry, WebKit, Apache-2.0) vs Chromium/Gecko/Safari/Arc/Orion/Comet using verified facts from `browser/README.md`.
3. **Architecture Band (Native Shell + `libkestrel_core.dylib`)** — Swift 6 AppKit + Rust FFI boundary diagram inside crisp grid cells; diagonal hash fills for empty modules.
4. **Interactive Agent Transports (Sidebar + Panel layout from `DESIGN.md`)** — left rail switching between `MCP (stdio / HTTP)`, `Native CDP`, `WebDriver BiDi`, `WebMCP`, `kestrel fetch`, and `kestrel pool`; right sharp-cornered code panel showing real CLI flags from `crates/kestrel-cli/src/main.rs`.
5. **CaMeL Security Engine** — Dual-LLM boundary, taint tracking, policy profiles (`readonly`, `trusted`, `lockdown`), CometJacking URL guard, Touch ID HITL stripping, `flock` SHA-256 JSONL audit log.
6. **3-Layer Adblock Shield & DLP Proxy** — `brave/adblock-rust` 0.13 (`WKContentRuleList` 5 slots / 750k rules), isolated cosmetic/scriptlet world, loopback `127.0.0.1` `407`-guarded egress proxy.
7. **Verified Evidence & Benchmarks** *(replaces `DESIGN.md` Testimonials with real data, staggered grid cells)* — OWASP ASI01–ASI10 red-team SLA (`0%` bypass), idle footprint target (`< 60 MB`), `adblock-rust` lookup SLA (`< 15 µs`), `telemetry_bytes == 0`, linked to `scripts/verify-metrics.sh`.
8. **Extensions, Vault, Offline Import & Install Strip** — curated `WKWebExtension` manifest auditor, AES-256-GCM vault (PBKDF2 600k rounds), offline importer (`0` outbound bytes), plus clear trade-offs note (macOS 15.4+ `arm64`, local-only, ad-hoc signing/Passkeys note) and direct links to `/download` and `/docs`.

---

## 7. Recurring Release Runbook (each `vX.Y.Z`)

### 7.1 Pre-Release Verification (local, Apple Silicon)

```bash
cd /Users/surajpandey/Documents/personal/browser
git checkout main && git pull origin main

./scripts/check-abi.sh
cargo test --workspace --release
make dmg
make test-swift
./scripts/verify-metrics.sh --skip-tests
```

### 7.2 Bump Version

```bash
./scripts/bump-version.sh X.Y.Z
# Update CHANGELOG.md and (on minor/major) SECURITY.md Supported Versions
git add Cargo.toml Cargo.lock Resources/Info.plist Packaging/homebrew/kestrel.rb CHANGELOG.md SECURITY.md
git commit -m "chore(release): bump version to vX.Y.Z"
git push origin main
```

### 7.3 Tag & Trigger Automated Pipeline

```bash
git tag -a "vX.Y.Z" -m "Release vX.Y.Z"
git push origin "vX.Y.Z"
```

### 7.4 Post-Release Smoke Test

```bash
V=X.Y.Z
gh release download "v$V" -R suryanshp1/Kestrel -p "Kestrel-${V}-arm64.dmg*" -p "appcast.xml"
shasum -a 256 -c "Kestrel-${V}-arm64.dmg.sha256"

hdiutil attach "Kestrel-${V}-arm64.dmg" -nobrowse -readonly
APP=/Volumes/Kestrel/Kestrel.app
codesign --verify --deep --strict --verbose=2 "$APP"
lipo -archs "$APP/Contents/MacOS/KestrelApp"                 # expect: arm64
lipo -archs "$APP/Contents/Frameworks/libkestrel_core.dylib" # expect: arm64
"$APP/Contents/MacOS/kestrel" --version                      # expect: X.Y.Z
plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist"
hdiutil detach /Volumes/Kestrel

# Developer ID builds only:
# spctl -a -vvv -t open --context context:primary-signature "Kestrel-${V}-arm64.dmg"
# codesign -d --entitlements - "$APP" 2>/dev/null | grep -q disable-library-validation && echo "FAIL"

brew update
brew install --cask suryanshp1/tap/kestrel     # or: brew upgrade --cask kestrel
xattr -cr /Applications/Kestrel.app            # ad-hoc builds only
which kestrel && kestrel --version && kestrel status
open -a Kestrel
```

Manual checks:
- [ ] Cold launch opens `kestrel://start`; zero outbound requests (`telemetry_bytes == 0`).
- [ ] `kestrel mcp --slim` responds over stdio; `kestrel redteam` exits clean.
- [ ] **Check for Updates…** reads `https://github.com/suryanshp1/Kestrel/releases/latest/download/appcast.xml` and reports up-to-date.
- [ ] `https://kestrel-web.pages.dev/download` shows `vX.Y.Z`, matching SHA-256 and working DMG link.
- [ ] `brew uninstall --cask --zap kestrel` removes `~/Library/Application Support/Kestrel` and `dev.kestrel.browser` state.

### 7.5 Hotfix & Rollback

- **CI fails before publishing:** fix on `main`, delete tag (`git tag -d vX.Y.Z && git push origin :refs/tags/vX.Y.Z`), re-tag, push.
- **Broken release already public:** never reuse a published tag. Mark the release as **Pre-release** (drops it from `releases/latest` for `livecheck`, `Kestrel-web`, and `UpdateChecker`), run `git revert <sha>` in `homebrew-tap`, ship `vX.Y.(Z+1)`.
- **Security bug (P0 — CaMeL/SSRF/proxy/vault bypass):** yank immediately, publish a GitHub Security Advisory, and add a warning banner on `Kestrel-web`.

---

## 8. `v0.1.0` Launch Checklist

- [ ] G1: `Kestrel-web` scaffolded (Astro 5 + `DESIGN.md` + `taste-skill`), `look.mjs` checked, pushed to `main`, Cloudflare Pages project `kestrel-web` created
- [ ] G2/G3/G4/G7/G9/G14: `.github/workflows/release.yml` updated (`draft: false`, `workflow_dispatch`, tap bump, web dispatch, standard Apple secrets, `appcast.xml`, `disable-library-validation` guard)
- [ ] G4: `scripts/bump-version.sh` added & executable
- [ ] G6: `scripts/make-dmg.sh` updated (`ditto`, `zlib-level=9`, optional DMG sign, `.sha256`)
- [ ] G8: `scripts/notarize.sh` updated (standard env vars, `.sha256` regenerated after staple)
- [ ] G5: `Packaging/homebrew/kestrel.rb` updated (homepage, `livecheck`, `:sequoia`, `uninstall quit`, full `zap trash`, `caveats`)
- [ ] G9: `Packaging/sparkle/appcast.xml` stale URLs fixed
- [ ] G10: `kestrel --version` / `-V` / `version` added in `crates/kestrel-cli/src/main.rs`
- [ ] G11: Local `homebrew-tap` pulled (`f7ec6ca+`), `Casks/kestrel.rb` + `README.md` updated, `brew audit --cask --strict` green
- [ ] G12: `.github/CODEOWNERS` updated to `@suryanshp1`
- [ ] Secrets configured: `HOMEBREW_TAP_TOKEN`, `WEB_DISPATCH_TOKEN` on `Kestrel`; `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` on `Kestrel-web`
- [ ] `workflow_dispatch` dry run passes on `Kestrel` and smoke test succeeds
- [ ] Tag `v0.1.0` pushed → GitHub Release live → tap CI green → `kestrel-web.pages.dev` live

---

## 9. Open Decisions

| ID | Decision | Recommendation |
| :--- | :--- | :--- |
| D1 | First tag: `v0.1.0` vs `v1.0.0` | **Keep `v0.1.0`** to match existing manifests, `CHANGELOG.md`, `SECURITY.md`, and local DMG. Only bump to `v1.0.0` once Developer ID + Passkeys are ready. |
| D2 | Apple Developer ID ($99/yr) + WebAuthn Passkeys entitlement | **Recommended before calling it `v1.0.0`.** Eliminates `xattr -cr` Gatekeeper warning, removes `disable-library-validation` from shipped binaries, and unlocks native macOS Passkeys (`docs/PASSKEYS.md`). |
| D3 | Signed `appcast.xml` (`KestrelUpdatePublicKey` + Ed25519) | **Defer for `v0.1.0`.** Publish unsigned `appcast.xml` now (matches `UpdateChecker.swift` when `KestrelUpdatePublicKey` is unset); add Ed25519 signing in `v0.2.0` once key custody is set up. |
| D4 | Universal binary (`arm64` + `x86_64`) | **Defer.** Match `DiskForge` / `Slipstream` / `Lumen` (`arm64`-only on `macos-15`). |
| D5 | DMG naming: `Kestrel-0.1.0-arm64.dmg` vs `Kestrel_0.1.0_aarch64.dmg` | **Keep hyphenated `Kestrel-${VERSION}-arm64.dmg`** to avoid churning `make-dmg.sh`, `verify-metrics.sh`, `notarize.sh`, `README.md`, and existing docs. |

---

## 10. Effort & Cost

| Phase | Effort | Cost |
| :--- | :--- | :--- |
| 0 — Sync repos, secrets, Cloudflare Pages | ~1 h | \$0 |
| 1 — `Kestrel` release scripts, CLI `--version`, workflow, `appcast.xml` | 0.5–1 day | \$0 (public repo macOS runners) |
| 2 — `homebrew-tap` (`Casks/kestrel.rb` + README) | ~45 min | \$0 |
| 3 — `Kestrel-web` (Astro 5 + `DESIGN.md` + `taste-skill` + docs + deploy CI) | 1.5–2 days | \$0 (Cloudflare Pages free tier) |
| Optional — Apple Developer ID + Passkeys entitlement | ~2 h setup + Apple review | \$99/year |

---

## 11. Risks

| Type | Risk | Mitigation |
| :--- | :--- | :--- |
| Release | `draft: true` breaks `livecheck`, `Kestrel-web`, and `UpdateChecker` | Set `draft: false` in `release.yml` (G2) |
| Security | `disable-library-validation` leaks into Developer ID build | Strict `Resources/Kestrel.entitlements` in `notarize.sh` + CI grep guard (G14) |
| UX | Ad-hoc signing triggers Gatekeeper warning & disables WebAuthn Passkeys | Cask `caveats`, `/download` walkthrough, `docs/passkeys.mdx`; Developer ID (D2) fixes both |
| Build | `stapler staple` mutates DMG after `.sha256` is computed | Always generate `.sha256` **after** `notarize.sh` finishes (G8) |
| Concurrency | 4 apps (`slipstream`, `diskforge`, `lumen`, `kestrel`) push to `homebrew-tap` | 3-attempt `git pull --rebase` retry loop in `release.yml` |
| Supply chain | Leaked `HOMEBREW_TAP_TOKEN` or `WEB_DISPATCH_TOKEN` | Fine-grained PATs scoped to 1 repo each, 90-day expiry, SHA-256 regex validation before commit |
| Design / Credibility | Copying `DESIGN.md`'s Cloudflare logo or fake testimonial quotes | Replaced with Kestrel mark + real verified benchmarks per `taste-skill` 2.6 (G13) |
| Privacy | External CDN fonts (`fonts.googleapis.com`) violate Kestrel's zero-tracking stance | Self-host `Inter` + `IBM Plex Mono` WOFF2 in `public/fonts/` with `OFL.txt` + `connect-src 'none'` |
| Tap CI | `brew style` fails on `depends_on macos: ">= :sequoia"` or `zap` ordering | Use `:sequoia` and test locally with `brew style` & `brew audit --cask --strict` |
| Website | GitHub API rate limits break build-time release lookup | Pass `GITHUB_TOKEN` in `deploy.yml` / `ci.yml` and update `FALLBACK_*` each release |

---

**Confidence: 90%.** Every finding cites verified local files or live GitHub state across all 6 repositories (`DiskForge-app`, `DiskForge-web`, `homebrew-tap`, `Kestrel`, `Kestrel-web`). Unverified until dry-run execution: (1) whether `brew style` on Homebrew 7.x accepts `depends_on macos: :sequoia` without warnings for `15.4+`, (2) whether `npx skills add Leonxlnx/taste-skill` installs cleanly alongside the global `design-taste-frontend` skill, and (3) `scripts/notarize.sh` behavior with a real `KESTREL_PROVISION_PROFILE`. Run the `workflow_dispatch` dry run before pushing `v0.1.0`.

> If anything here is incorrect, releases, cask audits, or site deploys can fail — validate assumptions before executing Phase 0.
