<div align="center">

<img src="docs/assets/icon.png" alt="Kestrel" width="104" height="104" />

# Kestrel

**Lightweight, adblock-native, agentic-first macOS browser.**

System WebKit + native AppKit for humans. `adblock-rust` + CaMeL taint-tracking + MCP / Native CDP / WebDriver BiDi for AI agents.  
**Zero Chromium fork · Zero Electron · Zero telemetry.**

<p>
  <a href="https://github.com/suryanshp1/Kestrel/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/suryanshp1/Kestrel/ci.yml?branch=main&style=flat-square&label=CI&color=68B0A1" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-181A1D?style=flat-square" alt="License: Apache-2.0" /></a>
  <a href="#prerequisites"><img src="https://img.shields.io/badge/macOS-15.4%2B%20Apple%20Silicon-181A1D?style=flat-square" alt="macOS 15.4+ Apple Silicon" /></a>
  <a href="#verification"><img src="https://img.shields.io/badge/OWASP%20ASI01--10-19%2F19%20pass-68B0A1?style=flat-square" alt="OWASP ASI01-ASI10: 19/19 pass" /></a>
  <a href="#verification"><img src="https://img.shields.io/badge/telemetry-0%20B-68B0A1?style=flat-square" alt="Zero telemetry" /></a>
</p>

<p>
  <a href="#quick-start">Quick Start</a> ·
  <a href="#highlights">Highlights</a> ·
  <a href="#how-kestrel-compares">Compare</a> ·
  <a href="#connect-agents-via-mcp">MCP Setup</a> ·
  <a href="#cli-cheat-sheet">CLI</a> ·
  <a href="#keyboard-shortcuts">Shortcuts</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="SECURITY.md">Security</a>
</p>

<br />

| Footprint | Memory SLA (idle) | Shield Lookup | CLI Startup | OWASP ASI01–ASI10 | Telemetry |
| :---: | :---: | :---: | :---: | :---: | :---: |
| **`6.19 MB` `.app` · `3.46 MB` `.dmg`** | **`35.0 MB` (`< 60 MB` SLA)** | **`4.30 µs` / lookup** | **`~8–32 ms`** | **`19/19` (`0%` exploit)** | **`0 B`** |

</div>

> Targets **macOS 15.4+ (Sequoia)** on Apple Silicon (`arm64`). Ad-hoc signed with Hardened Runtime.

---

## Highlights

| Area | What Kestrel Ships |
| :--- | :--- |
| **Native macOS Shell**<br />`Sources/KestrelApp` | Swift 6 / AppKit over system `WKWebView` with traffic-light-safe collapsing sidebar, drag-and-drop tab reordering, `⌃Tab` / `⌃⇧Tab` tab cycling, **Private Windows (`⌘⇧N`)**, **HTML5 element fullscreen**, WebContent crash recovery, background tab open, native **Print (`⌘P`)**, resizable `NSSplitView` (`1×` / `2×` / `4×`), Peek overlay, Space Identity editor (`${ENV_VAR}` proxy interpolation), fuzzy `CommandPalette`, live-preview Agent Activity Drawer, and **self-contained lazy zero-cost native DevTools** (Elements picker + Box Model, Console REPL, Network timing + Shield blocks, Page/Storage metadata, View Source; `isInspectable = false` with no external Safari inspector bridge). |
| **Everyday Browsing & Privacy**<br />`Sources/KestrelApp` | Precision `OmniboxView` with **frecency history autocomplete**, **per-site zoom persistence + zoom pill**, **bookmark star toggle**, **privacy-first favicon cache**, tab loading & media indicators (mute + pause all media), inline `FindBarView` with match counts, persistent **Bookmarks** (Netscape HTML export) & **History**, configurable search engine presets (`DuckDuckGo`, `Brave Search`, `Kagi`, `Startpage`, `Google`, or custom HTTPS template), **Site-Info TLS popover** (fail-closed cert trust + per-origin Camera/Mic/Location/Motion permissions), safe external link handling & default browser toggle, **Downloads manager**, **Data & Storage retention controls**, theme/appearance switching, and **strictly opt-in HTTPS update checks** (zero background polls). |
| **3-Layer Adblock Shield**<br />`kestrel-core::shield` & `proxy` | `brave/adblock-rust` 0.13 compiling up to 5 `WKContentRuleList` slots (`750,000` rules max) + isolated cosmetic/scriptlet world (YouTube ad-skip, cookie auto-reject) + token-authenticated Layer-3 loopback egress DLP proxy (`127.0.0.1`, `407` auth guard). |
| **CaMeL Security Engine**<br />`kestrel-core::camel` | Privileged/Quarantined dual-LLM boundary, taint tracking, policy profiles (`readonly`, `trusted`, `lockdown`), CometJacking URL/base64 guards, deterministic Touch ID HITL approval sheets (persuasion prose stripped), hidden macOS Keychain autofill (`autofill_login`), and `flock`-serialized SHA-256 hash-chained JSONL audit log. |
| **Adaptive Task Router**<br />`kestrel-core::router` | Semantic AXTree serializer (`@eN` refs, ~17–120 tokens/step), GFM Markdown converter, optional Lightpanda CDP WebSocket sidecar (`kestrel-core::ws`), and automatic fallback to an isolated offscreen `WKWebView` awaiting `WKNavigationDelegate` completion. |
| **Extensions, Importer & Vault**<br />`kestrel-core` | Upfront `manifest.json` auditor for `WKWebExtension` compatibility (top-30 curated list, explicit consent), offline importer for Arc / Chrome / Safari / Brave / Firefox / Zen / Dia (`0` outbound bytes), and AES-256-GCM zero-knowledge vault (PBKDF2-HMAC-SHA256, 600,000 rounds, v2 with v1 read compatibility). |
| **Internal UI**<br />`Resources/web/` | Local `kestrel://start` hub (`#home`, `#shields`, `#bookmarks`, `#history`, `#downloads`, `#profiles`, `#data`, `#extensions`, `#import`, `#automation`) + `kestrel://webmcp-demo`, built with `Instrument Sans` (SIL OFL 1.1), warm-stone / charcoal palette, strict CSP (`connect-src 'none'`), responsive across `1440` → `320px`. |

---

## How Kestrel Compares

Approximate macOS specs and architectural trade-offs across mainstream, privacy, and AI-native browsers (sizes are typical installed `.app` footprints on Apple Silicon and vary by release/cache state):

| Feature | **Kestrel** | **Safari** | **Orion** | **Brave** | **Chrome** | **Firefox** | **Arc** | **Perplexity Comet** |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Engine** | System WebKit (`WKWebView`) | System WebKit | System WebKit | Chromium (Blink) | Chromium (Blink) | Gecko | Chromium (Blink) | Chromium (Blink) |
| **Installed `.app` size** | **`~6.19 MB`** | Bundled with macOS | `~200–250 MB` | `~250–400 MB`\* | `~400–600 MB`\* | `~500 MB` | `~200–300+ MB`\* | Chromium-class (`~300+ MB`)\* |
| **Open Source** | Yes (Apache-2.0) | Closed (WebKit open) | Closed | Yes (MPL-2.0) | Closed (Chromium open) | Yes (MPL-2.0) | Closed | Closed |
| **Built-in Ad & Tracker Blocking** | `adblock-rust` 0.13 + cosmetic + DLP proxy | ITP + content blockers (ext) | Native blocker | `adblock-rust` Shields | Extension-only (MV3 / uBOL) | Enhanced Tracking Protection + uBO | Basic / ext (uBO) | Built-in adblock |
| **Telemetry** | **`0 B`** (offline by default) | Apple diagnostics (opt-in/settings) | Zero telemetry | Opt-out / privacy-preserving | High by default | Opt-out / configurable | Proprietary cloud sync | Cloud AI + diagnostics |
| **Native Agent Transports** | **MCP** (`stdio`/HTTP), **Native CDP**, **WebDriver BiDi**, **WebMCP** | Safari WebDriver | None | None (CDP flags) | CDP (DevTools) | WebDriver BiDi / Marionette | None | Proprietary built-in assistant |
| **Deterministic Prompt-Injection Defense** | **CaMeL** taint tracking, URL guards, stripped Touch ID HITL, `flock` SHA-256 audit | N/A | N/A | N/A | N/A | N/A | N/A | Classifier + prompt guardrails (`BrowseSafe`) |
| **Platforms & Sync** | macOS 15.4+ `arm64` · Local-only | macOS / iOS / iPadOS · iCloud | macOS / iOS · iCloud | Cross-platform · Sync | Cross-platform · Google | Cross-platform · Mozilla | macOS / Windows / iOS · Arc Sync | Desktop · Perplexity |
| **Extensions** | Curated `WKWebExtension` + manifest auditor | Safari Web Extensions | Chrome / Firefox / Safari | Chrome Web Store (MV3) | Chrome Web Store (MV3) | AMO (full MV2/uBO) | Chrome Web Store | Chrome Web Store |

<sub>\* Bundled Chromium apps grow substantially larger over time due to in-place framework versions, profiles, and caches.</sub>

> [!NOTE]
> **Positioning & trade-offs:** Kestrel is a **local-first macOS agentic browser, not a Chrome replacement**. It intentionally targets **macOS 15.4+ Apple Silicon only**, keeps **all data local** (no cross-device cloud sync), relies on **system WebKit** (inheriting WebKit's compatibility boundaries vs. Chromium/Gecko), and ships a **shared, persistent `WKWebExtension` host** with upfront manifest auditing rather than full Chrome Web Store parity. Use Kestrel when you want a tiny, zero-telemetry macOS browser built for local-first AI agent control and deterministic security boundaries.

---

## Architecture

Built on the **Dual-Lane Hybrid Architecture** — see [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for the full module map, C ABI bridge, and build flow.

```text
┌──────────────────────────────────────────────────────────────────────┐
│  Human Lane · Sources/KestrelApp (Swift 6 + AppKit + WKWebView)      │
│  Sidebar · Spaces · Omnibox · FindBar · SplitView · Peek · Drawer    │
└──────────────────────────┬───────────────────────────────────────────┘
                           │  C ABI bridge + 0600 Unix mcp.sock
┌──────────────────────────▼───────────────────────────────────────────┐
│  Shared Rust Core · Contents/Frameworks/libkestrel_core.dylib (cdylib)│
│  3-Layer Shield · CaMeL + flock Audit · Router · Vault · Ext Auditor  │
└──────────────────────────┬───────────────────────────────────────────┘
                           │  C ABI (@rpath/libkestrel_core.dylib)
┌──────────────────────────▼───────────────────────────────────────────┐
│  CLI & Agent Transports · crates/kestrel-cli (thin ~724 KB binary)    │
│  kestrel mcp (stdio / --slim / --http) · cdp · bidi · fetch · cli    │
└──────────────────────────────────────────────────────────────────────┘
```

---

## Prerequisites

- **macOS 15.4+ (Sequoia)** on Apple Silicon (`arm64`)
- **Rust** stable toolchain (`rustup`, tested with `1.92.0`)
- **Swift 6.1+** (Xcode 16.3+ or macOS Command Line Tools; `make test-swift` handles CLT-only setups automatically)

## Quick Start

### Install via Homebrew (Recommended)

```bash
brew install --cask suryanshp1/tap/kestrel
# Ad-hoc signed builds: clear macOS quarantine on first launch
xattr -cr /Applications/Kestrel.app
```

Direct DMG downloads, SHA-256 verification, and documentation live at [kestrel-web.pages.dev](https://kestrel-web.pages.dev).

### Build from Source

```bash
# 1. Run Rust (94/94), Swift Testing (183/183), and isolated OWASP red-team tests
make test

# 2. Build signed app bundle (dist/Kestrel.app) and DMG (dist/Kestrel-0.1.0-arm64.dmg)
make dmg

# 3. Install to /Applications and launch
rm -rf /Applications/Kestrel.app && ditto dist/Kestrel.app /Applications/Kestrel.app
open -a /Applications/Kestrel.app
```

<details>
<summary><b>Other useful build targets</b></summary>

```bash
make app                      # Build dist/Kestrel.app only
make test-swift               # Run Swift Testing suite (auto-handles CLT-only macOS)
make verify-web               # Audit Resources/web/ across 1440 / 1024 / 768 / 390 / 320px (requires LOOK_SCRIPT)
./scripts/verify-metrics.sh   # Verify size, signature, latency, red-team & telemetry SLAs
```

</details>

---

## Connect Agents via MCP

Attach Claude Code, Cursor, or Codex to Kestrel's `0600` Unix socket (`~/Library/Application Support/Kestrel/mcp.sock`). Add `--slim` to cut the tool schema payload by ~67% (`30` → `10` core tools):

```json
{
  "mcpServers": {
    "kestrel": {
      "command": "/Applications/Kestrel.app/Contents/MacOS/kestrel",
      "args": ["mcp", "--slim"]
    }
  }
}
```

### Exposed MCP Tools

| Mode | Count | Tools |
| :--- | :---: | :--- |
| **Full** (`kestrel mcp`) | 30 | `navigate`, `ax_snapshot`, `click_ref`, `fill_ref`, `select_option`, `hover_ref`, `press_key`, `extract_markdown`, `tabs_list`, `tab_new`, `tab_switch`, `tab_close`, `webmcp_tools`, `webmcp_invoke`, `batch_extract`, `camel_plan`, `autofill_login`, `camel_ai_plan`, `filters_update`, `shield_stats`, `agent_kill`, `screenshot`, `browser_links`, `browser_detect_forms`, `browser_network_requests`, `browser_console_messages`, `scroll_and_wait`, `wait_for_selector`, `handoff_to_human`, `handoff_status` |
| **Slim** (`kestrel mcp --slim`) | 10 | `navigate`, `ax_snapshot`, `click_ref`, `fill_ref`, `extract_markdown`, `tabs_list`, `webmcp_invoke`, `handoff_to_human`, `handoff_status`, `agent_kill` |

`navigate` awaits page load completion before returning (`loaded: true`), and blocked/failed tool responses propagate `isError: true`.

<details>
<summary><b>Native CDP, loopback HTTP MCP & WebDriver BiDi</b></summary>

```bash
# Native Kestrel CDP server backed by WKWebView + mcp.sock (loopback + origin-guard, zero Chromium install)
kestrel cdp status
kestrel cdp serve --port 9222 [--require-token]
# Optional env vars: KESTREL_CDP_TOKEN (>= 32 chars), KESTREL_CDP_ALLOWED_ORIGINS (comma-separated)
# Playwright: chromium.connectOverCDP('ws://127.0.0.1:9222/devtools/browser')
# Puppeteer:  puppeteer.connect({ browserWSEndpoint: 'ws://127.0.0.1:9222/devtools/browser' })

# Authenticated loopback-only HTTP MCP (requires >= 32-char token + Origin allowlist)
export KESTREL_MCP_TOKEN="$(openssl rand -hex 32)"
kestrel mcp --http --port 3000 --slim

# Origin-guarded WebDriver BiDi RFC 6455 server (127.0.0.1 only, pre-upgrade Authorization: Bearer auth)
kestrel bidi 9222
```

</details>

---

## CLI Cheat Sheet

```bash
kestrel status                                                           # Live rule count, audit chain, telemetry_bytes
kestrel cdp serve --port 9222                                            # Native WKWebView CDP server for Playwright/Puppeteer
kestrel cdp status                                                       # Check live GUI socket & open CDP targets
kestrel fetch https://example.com --dump markdown                        # Structured GFM Markdown (--dump markdown|links|ax|text)
kestrel fetch https://example.com --dump links                           # Extracted links JSON
kestrel fetch http://127.0.0.1:8080 --allow-private-network --dump ax    # Local dev opt-in (SSRF blocked by default)
kestrel pool https://example.com https://iana.org                        # Concurrent worker pool batch (up to 5 URLs)
kestrel filters status                                                   # Inspect filter list cache (offline by default)
kestrel filters update                                                   # Opt-in HTTPS download of EasyList/EasyPrivacy/etc.
kestrel shield https://doubleclick.net/pixel.js https://example.com
kestrel ext-audit '{"name":"Ext","manifest_version":3,"permissions":["debugger"]}'
kestrel import                                                           # Detect installed browsers (offline; pass name to import)
kestrel audit                                                            # Verify SHA-256 audit chain + read latest entries
kestrel pipeline "Read summary" https://example.com "Title: Demo"        # Run CaMeL dual-LLM pipeline smoke test
KESTREL_VAULT_PASS='...' kestrel vault encrypt secrets.json              # AES-256-GCM encrypted vault
kestrel redteam                                                          # OWASP ASI01–ASI10 suite
kestrel bench                                                            # adblock-rust lookup microbenchmark
kestrel pin /Applications/Kestrel.app/Contents/MacOS/kestrel             # ASI04 SHA-256 CLI pin
kestrel pin /Applications/Kestrel.app/Contents/Frameworks/libkestrel_core.dylib  # ASI04 SHA-256 core dylib pin
kestrel kill                                                             # Record global kill switch event in audit log
```

> [!TIP]
> **Test isolation:** Set `KESTREL_AUDIT_PATH=/path/to/temp.jsonl` to direct audit log writes away from `~/Library/Application Support/Kestrel/audit/session_audit.jsonl`.

---

## Keyboard Shortcuts

| Shortcut | Action | Shortcut | Action |
| :--- | :--- | :--- | :--- |
| `⌘T` / `⌘⇧T` | New tab / Reopen closed tab | `⌘1`–`⌘9` | Jump to tab |
| `⌘⇧N` | New Private Window | `⌃Tab` / `⌃⇧Tab` | Next / Previous tab |
| `⌘W` | Close tab | `⌘K` | Fuzzy Command Palette |
| `⌘L` | Focus address bar (Omnibox) | `⌘⇧S` | Toggle Sidebar |
| `⌘F` | Inline Find-in-Page | `⌘D` | Cycle Split View (`1×` / `2×` / `4×`) |
| `⌘P` | Print page | `⌃⌘F` | Enter / Exit Full Screen |
| `⌘[` / `⌘]` | Back / Forward | `⌘+` (`⌘=`) / `⌘-` / `⌘0` | Zoom in / out / reset (per-site) |
| `⌘R` / `⌘⇧R` | Reload / Force reload | `⌘⇧A` | Toggle Agent Activity Drawer |
| `⌘⇧[` / `⌘⇧]` | Previous / Next Space | `⌘⇧⎋` | Global Kill Switch (halt all active agent tabs & workers) |
| `⌘⌥D` / `⌘⇧B` | Bookmark page / Show Bookmarks | `⌘Y` / `⌘⌥L` | Show History / Downloads |
| `⌘⌥I` / `⌘⌥C` | Toggle DevTools / Element Picker | `⌘⌥J` / `⌘⌥U` | JavaScript Console / View Page Source |

---

## Verification

| Check | Status | Coverage |
| :--- | :---: | :--- |
| `cargo test --workspace` | **`94/94`** | `60` `kestrel-core` + `34` `kestrel-cli`: shield compilation, URL guard, CaMeL taint policy/pipeline, path-isolated & cross-process `flock` audit chain integrity, proxy `407` auth, PBKDF2 vault v2 + v1 compat, RFC 6455 WebSocket framing, native CDP loopback/origin/SSRF/event-ordering/DOM-cache bounds, strict BiDi origin & pre-upgrade token guards, GFM Markdown tables/lists, self-closing HTML tag safety, MCP tool registry & `isError` propagation, worker pool, and extension auditor. |
| `make test-swift` | **`183/183`** | Swift Testing (`10` suites) on both Xcode and CLT-only macOS: `ProductionFeaturesTests` (bookmarks, frecency history, favicons & `KESTREL_DATA_DIR` isolation, crash recovery, per-site zoom, media tracking/mute, site-info TLS/permissions, external URL guards, search engines, tab cycling/reordering, opt-in update checker), native CDP bridge, fullscreen coordinator, data retention, downloads/theme, DevTools formatters/UI helpers, optimization regressions, live user-scenario probes, and core/bridge helpers. |
| `./scripts/verify-metrics.sh` | **Pass** | `.app`/`.dmg` footprint (`6.19 MB` / `3.46 MB`, SLAs `< 10 MB` / `< 6 MB`), Hardened Runtime signature, `adblock-rust` `< 15 µs` SLA (`4.30 µs` measured), OWASP ASI01–ASI10 (`19/19`, `0%` exploit rate), SHA-256 binary + dylib pins, CLI startup (`~8–32 ms`), idle physical footprint (`35.0 MB`, SLA `< 60 MB`), and `telemetry_bytes: 0`. |
| `make qa` | **`13/13`** | Isolated `dist/Kestrel.app` E2E harness (`Tests/e2e/browser_qa.py`): SSRF/IMDS guards, BiDi/CDP pre-upgrade security matrix, MCP `--slim`, `DOM.getAttributes`, `kestrel://start#<view>` hash routing, PNG screenshot, cookies, and SHA-256 audit chain verification. |
| `make verify-web` | **Pass** | Confirms `Resources/web/` renders cleanly across `1440`, `1024`, `768`, `390`, and `320px`. |

> [!NOTE]
> **Privacy default:** Remote filter lists stay offline (`cached_rules: 0`) until you explicitly run `kestrel filters update` so cold launch makes zero outbound requests.

---

## Contributing & Community

- Read [`CONTRIBUTING.md`](CONTRIBUTING.md) for local setup, coding standards, and pull request workflow.
- Architecture and module boundaries are documented in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).
- Release history lives in [`CHANGELOG.md`](CHANGELOG.md).
- Participation is governed by our [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).

## Security

Do **not** report security issues publicly. Follow [`SECURITY.md`](SECURITY.md) to submit a private vulnerability advisory.

## License

Kestrel is licensed under the [Apache License 2.0](LICENSE). Third-party notices (including bundled `Instrument Sans` under SIL OFL 1.1 and `brave/adblock-rust` under MPL-2.0) are listed in [`NOTICE`](NOTICE) and [`Resources/web/OFL.txt`](Resources/web/OFL.txt).
