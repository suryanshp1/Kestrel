# Contributing to Kestrel

Thank you for helping build Kestrel — a lightweight, adblock-native, agentic-first macOS browser.

## Prerequisites

- **OS:** macOS 15.4+ (Sequoia) on Apple Silicon (`arm64`)
- **Rust:** Stable toolchain via `rustup` (repo developed with `1.92.0`)
- **Swift:** Swift 6.2+ via Xcode 26+ or macOS Command Line Tools (`make test-swift` supports CLT-only environments automatically)
- **Optional:** Python 3 (for icon generation and `scripts/verify-metrics.sh` timing probes)

## Repository Layout

| Path | Role |
| --- | --- |
| `Sources/KestrelApp/` | Native AppKit + `WKWebView` macOS shell (Swift 6) |
| `Sources/CKestrelCore/` | Clang module map bridging the Rust static library into Swift |
| `crates/kestrel-core/` | Shared Rust core (`adblock-rust`, CaMeL engine, DLP proxy, router, vault, importer, extension auditor, C ABI FFI) |
| `crates/kestrel-cli/` | `kestrel` CLI, stdio/HTTP MCP server, and WebDriver BiDi server |
| `Resources/web/` | Internal web UI (`Instrument Sans`, bundled under SIL OFL 1.1) |
| `Tests/KestrelAppTests/` | Swift Testing suite |
| `scripts/` | App bundle, DMG, notarization, icon, and SLA verification scripts |
| `Packaging/` | Homebrew cask, Sparkle appcast template, and enterprise MDM plist |

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for system boundaries and data flow.

## Local Development Workflow

```bash
# Build Rust release staticlib/CLI + Swift release binary
make build

# Run Rust tests, Swift Testing suite, and isolated OWASP ASI01-ASI10 red-team checks
make test

# Assemble ad-hoc signed dist/Kestrel.app and dist/Kestrel-0.1.0-arm64.dmg
make dmg

# Verify bundle size, signature, microbenchmark, red-team, and zero-telemetry SLAs
./scripts/verify-metrics.sh
```

> **Isolating audit logs during tests:** Set `KESTREL_AUDIT_PATH` to a temporary file so test runs never touch `~/Library/Application Support/Kestrel/audit/session_audit.jsonl`.

## Coding & Security Standards

- **Zero telemetry by default:** Never add analytics, crash-reporting beacons, or unsolicited outbound requests on cold launch. Remote filter list updates (`kestrel filters update`) must remain opt-in.
- **Rust core:** Prefer pure, unit-testable functions in `kestrel-core` with thin CLI/FFI wrappers. Run `cargo test --workspace` and check `cargo clippy --workspace --all-targets`. Format new code with `cargo fmt`.
- **Swift shell:** Target macOS 15.4+ AppKit/WebKit APIs with Swift 6 concurrency safety. Escape all interpolated JS strings before `evaluateJavaScript`. Keep secrets out of prompts, logs, and disk.
- **Security boundaries:**
  - Any new agent tool or URL path must pass `url_guard` SSRF/scheme validation (private networks blocked unless explicitly opted in).
  - HTTP MCP and WebDriver BiDi listeners must stay bound to `127.0.0.1` with pre-auth token and `Origin` allowlist checks.
  - Changes touching `kestrel_core.h` / `ffi.rs` must update both sides together and add a Swift bridge test if the ABI changes.
- **No hardcoded local paths:** Scripts and build files must derive paths relative to repo root or environment variables.

## Pull Request Process

1. Create a focused branch (`feat/...`, `fix/...`, `docs/...`, `chore/...`).
2. Use concise [Conventional Commits](https://www.conventionalcommits.org/) (`feat(mcp): ...`, `fix(shield): ...`).
3. Keep changes scoped to one problem. Avoid unrelated formatting diffs across untouched files.
4. Run `make test` and include relevant output in the PR description.
5. Update `CHANGELOG.md` under `[Unreleased]` for user-visible changes.
6. New contributors: make sure you are comfortable licensing your contribution under the [Apache License 2.0](LICENSE).

## Reporting Bugs & Security Issues

- **Bugs and features:** Open a GitHub Issue using the provided templates.
- **Security vulnerabilities:** Do **not** open a public issue. Follow [`SECURITY.md`](SECURITY.md).
