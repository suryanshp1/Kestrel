# Kestrel Architecture

Kestrel uses a **Dual-Lane Hybrid Architecture** that separates interactive human browsing from sandboxed AI-agent automation while sharing a single dynamically linked Rust security and content-blocking core.

```text
┌────────────────────────────────────────────────────────────────────────┐
│ Human Lane · Sources/KestrelApp (Swift 6 + AppKit + System WKWebView)  │
│  MainWindowController · SidebarView · OmniboxView · FindBarView        │
│  TabWebView · TabRPCDispatcher · PeekPanel · CommandPalette            │
│  DevToolsView · ReaderModeController · TreeTabOrganizer · PDFViewer    │
│  AgentDrawer · ApprovalSheet · BrowserStore · ExtensionHost · MDM      │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ C ABI (Sources/CKestrelCore + kestrel_core.h)
                                │ + 0600 Unix Socket (mcp.sock)
┌───────────────────────────────▼────────────────────────────────────────┐
│ Shared Rust Core · Contents/Frameworks/libkestrel_core.dylib (cdylib)  │
│  shield · filters · proxy · url_guard · camel · camel_pipeline         │
│  router · http_client · worker_pool · ws · vault · importer            │
│  extension_audit · watchdog · util · ffi                               │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ C ABI (@rpath/libkestrel_core.dylib)
┌───────────────────────────────▼────────────────────────────────────────┐
│ CLI & Agent Transports · crates/kestrel-cli (thin kestrel binary)      │
│  mcp (stdio / --slim / loopback --http) · cdp · bidi · CLI commands    │
└────────────────────────────────────────────────────────────────────────┘
```

## Design Principles

1. **System WebKit, zero Chromium/Electron** — Keeps `.app` and `.dmg` footprint small while inheriting macOS WebKit security updates and Hardened Runtime compatibility.
2. **Offline and zero-telemetry by default** — No outbound analytics or crash reporting. Remote filter list updates (`kestrel filters update`), update checks (`UpdateChecker`), and browser imports stay strictly explicit/opt-in.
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
| `http_client.rs` | Safe zero-paint HTTP client with SSRF and redirect validation |
| `camel.rs` | CaMeL taint tracking, policy profiles (`readonly`, `trusted`, `lockdown`), `flock` SHA-256 hash-chained JSONL audit log |
| `camel_pipeline.rs` | Privileged/Quarantined dual-LLM execution pipeline |
| `router.rs` | Adaptive Task Router, AXTree serializer (`@eN` refs), GFM Markdown conversion |
| `worker_pool.rs` | Isolated offscreen worker coordination |
| `ws.rs` | Minimal RFC 6455 WebSocket framing (Lightpanda CDP sidecar & BiDi transport) |
| `vault.rs` | AES-256-GCM vault (PBKDF2-HMAC-SHA256, 600k rounds, v2 with v1 read compatibility) |
| `importer.rs` | Offline importer for Arc/Chrome/Safari/Brave/Firefox/Zen/Dia |
| `extension_audit.rs` | Upfront `manifest.json` auditor for `WKWebExtension` compatibility |
| `watchdog.rs` | Resource/runtime watchdog helpers |
| `util.rs` | Constant-time comparisons, origin validation, HTTP header parsing, lock recovery |
| `ffi.rs` | Panic-guarded C ABI exports declared in `include/kestrel_core.h` |

### `crates/kestrel-cli`

| File | Responsibility |
| --- | --- |
| `main.rs` | CLI commands (`status`, `cdp`, `fetch`, `filters`, `shield`, `ext-audit`, `vault`, `redteam`, `bench`, `pin`, `pipeline`, `kill`) |
| `core_ffi.rs` | Runtime bindings against `@rpath/libkestrel_core.dylib` |
| `mcp.rs` | MCP server over stdio, `0600` Unix socket, `--slim`, and optional token-guarded loopback `--http` |
| `mcp_tools.rs` | MCP tool schemas, annotations (`readOnlyHint`/`destructiveHint`), slim filter, untrusted-content wrappers |
| `cdp.rs` | Native Kestrel CDP server backed by `WKWebView` + `mcp.sock` |
| `bidi.rs` | Origin- and token-guarded WebDriver BiDi WebSocket server (`127.0.0.1` only) |

### `Sources/KestrelApp` (Highlights)

| File(s) | Responsibility |
| --- | --- |
| `main.swift`, `AppDelegate.swift`, `MainWindowController.swift`, `MainWindowOrionFeatures.swift`, `MainWindowPaletteAndExports.swift` | App lifecycle, window layout, Split View (`1×`/`2×`/`4×`), traffic-light-safe toolbar, exports |
| `BrowserStore.swift`, `Models.swift`, `TabWebView.swift`, `TabRPCDispatcher.swift`, `WebScripts.swift` | Spaces, tabs, navigation lifecycle, privileged RPC router, isolated cosmetic/scriptlet world |
| `OmniboxView.swift`, `OmniboxSuggestions.swift`, `SidebarView.swift`, `FindBarView.swift`, `PeekPanel.swift`, `CommandPalette.swift`, `FuzzyMatcher.swift`, `Theme.swift`, `TreeTabOrganizer.swift`, `TabSwitcherHUD.swift` | Native AppKit chrome, tree tabs, tab switcher HUD, navigation UX |
| `DevToolsView.swift`, `DevToolsSubviews.swift`, `DevToolsModels.swift`, `DevToolsScripts.swift`, `MainWindowDevTools.swift` | Self-contained lazy native DevTools (Elements, Console, Network, Storage, Source) |
| `ReaderModeController.swift`, `ReadingListStore.swift`, `PDFViewerWindowController.swift`, `DownloadManager.swift`, `DownloadsPopoverView.swift`, `BookmarksStore.swift`, `HistoryStore.swift`, `FaviconService.swift`, `SiteInfoPopover.swift`, `SiteCustomization.swift` | Everyday browsing, reader mode, reading list, PDF viewer, downloads, privacy & site permissions |
| `AgentEngine.swift`, `AgentEngineCDP.swift`, `AgentDrawer.swift`, `LiveLanePreviewView.swift`, `AIProvider.swift` | Agent execution bridge, CDP command dispatch, live preview drawer, global kill switch |
| `ApprovalSheet.swift`, `KeychainAutofill.swift`, `IdentityEditorSheet.swift`, `ExtensionHost.swift`, `MDMPolicy.swift`, `UpdateChecker.swift`, `DataMaintenanceService.swift` | Touch ID HITL approvals, Keychain credential injection/management, `${ENV_VAR}` space identity editor, extension host, Jamf/Kandji MDM policy, opt-in signed update checks, retention |
| `Bridge.swift` | Swift wrapper over `CKestrelCore` (`Sources/CKestrelCore/module.modulemap`) |

## Build & Packaging Flow

1. `cargo build --release -p kestrel-core` and `cargo build --release -p kestrel-cli` produce `target/release/libkestrel_core.dylib` and the thin `target/release/kestrel` binary.
2. `swift build -c release -Xswiftc -Osize` links `KestrelApp` against `libkestrel_core.dylib` and system macOS frameworks (`AppKit`, `WebKit`, `PDFKit`, `LocalAuthentication`, `Security`, `UniformTypeIdentifiers`, `CryptoKit`).
3. `scripts/build-app.sh` assembles `dist/Kestrel.app` (`Contents/Frameworks/libkestrel_core.dylib`, `Contents/MacOS/KestrelApp`, `Contents/MacOS/kestrel`, `Resources/Info.plist`, `Resources/AppIcon.icns`, `Resources/web/`, `Resources/extensions/`), archives `.dSYM` bundles into `dist/dSYM/`, strips release binaries, and signs with Hardened Runtime (`Resources/Kestrel.entitlements`).
4. `scripts/check-abi.sh` verifies C ABI parity between `crates/kestrel-core/src/ffi.rs` and `crates/kestrel-core/include/kestrel_core.h`.
5. `scripts/make-dmg.sh` packages `dist/Kestrel-0.1.0-arm64.dmg`.
6. `scripts/notarize.sh` performs Developer ID signing, notarization, and stapling when Apple credentials are provided.

## Security & Audit Isolation

- Audit logs default to `~/Library/Application Support/Kestrel/audit/session_audit.jsonl`.
- Override with `KESTREL_AUDIT_PATH=/path/to/temp.jsonl` in tests, CI, and smoke scripts.
- Environment variables: `KESTREL_AUDIT_PATH`, `KESTREL_MCP_TOKEN`, `KESTREL_MCP_ALLOWED_ORIGINS`, `KESTREL_CDP_TOKEN`, `KESTREL_CDP_ALLOWED_ORIGINS`, `KESTREL_VAULT_PASS`.
