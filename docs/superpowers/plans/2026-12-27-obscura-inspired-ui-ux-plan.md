# Kestrel Obscura-Inspired UI/UX & Functionality Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Elevate Kestrel's native AppKit shell, internal Taste-Skill 2.6 web surfaces, and Rust agent runtime by combining Obscura's signature developer/agent workflows (live session preview, identities, structured Markdown extraction, network/console diagnostics, export tools, slim/HTTP MCP) with a high-craft, distraction-free UI/UX overhaul.

**Architecture:** Retain Kestrel's Dual-Lane Hybrid Architecture (AppKit + `WKWebView` Human Lane, `kestrel-core` Rust engine, `kestrel-cli` MCP/BiDi). Introduce focused UI components (`OmniboxView`, `FindBarView`, `LivePreviewStrip`, custom `ApprovalSheetController`) and extend `BrowserStore`, `TabWebViewHost`, `AgentEngine`, `kestrel-core::router`, and `kestrel-cli::mcp` with structured state rather than bloating `MainWindowController` or adding external dependencies.

**Tech Stack:** Swift 6.2 / AppKit / WebKit (`macOS 15.4+`), Rust (`kestrel-core`, `kestrel-cli`), HTML/CSS/JS (`Resources/web/`, Taste Skill 2.6, `Instrument Sans`).

## Global Constraints

- Zero Chromium fork, zero Electron, zero external telemetry (`telemetry_bytes: 0`).
- Preserve Taste Skill 2.6 palette from `Sources/KestrelApp/Theme.swift` and `Resources/web/styles.css` (`#F6F5F2`/`#141517` ground, `#EFEDE8`/`#1B1D20` sidebar, `#1F4B43`/`#68B0A1` accent, `#A63A2B`/`#DF7767` danger, `#825314`/`#DFB069` warn) — no purple, no neon, no decorative glow.
- Never store plaintext proxy passwords in `state.json`; support `${ENV_VAR}` interpolation resolved at runtime only (Obscura `Manage-identities.md` pattern).
- Preserve all OWASP Agentic Top 10 (ASI01–ASI10) guarantees, `0600` Unix socket permissions, and CaMeL HITL stripping of persuasive prose.
- All user-visible modal `NSAlert` interruptions for routine workflows (Find-in-Page, Event Replay, Site Shield inspection) must be replaced with inline or popover UI.
- Every task must keep `cargo test --workspace`, `swift test`, and `make verify-web` green.

## File Structure

### Created Files
- `Sources/KestrelApp/OmniboxView.swift` — Precision address bar with protocol/security glyph, host-vs-path visual hierarchy, loading progress hairline (`WKWebView.estimatedProgress`), Shield status button, and quick Export/Markdown trigger.
- `Sources/KestrelApp/FindBarView.swift` — Inline, non-blocking Find-in-Page bar (match counter, prev/next, case-sensitive toggle, `Esc` dismiss) replacing modal `NSAlert`.
- `Sources/KestrelApp/IdentityEditorSheet.swift` — Obscura-inspired Space/Identity editor (proxy URL with `${ENV_VAR}` template, User-Agent override, timezone, `allowPrivateNetwork` SSRF opt-in, policy preset).
- `Sources/KestrelApp/LiveLanePreviewView.swift` — Live frame thumbnail/screencast viewer for the offscreen `Visual Agent Lane` and active zero-paint workers (`Watch-agent-sessions-live.md` inspiration).
- `Sources/KestrelApp/FuzzyMatcher.swift` — Lightweight subsequence + boundary-bonus fuzzy scorer for `CommandPaletteController`.

### Modified Files
- `Sources/KestrelApp/Models.swift` — Extend `SpaceModel` with Identity fields (`proxyTemplate`, `userAgentOverride`, `timezone`, `allowPrivateNetwork`); add `NetworkLogEntry`, `ConsoleLogEntry`, `ShieldBlockEntry`, `WorkerRunRecord`, and `TabDiagnostics`.
- `Sources/KestrelApp/BrowserStore.swift` — Persist new Space Identity fields (backward-compatible decoding with defaults), add bounded ring buffers for network/console/shield-block events, and expose `allowPrivateNetwork` checks.
- `Sources/KestrelApp/TabWebView.swift` — Wire `estimatedProgress` observer, `WKWebView` console/network JS capture bridge (isolated world), per-tab `createPDF()` / `takeSnapshot()` / structured Markdown dump, and hydrate full `ExtensionHost.extensions` + `disabledShieldHosts` + `networkLog` into `kestrel://`.
- `Sources/KestrelApp/MainWindowController.swift` — Fix traffic-light collision when sidebar collapses (`leadingAnchor` offset animation); swap `NSStackView` split layout for resizable `NSSplitView` with active-pane focus ring; integrate `OmniboxView`, `FindBarView`, Shield popover, and Capture menu.
- `Sources/KestrelApp/SidebarView.swift` — Replace text prefixes (`Lock · `, `Pin · `, `Sleep · `) with SF Symbols + status dots; widen Space switcher pills with policy dots; upgrade Pinned Essentials to compact icon tiles; hover-reveal close buttons; clean two-row footer.
- `Sources/KestrelApp/AgentDrawer.swift` — Add `LiveLanePreviewView` header, segmented tabs (`Activity` / `Network` / `Workers`), inline expandable replay detail drawer (removing modal `NSAlert`), token-savings bar (AXTree vs screenshot), and empty-state guidance.
- `Sources/KestrelApp/ApprovalSheet.swift` — Replace bare `NSAlert` with a deterministic custom `NSPanel` sheet displaying structured key-value grid, risk-level accent bar, monospace payload preview, and Touch ID button.
- `Sources/KestrelApp/CommandPalette.swift` — Wire `FuzzyMatcher`, grouped sections (`Commands`, `Spaces`, `Tabs`, `Export`), SF Symbol icons, and direct URL/search fallback.
- `Sources/KestrelApp/AgentEngine.swift` — Emit live snapshot frames to `LiveLanePreviewView` during offscreen Visual Lane runs; add MCP tools `browser_links`, `browser_detect_forms`, `browser_network_requests`, `browser_console_messages`; upgrade `extract_markdown` to use real DOM-to-Markdown JS.
- `Sources/KestrelApp/WebScripts.swift` — Add `extractMarkdownJS` (iterative DOM-to-Markdown walker stripping scripts/styles/ARIA noise), `extractLinksJS`, `detectFormsJS`, and `consoleCaptureJS`.
- `Sources/KestrelApp/PeekPanel.swift` — Fix hardcoded `72px` host offset, add back/forward/progress hairline, Shield badge, and "Open in Split View".
- `crates/kestrel-core/src/router.rs` — Replace flat plain-text `markdown` with iterative HTML-to-Markdown conversion (headings, links, lists, code, blockquotes, tables).
- `crates/kestrel-core/src/url_guard.rs` — Support `allow_private_network: bool` opt-in parameter for localhost/LAN dev servers (SSRF remains blocked by default).
- `crates/kestrel-cli/src/mcp.rs` — Add `--slim` flag (compact 8-tool schema list to minimize agent context tokens) and optional `--http --port <N>` loopback transport protected by `KESTREL_MCP_TOKEN` + Origin allowlist.
- `crates/kestrel-cli/src/main.rs` — Parse `--slim`, `--http`, `--port`, and `--allow-private-network` flags; add `kestrel fetch <url> --dump markdown|links|ax`.
- `Resources/web/index.html`, `Resources/web/styles.css`, `Resources/web/app.js`, `Resources/web/webmcp-demo.html` — Fix mobile `.k-nav` orphan wrap (horizontal scroll strip with fade edge on `< 640px`), reorganize `Agents & CaMeL` into clean sub-tabs (`Live`, `Policy & Gate`, `MCP & Pool`, `AI & Vault`, `Audit`), add `disabledShieldHosts` allowlist manager + blocked requests ledger, hydrate live `ExtensionHost` catalog, add Identity settings editor row inside `Spaces`, and refine typography/spacing/empty states.

---

### Task 1: Fix Sidebar Collapse Traffic-Light Collision & Resizable Split View

**Files:**
- Modify: `Sources/KestrelApp/MainWindowController.swift:75-210`
- Modify: `Sources/KestrelApp/MainWindowController.swift:329-390`
- Modify: `Sources/KestrelApp/MainWindowController.swift:417-426`
- Test: `Tests/KestrelAppTests/KestrelTests.swift`

**Interfaces:**
- Produces:
  - `MainWindowController.trafficLightSafeInset(sidebarOpen: Bool) -> CGFloat` (returns `74` when collapsed, `12` when open)
  - Resizable `NSSplitView` container in `webContainer` with active-pane border ring

- [ ] **Step 1: Write unit test for toolbar safe-inset calculation**

Add to `Tests/KestrelAppTests/KestrelTests.swift`:
```swift
func testToolbarTrafficLightSafeInset() {
    XCTAssertEqual(MainWindowController.trafficLightSafeInset(sidebarOpen: true), 12)
    XCTAssertEqual(MainWindowController.trafficLightSafeInset(sidebarOpen: false), 74)
}
```

- [ ] **Step 2: Run test to verify failure**

Run: `swift test --filter testToolbarTrafficLightSafeInset`
Expected: FAIL with `type 'MainWindowController' has no member 'trafficLightSafeInset'`.

- [ ] **Step 3: Implement `trafficLightSafeInset` and update `toggleSidebar()` + `NSSplitView`**

In `MainWindowController.swift`:
- Add `private var leftStackLeadingConstraint: NSLayoutConstraint!`
- Add static helper:
```swift
nonisolated static func trafficLightSafeInset(sidebarOpen: Bool) -> CGFloat {
    sidebarOpen ? 12 : 74
}
```
- Bind `leftStackLeadingConstraint = leftStack.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: Self.trafficLightSafeInset(sidebarOpen: true))`
- In `toggleSidebar()`, animate both `sidebarWidthConstraint.constant` and `leftStackLeadingConstraint.constant` inside the same `NSAnimationContext`.
- Replace `NSStackView` split containers in `renderActiveWebViews()` with `NSSplitView` (`dividerStyle = .thin`, `isVertical = true` for dual; nested horizontal + vertical `NSSplitView` for quad) and apply a 1px `KestrelTheme.accent` layer border around the currently active pane when `desiredLayout != .single`.

- [ ] **Step 4: Run tests and verify build**

Run: `swift test --filter testToolbarTrafficLightSafeInset && swift build`
Expected: PASS and clean compile.

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/MainWindowController.swift Tests/KestrelAppTests/KestrelTests.swift
git commit -m "fix(ui): avoid traffic-light overlap on sidebar collapse and make split view resizable"
```

---

### Task 2: Replace Modal Find-in-Page with Inline `FindBarView` & Build `OmniboxView`

**Files:**
- Create: `Sources/KestrelApp/FindBarView.swift`
- Create: `Sources/KestrelApp/OmniboxView.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift`
- Modify: `Sources/KestrelApp/TabWebView.swift` (expose `estimatedProgress` callback)
- Test: `Tests/KestrelAppTests/KestrelTests.swift`

**Interfaces:**
- Produces:
  - `FindBarView`: `onQueryChanged: ((String, Bool, Bool) -> Void)?` (query, forward, caseSensitive), `onDismiss: (() -> Void)?`, `focusInput()`, `updateStatus(_ text: String)`
  - `OmniboxView`: `setURL(_ urlString: String, isSecure: Bool, isInternal: Bool)`, `setProgress(_ progress: Double)`, `setShieldState(enabled: Bool, blockedCount: Int, isInternal: Bool)`, `onSubmit: ((String) -> Void)?`, `onShieldClicked: (() -> Void)?`, `onExportClicked: (() -> Void)?`, `focusAndSelectAll()`

- [ ] **Step 1: Write unit test for URL host-range extraction**

Add to `Tests/KestrelAppTests/KestrelTests.swift`:
```swift
func testOmniboxHostDisplayParts() {
    let parts = OmniboxView.splitURLParts("https://github.com/h4ckf0r0day/obscura?tab=readme")
    XCTAssertEqual(parts.host, "github.com")
    XCTAssertEqual(parts.scheme, "https://")
    XCTAssertEqual(parts.rest, "/h4ckf0r0day/obscura?tab=readme")
}
```

- [ ] **Step 2: Run test to verify failure**

Run: `swift test --filter testOmniboxHostDisplayParts`
Expected: FAIL with `cannot find 'OmniboxView' in scope`.

- [ ] **Step 3: Create `FindBarView.swift` and `OmniboxView.swift`**

`FindBarView.swift` implements a compact 34px floating bar anchored top-right inside `webContainer` using `KestrelTheme.surface`, 1px `KestrelTheme.hairline` border, `NSSearchField`, match-status label, Case-Sensitive button (`Aa`), Previous (`chevron.up`), Next (`chevron.down`), and Close (`xmark`). Pressing `Return` finds next, `Shift+Return` finds previous, `Esc` calls `onDismiss` and returns focus to `WKWebView`.

`OmniboxView.swift` implements a flat rounded container (`cornerRadius = 7`, `KestrelTheme.surface`, 1px `KestrelTheme.hairline`, accent focus ring while editing) containing:
- Leading lock/internal/warning SF Symbol (`lock.fill`, `terminal`, `exclamationmark.triangle`)
- Editable `NSTextField` (borderless inside pill) displaying muted scheme + high-contrast host + muted path when unfocused, full URL when focused
- Trailing compact Shield icon+count pill (`shield.lefthalf.filled`) and Export/Capture icon button (`square.and.arrow.up`)
- Bottom 2px `CALayer` progress hairline animating `WKWebView.estimatedProgress` (auto-fades to `0` at `1.0`).

- [ ] **Step 4: Wire `OmniboxView` and `FindBarView` into `MainWindowController` & observe `estimatedProgress` in `TabWebViewHost`**

Replace `addressField` + standalone `shieldBtn` with `omnibox` and replace `promptFindInPage()`'s `NSAlert` with toggling `findBar.isHidden = false; findBar.focusInput()`. Wire `WKWebView.observe(\.estimatedProgress)` inside `TabWebViewHost` forwarding to `actionHandler?.tabProgressChanged(tabID:progress:)`.

- [ ] **Step 5: Run tests and verify build**

Run: `swift test && swift build`
Expected: PASS and clean compile.

- [ ] **Step 6: Commit**

```bash
git add Sources/KestrelApp/FindBarView.swift Sources/KestrelApp/OmniboxView.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/TabWebView.swift Tests/KestrelAppTests/KestrelTests.swift
git commit -m "feat(ui): add omnibox with progress bar and inline find-in-page"
```

---

### Task 3: High-Craft `SidebarView` & `PeekPanel` Polish

**Files:**
- Modify: `Sources/KestrelApp/SidebarView.swift`
- Modify: `Sources/KestrelApp/PeekPanel.swift`

**Interfaces:**
- Consumes: `BrowserStore.spaces`, `BrowserStore.tabsInActiveSpace`, `BrowserStore.pinnedEssentials`, `KestrelTheme`
- Produces: Polished vertical sidebar with SF Symbol status glyphs, policy color dot on Space pills, compact Essentials grid, hover-reveal close button, and clean two-row footer.

- [ ] **Step 1: Upgrade `TabRowView` in `SidebarView.swift`**

Replace text prefixes (`Lock · `, `Agent · `, `Sleep · `, `Pin · `) with a 14×14 leading `NSImageView` using SF Symbols:
- `isLockdown` → `lock.fill` (`KestrelTheme.danger`)
- `isAgentOwned` → `cpu` (`KestrelTheme.accent`)
- `isHibernated` → `moon.zzz` (`KestrelTheme.inkMuted`)
- `isPinned` → `pin.fill` (`KestrelTheme.inkMuted`)
- Default → monogram/globe `globe` (`KestrelTheme.inkMuted`) or `terminal` for `kestrel://`
Hide the `×` close button (`alphaValue = 0`) unless `isHovered || isActiveState`. Add a subtle 2px left accent bar when `isActiveState`.

- [ ] **Step 2: Upgrade Space switcher pills & Pinned Essentials**

- Render each Space pill with a 6px policy dot (`readonly` → `inkMuted`, `trusted` → `accent`, `lockdown` → `danger`) and full tooltip. Stop truncating aggressively below 14 chars.
- Render Pinned Essentials as compact square-ish icon/2-letter monogram tiles (up to 4 per row, scrollable horizontally) with full-title tooltips.
- Split the cramped footer into two clean rows: top row `Shields` status (`96 rules · 0 blk`), bottom row quiet link buttons (`Shields`, `Agents`, `WebMCP`).

- [ ] **Step 3: Polish `PeekPanel.swift`**

Remove hardcoded `leadingAnchor + 72` offset and align traffic-light clearance properly; add back/forward icon buttons, a 2px `estimatedProgress` hairline, a Shield dot, and an "Open in Split View" button beside "Open in tab".

- [ ] **Step 4: Build & verify**

Run: `swift build && swift test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/SidebarView.swift Sources/KestrelApp/PeekPanel.swift
git commit -m "feat(ui): polish sidebar icons, hover close, space policy dots, and peek bar"
```

---

### Task 4: Custom `CommandPalette` with `FuzzyMatcher` & Deterministic `ApprovalSheet`

**Files:**
- Create: `Sources/KestrelApp/FuzzyMatcher.swift`
- Modify: `Sources/KestrelApp/CommandPalette.swift`
- Modify: `Sources/KestrelApp/ApprovalSheet.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift` (add category, SF Symbol, and direct URL/search fallback item)
- Test: `Tests/KestrelAppTests/KestrelTests.swift`

**Interfaces:**
- Produces:
  - `FuzzyMatcher.score(query: String, target: String) -> Int?` (returns higher score for prefix/word-boundary matches, `nil` when no ordered subsequence match)
  - `CommandPaletteController.ActionItem` extended with `category: String` and `symbolName: String`
  - `ApprovalSheetPresenter.present(...)` rendering a custom borderless-card `NSPanel` sheet instead of `NSAlert`

- [ ] **Step 1: Write unit test for `FuzzyMatcher`**

Add to `Tests/KestrelAppTests/KestrelTests.swift`:
```swift
func testFuzzyMatcherRanksPrefixAndBoundaryMatchesHigher() {
    let exact = FuzzyMatcher.score(query: "shld", target: "Open Shields console")
    let loose = FuzzyMatcher.score(query: "shld", target: "Switch to personal dashboard")
    XCTAssertNotNil(exact)
    XCTAssertNil(FuzzyMatcher.score(query: "zzz", target: "Open Shields console"))
    if let exact, let loose {
        XCTAssertGreaterThan(exact, loose)
    }
}
```

- [ ] **Step 2: Run test to verify failure**

Run: `swift test --filter testFuzzyMatcherRanksPrefixAndBoundaryMatchesHigher`
Expected: FAIL with `cannot find 'FuzzyMatcher' in scope`.

- [ ] **Step 3: Create `FuzzyMatcher.swift` and update `CommandPalette.swift` + `ApprovalSheet.swift`**

- `FuzzyMatcher.swift`: Ordered case-insensitive subsequence scorer awarding +10 for consecutive chars, +8 for start-of-string/word-boundary chars, -1 per gap.
- `CommandPalette.swift`: Rank filtered items by `max(titleScore * 2, subtitleScore)`, group with subtle section labels (`Commands`, `Spaces`, `Tabs`, `Export`), show SF Symbol icon per row, and when query is non-empty append `"Open / Search: <query>"` fallback row that navigates via `MainWindowController`.
- `ApprovalSheet.swift`: Replace `NSAlert` with a clean `NSPanel` sheet featuring:
  - 4px top risk stripe (`critical` → `danger`, `high`/`medium` → `warn`)
  - Explicit badge: `"Deterministic sheet — agent prose stripped (ASI09)"`
  - Structured 2-column key-value grid (`Action`, `Target domain`, `Data origin`, `Risk level`)
  - Scrollable monospace `payloadPreview` box
  - Footer buttons: `Deny action` (`Esc` default) and `Approve with Touch ID` (accent primary).

- [ ] **Step 4: Run tests and verify build**

Run: `swift test && swift build`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/FuzzyMatcher.swift Sources/KestrelApp/CommandPalette.swift Sources/KestrelApp/ApprovalSheet.swift Sources/KestrelApp/MainWindowController.swift Tests/KestrelAppTests/KestrelTests.swift
git commit -m "feat(ui): add fuzzy command palette scoring and custom CaMeL HITL sheet"
```

---

### Task 5: Obscura-Inspired Live Agent Session Preview & Drawer Upgrade

**Files:**
- Create: `Sources/KestrelApp/LiveLanePreviewView.swift`
- Modify: `Sources/KestrelApp/Models.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Modify: `Sources/KestrelApp/AgentDrawer.swift`
- Modify: `Sources/KestrelApp/AgentEngine.swift`
- Test: `Tests/KestrelAppTests/KestrelTests.swift`

**Interfaces:**
- Produces:
  - `NetworkLogEntry`, `ConsoleLogEntry`, `ShieldBlockEntry`, `WorkerRunRecord` in `Models.swift`
  - `BrowserStore.networkLog` (capped at 200), `BrowserStore.consoleLog` (capped at 200), `BrowserStore.shieldBlockLog` (capped at 200), `BrowserStore.workerRuns` (capped at 50)
  - `LiveLanePreviewView.updateFrame(_ image: NSImage?, status: String, url: String?)`
  - `AgentDrawerView` segmented modes: `Activity`, `Network`, `Workers` + inline expandable replay pane (zero modal `NSAlert`) + token-savings readout (`AXTree vs Vision`).

- [ ] **Step 1: Write unit test for bounded diagnostic ring buffers**

Add to `Tests/KestrelAppTests/KestrelTests.swift`:
```swift
@MainActor
func testStoreCapsNetworkAndConsoleLogs() {
    let store = BrowserStore()
    for i in 0..<250 {
        store.recordNetworkEvent(url: "https://example.com/\(i)", method: "GET", status: "blocked", source: "shield", detail: "rule")
    }
    XCTAssertEqual(store.networkLog.count, 200)
    XCTAssertEqual(store.networkLog.first?.url, "https://example.com/249")
}
```

- [ ] **Step 2: Run test to verify failure**

Run: `swift test --filter testStoreCapsNetworkAndConsoleLogs`
Expected: FAIL with missing `recordNetworkEvent` / `networkLog`.

- [ ] **Step 3: Add models, store buffers, `LiveLanePreviewView`, and refactor `AgentDrawer`**

- Add `NetworkLogEntry`, `ConsoleLogEntry`, `ShieldBlockEntry`, `WorkerRunRecord` to `Models.swift`.
- Add capped ring-buffer helpers (`recordNetworkEvent`, `recordConsoleEvent`, `recordShieldBlock`, `recordWorkerRun`) in `BrowserStore.swift`.
- Create `LiveLanePreviewView.swift` — compact 16:10 thumbnail preview frame (`KestrelTheme.ground`, 1px `hairline`, monospace status pill `IDLE` / `LIVE · VISUAL LANE` / `ZERO-PAINT N ACTIVE`) displaying throttled `takeSnapshot` frames (max 2 FPS) from `AgentEngine.ensureOffscreenVisualHost`.
- Refactor `AgentDrawer.swift` to:
  - Pin `LiveLanePreviewView` above the segmented control (`Activity` | `Network` | `Workers`).
  - Add token-efficiency bar comparing recorded AXTree tokens vs modeled 1,500-token vision loop (`estimatedSaved = eventsWithTokens * 1500 - actualTokens`).
  - Replace `inspectSelectedEvent()` modal `NSAlert` with an inline collapsible replay panel at the bottom of the drawer (`Timestamp`, `Target`, `Originating Prompt`, `Approved At`, `Detail`, `Copy JSON`).
  - Render clear empty states when a filter has 0 rows.
- In `AgentEngine.swift`, capture a throttled snapshot from the offscreen `WKWebView` right after `NavigationWaiter.wait` completes and emit via `onLiveFrameUpdated?(image, status, norm)` so users can watch Visual Lane fallback runs live.

- [ ] **Step 4: Run tests and verify build**

Run: `swift test && swift build`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/Models.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/LiveLanePreviewView.swift Sources/KestrelApp/AgentDrawer.swift Sources/KestrelApp/AgentEngine.swift Tests/KestrelAppTests/KestrelTests.swift
git commit -m "feat(agent-ui): add live agent lane preview, network/console buffers, and inline replay"
```

---

### Task 6: Obscura-Inspired Identities (Enhanced Spaces) & Safe Env Interpolation

**Files:**
- Create: `Sources/KestrelApp/IdentityEditorSheet.swift`
- Modify: `Sources/KestrelApp/Models.swift` (`SpaceModel` optional fields with Codable defaults)
- Modify: `Sources/KestrelApp/BrowserStore.swift` (backward-compatible decode + runtime `${ENV_VAR}` proxy resolution helper)
- Modify: `Sources/KestrelApp/TabWebView.swift` (apply `userAgentOverride` to `WKWebView.customUserAgent`)
- Modify: `Sources/KestrelApp/MainWindowController.swift` (open `IdentityEditorSheet` for create/edit Space)
- Test: `Tests/KestrelAppTests/KestrelTests.swift`

**Interfaces:**
- Produces:
  - `SpaceModel` additions: `proxyTemplate: String?`, `userAgentOverride: String?`, `timezone: String?`, `allowPrivateNetwork: Bool`
  - `BrowserStore.resolveEnvTemplate(_ template: String, env: [String: String]) -> String?` (returns `nil` if any referenced `${VAR}` is missing/empty — matches Obscura's fail-closed `${VAR}` rule)

- [ ] **Step 1: Write unit test for `${ENV_VAR}` secret interpolation**

Add to `Tests/KestrelAppTests/KestrelTests.swift`:
```swift
func testEnvTemplateInterpolationFailsClosed() {
    let resolved = BrowserStore.resolveEnvTemplate(
        "http://user:${PROXY_PASS}@proxy.example:8080",
        env: ["PROXY_PASS": "s3cr3t"]
    )
    XCTAssertEqual(resolved, "http://user:s3cr3t@proxy.example:8080")

    let missing = BrowserStore.resolveEnvTemplate(
        "http://user:${MISSING_VAR}@proxy.example:8080",
        env: [:]
    )
    XCTAssertNil(missing)
}
```

- [ ] **Step 2: Run test to verify failure**

Run: `swift test --filter testEnvTemplateInterpolationFailsClosed`
Expected: FAIL with missing `resolveEnvTemplate`.

- [ ] **Step 3: Implement Identity fields, custom Codable defaults, `IdentityEditorSheet`, and UA override**

- Add `proxyTemplate`, `userAgentOverride`, `timezone`, `allowPrivateNetwork` to `SpaceModel` with `init(from:)` defaulting missing keys to `nil` / `false` so existing `state.json` files decode cleanly.
- Implement `BrowserStore.resolveEnvTemplate(_:env:)` rejecting empty/unset `${VAR}` placeholders.
- Warn inside `IdentityEditorSheet` whenever `proxyTemplate` contains a literal password without `${VAR}`.
- Apply `space.userAgentOverride` to `webView.customUserAgent` inside `TabWebViewHost.init`.

- [ ] **Step 4: Run tests and verify build**

Run: `swift test && swift build`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/Models.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/IdentityEditorSheet.swift Sources/KestrelApp/TabWebView.swift Sources/KestrelApp/MainWindowController.swift Tests/KestrelAppTests/KestrelTests.swift
git commit -m "feat(identities): extend Spaces with Obscura-style identity settings and env-var proxy templates"
```

---

### Task 7: Structured Markdown Extraction, Diagnostics & Capture Actions

**Files:**
- Modify: `crates/kestrel-core/src/router.rs` (iterative HTML-to-Markdown conversion)
- Modify: `crates/kestrel-core/src/url_guard.rs` (`validate_url_with_options(..., allow_private_network: bool)`)
- Modify: `Sources/KestrelApp/WebScripts.swift` (`extractMarkdownJS`, `extractLinksJS`, `detectFormsJS`)
- Modify: `Sources/KestrelApp/AgentEngine.swift` (wire real Markdown + `browser_links`, `browser_detect_forms`, `browser_network_requests`, `browser_console_messages`)
- Modify: `Sources/KestrelApp/MainWindowController.swift` (one-click Export menu: `Copy Markdown`, `Export PDF`, `Save Screenshot PNG`, `Copy Links`)
- Test: `crates/kestrel-core/src/router.rs` & `crates/kestrel-core/src/url_guard.rs`

**Interfaces:**
- Produces:
  - `router::html_to_markdown(html: &str, max_chars: usize) -> String`
  - `url_guard::validate_url_with_options(raw_url: &str, profile: &str, allow_private_network: bool) -> UrlValidationResult`
  - `KestrelWebScripts.extractMarkdownJS`, `extractLinksJS`, `detectFormsJS`

- [ ] **Step 1: Write failing Rust unit test for structured Markdown & private-network opt-in**

In `crates/kestrel-core/src/router.rs`:
```rust
#[test]
fn converts_html_structure_to_markdown() {
    let html = r#"<html><body><script>evil()</script><h1>Guide</h1><p>Read <a href="https://example.com">docs</a>.</p><ul><li>One</li><li>Two</li></ul><pre><code>let x = 1;</code></pre></body></html>"#;
    let md = html_to_markdown(html, 1000);
    assert!(md.contains("# Guide"), "got: {}", md);
    assert!(md.contains("[docs](https://example.com)"), "got: {}", md);
    assert!(md.contains("- One"), "got: {}", md);
    assert!(md.contains("```"), "got: {}", md);
    assert!(!md.contains("evil()"), "got: {}", md);
}
```
And in `crates/kestrel-core/src/url_guard.rs`:
```rust
#[test]
fn allows_loopback_only_when_opted_in() {
    assert!(!validate_url_with_options("http://127.0.0.1:3000", "agent_readonly", false).allowed);
    assert!(validate_url_with_options("http://127.0.0.1:3000", "agent_readonly", true).allowed);
}
```

- [ ] **Step 2: Run Rust tests to verify failure**

Run: `cargo test -p kestrel-core converts_html_structure_to_markdown allows_loopback_only_when_opted_in`
Expected: FAIL with missing functions.

- [ ] **Step 3: Implement `html_to_markdown`, `validate_url_with_options`, WebScripts, and Capture menu**

- In `router.rs`, implement an iterative tag-preserving converter covering `h1`–`h6`, `p`, `br`, `li`, `blockquote`, `pre`/`code`, `a[href]`, `img[alt][src]`, and table rows, stripping `<script>`, `<style>`, `<noscript>`, `<svg>`. Feed its output into `AxTreeSnapshot.markdown`.
- In `url_guard.rs`, delegate `validate_url(raw_url, profile)` to `validate_url_with_options(raw_url, profile, false)` so all existing callers stay fail-closed.
- In `WebScripts.swift`, add an iterative DOM-to-Markdown `extractMarkdownJS` walker (no recursion stack overflow on deep SPAs), `extractLinksJS`, and `detectFormsJS`.
- In `AgentEngine.swift`, switch `extract_markdown` to `extractMarkdownJS` and add `browser_links`, `browser_detect_forms`, `browser_network_requests`, and `browser_console_messages`.
- In `MainWindowController.swift`, add `showExportMenu()` triggered by `OmniboxView`'s export icon and Command Palette (`⌘K`): `Copy Markdown`, `Export PDF…` (`WKWebView.createPDF`), `Save Screenshot PNG…` (`WKWebView.takeSnapshot`), and `Copy Links`.

- [ ] **Step 4: Run Rust & Swift tests**

Run: `cargo test --workspace && swift test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/kestrel-core/src/router.rs crates/kestrel-core/src/url_guard.rs Sources/KestrelApp/WebScripts.swift Sources/KestrelApp/AgentEngine.swift Sources/KestrelApp/MainWindowController.swift
git commit -m "feat(extraction): add structured Markdown converter, diagnostics, and native export actions"
```

---

### Task 8: `kestrel mcp --slim`, Authenticated Loopback HTTP MCP & `kestrel fetch --dump`

**Files:**
- Modify: `crates/kestrel-cli/src/mcp.rs`
- Modify: `crates/kestrel-cli/src/main.rs`
- Test: `crates/kestrel-cli/src/mcp.rs`

**Interfaces:**
- Produces:
  - `mcp::run_stdio_server_with_options(slim: bool) -> io::Result<()>`
  - `mcp::run_http_server(port: u16, slim: bool, token: &str, allowed_origins: &[String]) -> io::Result<()>` (binds strictly to `127.0.0.1`; refuses start if `token.len() < 32`)
  - CLI command `kestrel fetch <url> [--dump markdown|links|ax] [--allow-private-network]`

- [ ] **Step 1: Write unit tests for slim schema & HTTP bearer guard**

In `crates/kestrel-cli/src/mcp.rs`:
```rust
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slim_mode_returns_reduced_tool_list() {
        let full = tool_definitions(false);
        let slim = tool_definitions(true);
        assert!(full.as_array().unwrap().len() >= 14);
        assert_eq!(slim.as_array().unwrap().len(), 8);
    }

    #[test]
    fn http_auth_rejects_short_or_wrong_token() {
        let tok = "0123456789abcdef0123456789abcdef";
        assert!(verify_http_auth(&format!("Bearer {}", tok), tok));
        assert!(!verify_http_auth("Bearer wrong", tok));
        assert!(!verify_http_auth("", tok));
    }
}
```

- [ ] **Step 2: Run CLI tests to verify failure**

Run: `cargo test -p kestrel-cli`
Expected: FAIL with mismatched signature / missing `verify_http_auth`.

- [ ] **Step 3: Implement `--slim`, `--http`, and `fetch --dump`**

- Update `tool_definitions(slim: bool)` to expose the 8 core tools in slim mode (`navigate`, `ax_snapshot`, `click_ref`, `fill_ref`, `extract_markdown`, `tabs_list`, `webmcp_invoke`, `agent_kill`) while allowing all tools to still be invoked by name.
- Implement `run_http_server` on `127.0.0.1:<port>` with constant-time bearer check (`KESTREL_MCP_TOKEN`), strict `Origin` rejection unless in `KESTREL_MCP_ALLOWED_ORIGINS`, and bounded 1 MB body cap.
- Add `kestrel fetch <url> --dump markdown|links|ax` using `kestrel_core::url_guard::validate_url_with_options`, `shield::check_url`, and `router::html_to_axtree` / `html_to_markdown`.

- [ ] **Step 4: Run full Rust test & red-team suite**

Run: `cargo test --workspace && cargo run --bin kestrel -- redteam`
Expected: All tests PASS and `exploit_success_rate: "0%"`.

- [ ] **Step 5: Commit**

```bash
git add crates/kestrel-cli/src/mcp.rs crates/kestrel-cli/src/main.rs
git commit -m "feat(cli): add slim MCP mode, authenticated loopback HTTP MCP, and fetch --dump"
```

---

### Task 9: Internal Web Dashboard Overhaul (`Resources/web/`) — Taste Skill 2.6

**Files:**
- Modify: `Resources/web/index.html`
- Modify: `Resources/web/styles.css`
- Modify: `Resources/web/app.js`
- Modify: `Resources/web/webmcp-demo.html`
- Modify: `Sources/KestrelApp/TabWebView.swift` (hydrate `extensions`, `disabledShieldHosts`, `shieldBlockLog`, `workerRuns`)

**Interfaces:**
- Consumes: `window.__kestrelHydrate({ activeSpace, policy, shieldStats, spaces, audit, browsers, filterLists, aiProviders, extensions, disabledShieldHosts, shieldBlockLog, workerRuns, hibernationMinutes })`
- Produces: Clean responsive dashboard passing `make verify-web` across `1440`, `1024`, `768`, `390`, `320px` with zero orphan nav wrap and zero console errors.

- [ ] **Step 1: Fix responsive `.k-nav` orphan wrap & tighten visual rhythm (`styles.css`)**

- Change `.k-nav` to `flex-wrap: nowrap; overflow-x: auto; -webkit-overflow-scrolling: touch; scrollbar-width: none;` with subtle right-edge fade mask on `@media (max-width: 640px)` so `"Import"` never drops onto a lonely second line on `390px` / `320px`.
- Add `.k-subnav` pill strip for sub-sections inside `Agents & CaMeL`.
- Add monospace token class `.k-mono` strictly for hashes, latencies, URLs, rule IDs, and MCP commands (never uppercase micro-labels).
- Add `.k-empty` subtle empty-state styling for empty ledgers (e.g., 0 blocked requests, 0 paused hosts).

- [ ] **Step 2: Reorganize `Agents & CaMeL` into clean sub-tabs & add Shield allowlist / Blocked Ledger (`index.html`, `app.js`)**

- Inside `panel-agents`, add secondary sub-tabs:
  - `Live & Pool` (live worker run history + zero-paint batch runner + WebMCP link)
  - `Policy & Gate` (policy selector + interactive CaMeL taint evaluator)
  - `MCP & CLI` (copyable stdio, `--slim`, and `--http` MCP snippets + `kestrel fetch --dump markdown` quick command)
  - `AI & Vault` (tiered AI provider table + Keychain key manager + AES-256-GCM vault export)
  - `Audit` (hash-chained audit ledger + verify button)
- Inside `panel-shields`, add:
  - `Site exceptions` ledger hydrated from `disabledShieldHosts` with one-click `Re-enable` button (`postNative('enableShieldHost', { host })`).
  - `Recent blocked requests` ledger hydrated from `shieldBlockLog` showing domain, rule, layer, and latency µs.
- Inside `panel-extensions`, replace the hardcoded 5-item sample array in live mode with real `incoming.extensions` hydrated from `ExtensionHost.extensions` (keep sample only when `!hasNativeBridge`).
- Inside `panel-home` (`Spaces`), display Space Identity badges (`Proxy`, `Custom UA`, `LAN dev`) and an `Edit identity` button calling `postNative('editSpaceIdentity', { spaceId })`.
- Update `webmcp-demo.html` to include live invocation history ledger and copyable `kestrel mcp` invocation snippet.

- [ ] **Step 3: Hydrate new fields and handle `enableShieldHost` / `editSpaceIdentity` in `TabWebView.swift`**

Pass `extensions`, `disabledShieldHosts`, `shieldBlockLog`, and `workerRuns` inside `hydrateInternalDashboard()` and add handlers for `enableShieldHost` and `editSpaceIdentity`.

- [ ] **Step 4: Run Taste Skill visual & responsive verification**

Run: `make verify-web && swift build && swift test`
Inspect `.taste-skill/look/overview.jpg`, `desktop.jpg`, and `phone.jpg` to confirm zero findings and single-row scrollable `.k-nav` at `390px` / `320px`.

- [ ] **Step 5: Commit**

```bash
git add Resources/web/index.html Resources/web/styles.css Resources/web/app.js Resources/web/webmcp-demo.html Sources/KestrelApp/TabWebView.swift
git commit -m "feat(web-ui): reorganize agents sub-tabs, add shield allowlist/ledger, fix mobile nav wrap"
```

---

## Final Verification Gate

- [ ] `cargo test --workspace` — all Rust tests pass.
- [ ] `cargo run --release --bin kestrel -- redteam` — `exploit_success_rate: "0%"`.
- [ ] `swift test` — all Swift unit tests pass.
- [ ] `make build && make verify-web` — clean release build, zero Taste-Skill findings across 5 viewports.
- [ ] Manual smoke check in `dist/Kestrel.app`: collapse sidebar (verify traffic lights never overlap `leftStack`), run `⌘F` (inline bar), `⌘K` (fuzzy scoring + URL fallback), run `batch_extract` (live thumbnail in Agent Drawer), open `kestrel://start#shields` (re-enable paused site), and export Markdown/PDF.
