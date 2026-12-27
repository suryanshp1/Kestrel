# Kestrel Architecture

Kestrel uses a **Dual-Lane Hybrid Architecture** that separates interactive human browsing from sandboxed AI-agent automation while sharing a single Rust security and content-blocking core.

```text
┌────────────────────────────────────────────────────────────────────────┐
│ Human Lane · Sources/KestrelApp (Swift 6 + AppKit + System WKWebView)  │
│  MainWindowController · SidebarView · OmniboxView · FindBarView        │
│  TabWebView · PeekPanel · CommandPalette · AgentDrawer · ApprovalSheet │
│  BrowserStore · ExtensionHost · KeychainAutofill · MDMPolicy           │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ C ABI (Sources/CKestrelCore + kestrel_core.h)
                                │ + 0600 Unix Socket (mcp.sock)
┌───────────────────────────────▼────────────────────────────────────────┐
│ Shared Rust Core · crates/kestrel-core (rlib + staticlib)              │
│  shield · filters · proxy · url_guard · camel · camel_pipeline         │
│  router · worker_pool · ws · vault · importer · extension_audit · ffi  │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ rlib
┌───────────────────────────────▼────────────────────────────────────────┐
│ CLI & Agent Transports · crates/kestrel-cli (kestrel binary)           │
│  mcp (stdio / --slim / loopback --http) · bidi (RFC 6455) · CLI cmds   │
└────────────────────────────────────────────────────────────────────────┘
```

## Design Principles

1. **System WebKit, zero Chromium/Electron** — Keeps `.app` and `.dmg` footprint small while inheriting macOS WebKit security updates and Hardened Runtime compatibility.
2. **Offline and zero-telemetry by default** — No outbound analytics or crash reporting. Remote filter list updates (`kestrel filters update`) and browser imports stay strictly explicit/offline.
3. **Deterministic security enforcement** — Security checks live in Rust (`url_guard`, `camel`, `proxy`, `vault`, `extension_audit`) and OS primitives (Touch ID `LocalAuthentication`, macOS `Keychain`, `0600` Unix sockets, `flock`-serialized hash-chained audit logs), never solely in LLM prompts.
4. **Least-privilege local transports** — Agent servers bind to `127.0.0.1` or `0600` Unix sockets, enforcing bearer tokens and `Origin` allowlists prior to request handling or WebSocket upgrade.

## Module Map

### `crates/kestrel-core`

| File | Responsibility |
| --- | --- |
| `shield.rs` | `brave/adblock-rust` 0.13 engine compiling up to 5 `WKContentRuleList` slots (`750k` rules max) |
| `filters.rs` | Offline-first filter list cache & opt-in HTTPS updater |
| `proxy.rs` | Layer-3 loopback egress DLP proxy (`127.0.0.1`, `407` auth guard) |
| `url_guard.rs` | Scheme/SSRF/private-network & CometJacking payload validation |
| `camel.rs` | CaMeL taint tracking, policy profiles (`readonly`, `trusted`, `lockdown`), `flock` SHA-256 hash-chained JSONL audit log |
| `camel_pipeline.rs` | Privileged/Quarantined dual-LLM execution pipeline |
| `router.rs` | Adaptive Task Router, AXTree serializer (`@eN` refs), GFM Markdown conversion |
| `worker_pool.rs` | Isolated offscreen worker coordination |
| `ws.rs` | Minimal RFC 6455 WebSocket framing (Lightpanda CDP sidecar & BiDi transport) |
| `vault.rs` | AES-256-GCM vault (PBKDF2-HMAC-SHA256, 600k rounds, v2 with v1 read compatibility) |
| `importer.rs` | Offline importer for Arc/Chrome/Safari/Brave/Firefox/Zen/Dia |
| `extension_audit.rs` | Upfront `manifest.json` auditor for `WKWebExtension` compatibility |
| `ffi.rs` | C ABI exports declared in `include/kestrel_core.h` |

### `crates/kestrel-cli`

| File | Responsibility |
| --- | --- |
| `main.rs` | CLI commands (`status`, `fetch`, `filters`, `shield`, `ext-audit`, `vault`, `redteam`, `bench`, `pin`, `pipeline`) |
| `mcp.rs` | MCP server over stdio, `0600` Unix socket, `--slim` (8 core tools vs 20 full), and optional token-guarded loopback `--http` |
| `bidi.rs` | Origin- and token-guarded WebDriver BiDi WebSocket server (`127.0.0.1` only) |

### `Sources/KestrelApp` (Highlights)

| File(s) | Responsibility |
| --- | --- |
| `main.swift`, `AppDelegate.swift`, `MainWindowController.swift` | App lifecycle, window layout, Split View (`1×`/`2×`/`4×`), traffic-light-safe toolbar |
| `BrowserStore.swift`, `Models.swift`, `TabWebView.swift`, `WebScripts.swift` | Spaces, tabs, navigation lifecycle, isolated cosmetic/scriptlet world |
| `OmniboxView.swift`, `SidebarView.swift`, `FindBarView.swift`, `PeekPanel.swift`, `CommandPalette.swift`, `FuzzyMatcher.swift`, `Theme.swift` | Native AppKit chrome & navigation UX |
| `AgentEngine.swift`, `AgentDrawer.swift`, `LiveLanePreviewView.swift`, `AIProvider.swift` | Agent execution bridge, live preview drawer, global kill switch |
| `ApprovalSheet.swift`, `KeychainAutofill.swift`, `IdentityEditorSheet.swift`, `ExtensionHost.swift`, `MDMPolicy.swift` | Touch ID HITL approvals, Keychain credential injection, `${ENV_VAR}` space identity editor, extension host, Jamf/Kandji MDM policy |
| `Bridge.swift` | Swift wrapper over `CKestrelCore` (`Sources/CKestrelCore/module.modulemap`) |

## Build & Packaging Flow

1. `cargo build --release --workspace` produces `target/release/libkestrel_core.a` and `target/release/kestrel`.
2. `swift build -c release` links `KestrelApp` against `libkestrel_core.a` and system macOS frameworks (`AppKit`, `WebKit`, `LocalAuthentication`, `Security`, `UniformTypeIdentifiers`).
3. `scripts/build-app.sh` assembles `dist/Kestrel.app` with `Resources/Info.plist`, `Resources/AppIcon.icns`, `Resources/web/`, and signs both binaries with Hardened Runtime and minimal entitlements (`Resources/Kestrel.entitlements`).
4. `scripts/make-dmg.sh` packages `dist/Kestrel-0.1.0-arm64.dmg`.
5. `scripts/notarize.sh` performs Developer ID signing, notarization, and stapling when Apple credentials are provided.

## Security & Audit Isolation

- Audit logs default to `~/Library/Application Support/Kestrel/audit/session_audit.jsonl`.
- Override with `KESTREL_AUDIT_PATH=/path/to/temp.jsonl` in tests, CI, and smoke scripts.
- Environment variables: `KESTREL_AUDIT_PATH`, `KESTREL_MCP_TOKEN`, `KESTREL_MCP_ALLOWED_ORIGINS`, `KESTREL_VAULT_PASS`.
