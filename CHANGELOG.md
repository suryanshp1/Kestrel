# Changelog

All notable changes to Kestrel will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Release engineering pipeline: `scripts/bump-version.sh`, `release.md`, SHA-256 generation and optional Developer ID DMG signing in `scripts/make-dmg.sh`, `kestrel --version` / `-V` / `version` CLI support, and automated `appcast.xml`, Homebrew tap bump (`suryanshp1/homebrew-tap`), and `Kestrel-web` dispatch in `.github/workflows/release.yml`.
- Open-source repository scaffolding: Apache-2.0 `LICENSE`, `NOTICE`, `.gitignore`, `.editorconfig`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md`, `docs/ARCHITECTURE.md`, GitHub issue/PR templates, Dependabot config, `CODEOWNERS`, and CI/release GitHub Actions workflows.

### Changed
- Aligned `scripts/notarize.sh` and `.github/workflows/release.yml` with base64 `.p12`/`.p8`/provisioning-profile secrets, enforced `draft: false`, regenerated DMG SHA-256 post-staple, and added a guard rejecting `disable-library-validation` on Developer ID builds.
- Updated `Packaging/homebrew/kestrel.rb` (`homepage`, `livecheck`, `:sequoia`, `uninstall quit`, full `zap trash`, `caveats`), `Packaging/sparkle/appcast.xml`, and `.github/CODEOWNERS` (`@suryanshp1`).
- Replaced hardcoded local path in `Makefile` (`verify-web`) with configurable `LOOK_SCRIPT` variable.
- Updated `README.md` to reference `docs/ARCHITECTURE.md` instead of missing `PRD.md`, added Homebrew / `kestrel-web.pages.dev` install instructions, and added OSS community/license links.

## [0.1.0] - 2026-12-27

### Added
- **Native macOS Shell (`Sources/KestrelApp`)** — Swift 6 / AppKit shell over system `WKWebView` with Spaces, collapsing sidebar, precision `OmniboxView`, inline `FindBarView`, resizable Split View (`1×` / `2×` / `4×`), Peek overlay, Space Identity editor (`${ENV_VAR}` interpolation), fuzzy `CommandPalette`, and live-preview Agent Activity Drawer.
- **3-Layer Adblock Shield (`kestrel-core::shield`, `proxy`)** — `brave/adblock-rust` 0.13 compiling up to 5 `WKContentRuleList` slots, isolated cosmetic/scriptlet world, and token-authenticated loopback DLP egress proxy.
- **CaMeL Security Engine (`kestrel-core::camel`, `camel_pipeline`, `url_guard`)** — Dual-LLM boundary, taint tracking, policy profiles (`readonly`, `trusted`, `lockdown`), CometJacking URL guards, Touch ID HITL approval sheets, hidden Keychain autofill, and `flock`-serialized SHA-256 hash-chained JSONL audit log.
- **Agent Transports (`crates/kestrel-cli`)** — `kestrel mcp` (stdio, `--slim`, loopback `--http`), origin-guarded `kestrel bidi`, `fetch`, `filters`, `shield`, `ext-audit`, `vault`, `redteam`, `bench`, and `pin`.
- **Vault, Extensions & Importer** — AES-256-GCM vault (PBKDF2-HMAC-SHA256, 600k rounds, v2 with v1 read compat), upfront `manifest.json` auditor, and offline browser importer.
- **Internal UI (`Resources/web/`)** — Offline-first start/UI assets using bundled `Instrument Sans` (SIL OFL 1.1).
