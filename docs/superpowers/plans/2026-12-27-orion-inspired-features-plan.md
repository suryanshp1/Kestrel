# Kestrel Orion-Inspired Features Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the high-value, lightweight, local-first features missing from Kestrel compared to Orion Browser for macOS (`orionbrowser.com/platforms/macos`), while keeping Kestrel `< 10 MB` `.app`, `< 60 MB` idle RSS, `0 B` telemetry, and zero third-party dependencies.

**Architecture:** Extend Kestrel's existing Swift 6.1 / AppKit / WebKit modules without new external crates or packages. Reuse `BrowserStore`'s bounded LRU per-host dictionary pattern for website customization (`forceDark`, `killSticky`, `unlockCopyPaste`, `blockWebfonts`, `blockJS`), reuse `PeekOverlayController` for external link preview, reuse `parentTabID` for collapsible tree tabs, reuse `kestrel://` strict-CSP rendering for Reader Mode, and gate macOS-native `Translation` and `PDFKit` behind lazy on-demand paths so cold-start RSS stays flat.

**Tech Stack:** Swift 6.1, AppKit, WebKit (`WKWebView`, `WKContentWorld`), Foundation, `IOKit.ps`, `PDFKit` (system framework), `Translation` (macOS 15+ system framework, optional availability guard), Swift Testing (`make test-swift`).

## Global Constraints

- Target platform: **macOS 15.4+ (Sequoia)** on Apple Silicon (`arm64`), Swift 6.1 (`Package.swift`).
- Zero new third-party dependencies (Apple system frameworks only).
- App bundle SLA: **`< 10 MB` `.app`** and **`< 6 MB` `.dmg`** (current baseline: `8.7 MB` / `4.5 MB`).
- Idle memory SLA: **`< 60 MB` physical footprint** (lazy creation only for Reader, PDF viewer, Translation, and Visual Tab Switcher).
- Privacy default: **`0 B` background telemetry** and zero unprompted outbound requests (Wayback Machine, Translation model download, etc. are strictly user-initiated).
- Security: keep `file://` blocked inside `WKWebView`; keep `isInspectable = false`; keep CSP `connect-src 'none'` on `kestrel://` internal pages; validate all URLs through `KestrelCoreBridge.validateURL` / `BookmarksStore.validateHTTPURL`.
- Tests must pass via `make test-swift` and `./scripts/verify-metrics.sh`.

---

## Feature Triage: Orion macOS vs. Kestrel

### Already Shipped in Kestrel
| Orion Feature | Kestrel Status |
| :--- | :--- |
| Ad & Tracker Blocking | **Ahead:** `adblock-rust` 0.13 (5 `WKContentRuleList` slots) + isolated cosmetic/scriptlet world + DLP proxy |
| Containers | **Shipped:** Isolated Spaces backed by cached `WKWebsiteDataStore(forIdentifier:)` + ephemeral Agent Sandbox |
| Pinned Tabs | **Shipped:** `isPinned`, collapsible `PinTileButton` row in `SidebarView.swift` |
| Overflow Menu | **Shipped:** Minimal toolbar + `moreBtn` ellipsis menu in `MainWindowController.swift` |
| Performance / Light RAM / Zero Telemetry | **Ahead:** `8.7 MB` `.app`, `< 60 MB` idle RSS, `0 B` telemetry |
| Link Preview (in-app) | **Shipped:** `PeekOverlayController` (`⇧+Click` inside Kestrel) |
| Website Settings (partial) | **Shipped:** `SiteInfoPopover` (TLS summary, Shields toggle, per-tab JS pause, Camera/Mic/Location/Motion permissions, clear site data) |
| Vertical Tree Tabs (partial) | **Partial:** `parentTabID` exists + indenting (`22pt`) + direct-child close, missing collapse/expand & recursive subtree close |
| Low Power Mode (partial) | **Partial:** Configurable auto-hibernation loop with media/split/pinned vetoes, missing battery/macOS Low Power awareness |

### Explicitly Skipped (and Why)
| Orion Feature | Decision | Rationale |
| :--- | :--- | :--- |
| Sync Across Devices | **Skip** | Requires cloud backend/account state; contradicts Kestrel's local-only, zero-telemetry architecture |
| Password Manager (cross-browser sync) | **Skip** | User explicitly skipped cross-browser session sharing; Kestrel already supports Bitwarden/1Password/Proton Pass via `WKWebExtension` + Keychain autofill |
| Browser Border (Orion+ gradient/animated edges) | **Skip** | Cosmetic bloat; clashes with Kestrel's restrained warm-stone/charcoal architectural aesthetic |
| Exclusive Liquid Glass Port | **Skip** | Requires macOS 26 Tahoe SDK; Kestrel targets macOS 15.4+ Sequoia |
| Exclusive Dock Icons | **Skip** | Bloats `.app` asset bundle for zero functional value |
| Programmable Toolbar Buttons (arbitrary JS/code) | **Skip** | Unnecessary code-execution/XSS surface in chrome; `⌘K` Command Palette + MCP cover power workflows safely |
| Full Chrome/Firefox/Safari Store Auto-Installer | **Skip** | Huge attack surface & maintenance cost; keep Kestrel's curated `manifest.json`-audited `WKWebExtension` flow |
| Separate `.app` Dock Wrappers per Profile | **Skip** | Code-signing/TCC/bundle bloat; add lightweight emoji/symbol badge per Space instead |

### Planned Additions (3 Independently Shippable Phases)

| Phase | Features | Effort | RSS / Size Impact |
| :--- | :--- | :--- | :--- |
| **Phase 1 — High-Leverage Quick Wins** | Float on Top, Focus Mode, Compact Mode, Internet Archive (Wayback), Edit Text on Page, Picture in Picture (PiP), External Link Preview (`Peek`), Collapsible Recursive Tree Tabs | Small (~1–2 days) | `< 30 KB` binary, `0 B` idle RSS |
| **Phase 2 — Per-Site Power & Reading** | Per-Host `SiteCustomization` (`forceDark`, `killSticky`, `unlockCopyPaste`, `blockWebfonts`, `blockJS`) wired into `SiteInfoPopover`, Client-side **Reader Mode**, **Reading List** | Medium (~2–3 days) | `< 60 KB` binary, `0 B` idle RSS |
| **Phase 3 — Native macOS Craft** | Battery-aware **Low Power Mode**, Lazy **Visual Tab Switcher HUD**, **On-device Translation** (`Translation.framework`), **Local PDF Reader** (`PDFKit` window separate from `WKWebView`), **Move Tab to Space / Window**, Space icon badge | Medium (~2–3 days) | `< 80 KB` binary, `0 B` idle RSS (all lazy) |

---

## File Structure

### New Files
- `Sources/KestrelApp/SiteCustomization.swift` — Pure, testable model for per-host overrides (`forceDark`, `killSticky`, `unlockCopyPaste`, `blockWebfonts`, `blockJS`), bounded LRU serialization, and CSS/JS generator.
- `Sources/KestrelApp/ReaderModeController.swift` — Pure article HTML sanitizer + `kestrel://` Reader Mode overlay/tab builder (zero external JS, strict CSP `script-src 'none'`).
- `Sources/KestrelApp/ReadingListStore.swift` — Persisted JSON Reading List (mirrors `BookmarksStore.swift`, `maxItems = 500`, unread/read toggle, private-mode no-op).
- `Sources/KestrelApp/TabSwitcherHUD.swift` — Lazy `NSPanel` visual tab switcher triggered on `⌃Tab` / `⌃⇧Tab` hold (captures snapshots only while visible; releases all images on dismiss).
- `Sources/KestrelApp/PDFViewerWindowController.swift` — Native `PDFKit.PDFView` window for local `.pdf` files so `WKWebView` keeps `file://` permanently blocked.
- `Sources/KestrelApp/PowerMonitor.swift` — Thin wrapper over `ProcessInfo.processInfo.isLowPowerModeEnabled` and `IOKit.ps` battery state to return effective hibernation minutes.
- `Sources/KestrelApp/TreeTabOrganizer.swift` — Pure tree-flattening, visibility filtering (collapsed ancestors), hidden-child counts, and recursive descendant lookup over `[BrowserTabModel]`.
- `Tests/KestrelAppTests/OrionFeaturesTests.swift` — Unit tests covering every pure model/state machine across Phases 1–3.

### Modified Files
- `Sources/KestrelApp/Models.swift` — Add optional `iconSymbol: String?` / `badgeEmoji: String?` on `SpaceModel` (backwards-compatible `Codable`).
- `Sources/KestrelApp/BrowserStore.swift` — Add `siteCustomizations` (LRU, persisted in `state.json`), `collapsedParentTabIDs: Set<UUID>`, `readingListStore`, `lowPowerModeEnabled`, `externalLinksOpenInPeek`, `moveTab(id:toSpace:)`, and recursive `closeChildTabs(of:)`.
- `Sources/KestrelApp/WebScripts.swift` — Add `togglePiPJS`, `toggleDesignModeJS`, `unlockCopyPasteJS`, `readerExtractJS`.
- `Sources/KestrelApp/TabWebView.swift` — Inject per-host `SiteCustomization` script/CSS in `kestrel-shield` world; apply per-host `blockJS` in `decidePolicyFor` / `allowsContentJavaScript`; add Wayback Machine button to `renderErrorPage`.
- `Sources/KestrelApp/SiteInfoPopover.swift` — Add compact toggles for `Force Dark`, `Kill Sticky`, `Unlock Copy`, `Block Webfonts`, and persistent `Disable JS (This Site)`.
- `Sources/KestrelApp/SidebarView.swift` — Use `TreeTabOrganizer` for collapse chevrons, hidden-descendant badge, and recursive close menu item; add "Move to Space" submenu; display Space icon badge.
- `Sources/KestrelApp/MainWindowController.swift` — Hold `toolbarHeightConstraint` (Compact Mode), add `isFloatingOnTop` (`window.level`), `isFocusMode` (reuse chrome-hide constraints), PiP/DesignMode/Wayback/Reader actions, and `moreBtn` menu entries.
- `Sources/KestrelApp/MainWindowPaletteAndExports.swift` — Register Command Palette entries for all new actions.
- `Sources/KestrelApp/AppDelegate.swift` — Route external URLs to `PeekOverlayController` when preference is enabled (or `⇧` held); add View menu items (Float on Top, Focus Mode, Compact Mode, Reader Mode); handle `.pdf` file opens via `PDFViewerWindowController`.
- `Package.swift` — Link `PDFKit` (and weak-link/import `Translation` on macOS 15+).
- `Resources/Info.plist` — Optional `CFBundleDocumentTypes` entry for `com.adobe.pdf` (Task 10 only).

---

# Phase 1: High-Leverage Quick Wins

### Task 1: Float on Top, Focus Mode, and Compact Mode

**Files:**
- Modify: `Sources/KestrelApp/MainWindowController.swift:25-395`
- Modify: `Sources/KestrelApp/MainWindowPaletteAndExports.swift:125-185`
- Modify: `Sources/KestrelApp/AppDelegate.swift:310-370`
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces on `MainWindowController`:
  - `var isFloatingOnTop: Bool`
  - `var isFocusMode: Bool`
  - `var isCompactMode: Bool`
  - `@objc func toggleFloatOnTop()`
  - `@objc func toggleFocusMode()`
  - `@objc func toggleCompactMode()`
- Pure helper `WindowChromePolicy` (in `MainWindowController.swift` or `Models.swift`):
  - `static func toolbarHeight(compact: Bool) -> CGFloat` (`34` vs `46`)
  - `static func windowLevel(floating: Bool) -> NSWindow.Level` (`.floating` vs `.normal`)

- [ ] **Step 1: Write failing tests for `WindowChromePolicy`**

```swift
import Testing
@testable import KestrelApp

@Suite("OrionFeaturesTests")
struct OrionFeaturesTests {
    @Test("Window chrome policy heights and levels")
    func windowChromePolicy() {
        #expect(WindowChromePolicy.toolbarHeight(compact: false) == 46)
        #expect(WindowChromePolicy.toolbarHeight(compact: true) == 34)
        #expect(WindowChromePolicy.windowLevel(floating: true) == .floating)
        #expect(WindowChromePolicy.windowLevel(floating: false) == .normal)
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter OrionFeaturesTests`
Expected: FAIL with `cannot find 'WindowChromePolicy' in scope`

- [ ] **Step 3: Implement `WindowChromePolicy` and wire constraints in `MainWindowController`**

Add:
```swift
enum WindowChromePolicy {
    nonisolated static let compactModeKey = "kestrel.compactMode"
    nonisolated static let standardToolbarHeight: CGFloat = 46
    nonisolated static let compactToolbarHeight: CGFloat = 34

    nonisolated static func toolbarHeight(compact: Bool) -> CGFloat {
        compact ? compactToolbarHeight : standardToolbarHeight
    }

    nonisolated static func windowLevel(floating: Bool) -> NSWindow.Level {
        floating ? .floating : .normal
    }
}
```
Store `private var toolbarHeightConstraint: NSLayoutConstraint!` (initialized to `WindowChromePolicy.toolbarHeight(compact: isCompactMode)`), `private(set) var isFloatingOnTop = false`, `private(set) var isFocusMode = false`, `private(set) var isCompactMode = UserDefaults.standard.bool(forKey: WindowChromePolicy.compactModeKey)`.

Implement:
- `toggleFloatOnTop()`: toggles `isFloatingOnTop`, sets `window?.level = WindowChromePolicy.windowLevel(floating: isFloatingOnTop)`, logs event.
- `toggleCompactMode()`: toggles `isCompactMode`, persists to `UserDefaults`, animates `toolbarHeightConstraint.constant`.
- `toggleFocusMode()`: saves `(wasSidebarOpen, wasDrawerOpen)` before hiding `toolbar`, `topRule`, `sidebar`, `sidebarResizeHandle`, `agentDrawer`, activating `fsEdgeConstraints` (guarding against `fullscreenState.isElementFullscreenActive` so HTML5 video fullscreen stays authoritative). Restores exact snapshot when toggled off.
- Add menu items to `showMoreMenu` and `showCommandPalette()` (`⌃⌘P` or `⌘⇧F` for Focus Mode — avoid conflicting with `⌘F` Find-in-Page and `⌃⌘F` Fullscreen).

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/MainWindowPaletteAndExports.swift Sources/KestrelApp/AppDelegate.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(chrome): add Float on Top, Focus Mode, and Compact Mode"
```

---

### Task 2: Wayback Machine, Edit Text on Page, and Picture in Picture (PiP)

**Files:**
- Modify: `Sources/KestrelApp/WebScripts.swift`
- Modify: `Sources/KestrelApp/TabWebView.swift:560-593`
- Modify: `Sources/KestrelApp/MainWindowController.swift:1100-1180`
- Modify: `Sources/KestrelApp/MainWindowPaletteAndExports.swift`
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces in `KestrelWebScripts`:
  - `static let toggleDesignModeJS: String`
  - `static let togglePiPJS: String`
  - `static func waybackURL(for rawURL: String) -> String?` (pure validator returning `https://web.archive.org/web/*/<encoded>` only for valid `http`/`https` URLs; rejects `kestrel://`, `file://`, `javascript:`, private IPs/localhost via `BookmarksStore.validateHTTPURL`)

- [ ] **Step 1: Write failing tests for `waybackURL`**

```swift
@Test("Wayback URL builder validates HTTP(S) only")
func waybackURLValidation() {
    #expect(KestrelWebScripts.waybackURL(for: "https://example.com/gone") == "https://web.archive.org/web/*/https://example.com/gone")
    #expect(KestrelWebScripts.waybackURL(for: "kestrel://start") == nil)
    #expect(KestrelWebScripts.waybackURL(for: "file:///etc/passwd") == nil)
    #expect(KestrelWebScripts.waybackURL(for: "javascript:alert(1)") == nil)
    #expect(KestrelWebScripts.waybackURL(for: "not a url") == nil)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter waybackURLValidation`
Expected: FAIL

- [ ] **Step 3: Implement helpers and wire actions**

In `WebScripts.swift`:
```swift
static func waybackURL(for rawURL: String) -> String? {
    guard let validated = BookmarksStore.validateHTTPURL(rawURL) else { return nil }
    guard let parsed = URL(string: validated.normalized),
          let host = parsed.host?.lowercased(),
          host != "localhost", host != "127.0.0.1", host != "::1",
          !host.hasSuffix(".local") else { return nil }
    return "https://web.archive.org/web/*/\(validated.normalized)"
}

static let toggleDesignModeJS = #"""
(() => {
  const on = document.designMode === 'on';
  document.designMode = on ? 'off' : 'on';
  document.body.style.outline = on ? '' : '2px dashed #68B0A1';
  document.body.style.outlineOffset = on ? '' : '-2px';
  return on ? 'off' : 'on';
})();
"""#

static let togglePiPJS = #"""
(async () => {
  const videos = Array.from(document.querySelectorAll('video'))
    .filter(v => v.readyState >= 2 && v.videoWidth > 0)
    .sort((a, b) => (b.paused ? 0 : 1) - (a.paused ? 0 : 1) || (b.clientWidth * b.clientHeight) - (a.clientWidth * a.clientHeight));
  const v = videos[0];
  if (!v) return 'no-video';
  try {
    if (typeof v.webkitSetPresentationMode === 'function') {
      const next = v.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture';
      v.webkitSetPresentationMode(next);
      return next;
    }
    if (document.pictureInPictureElement) {
      await document.exitPictureInPicture();
      return 'inline';
    }
    if (typeof v.requestPictureInPicture === 'function') {
      await v.requestPictureInPicture();
      return 'picture-in-picture';
    }
    return 'unsupported';
  } catch (e) {
    return 'error:' + String(e);
  }
})();
"""#
```
In `TabWebView.swift`'s `renderErrorPage`: if `KestrelWebScripts.waybackURL(for: trimmedFailed)` is non-nil, render `<a class="wayback" href="\(esc(wb))">Check Wayback Machine</a>` alongside "Reload page".
Add `openInWaybackMachine()`, `toggleEditPageText()`, `togglePictureInPicture(tabID:)` on `MainWindowController` and expose in `showMoreMenu`, `SidebarView` media row context menu, and `showCommandPalette()`.

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/WebScripts.swift Sources/KestrelApp/TabWebView.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/MainWindowPaletteAndExports.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(page): add Wayback Machine, Edit Text on Page, and PiP"
```

---

### Task 3: Collapsible Vertical Tree Tabs & Recursive Close

**Files:**
- Create: `Sources/KestrelApp/TreeTabOrganizer.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift:550-560`
- Modify: `Sources/KestrelApp/SidebarView.swift:625-660, 930-1065`
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces in `TreeTabOrganizer`:
  - `struct VisibleRow: Equatable, Sendable { let tab: BrowserTabModel; let depth: Int; let hasChildren: Bool; let isCollapsed: Bool; let hiddenDescendantCount: Int }`
  - `nonisolated static func visibleRows(from tabs: [BrowserTabModel], collapsedIDs: Set<UUID>) -> [VisibleRow]`
  - `nonisolated static func descendantIDs(of rootID: UUID, in tabs: [BrowserTabModel]) -> [UUID]`
  - `nonisolated static let maxVisualDepth: Int = 3`
- Updates `BrowserStore`:
  - `var collapsedParentTabIDs: Set<UUID> = []`
  - `func toggleCollapseTabTree(id: UUID)`
  - `func closeChildTabs(of parentID: UUID)` (updated to close all descendants recursively, skipping pinned tabs)

- [ ] **Step 1: Write failing tests for `TreeTabOrganizer`**

```swift
@Test("TreeTabOrganizer computes depth, collapse hiding, and recursive descendants")
func treeTabOrganizer() {
    let sp = UUID()
    let p = BrowserTabModel(id: UUID(), spaceID: sp, title: "Parent", urlString: "https://a.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: nil, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
    let c1 = BrowserTabModel(id: UUID(), spaceID: sp, title: "Child", urlString: "https://b.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: p.id, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
    let gc = BrowserTabModel(id: UUID(), spaceID: sp, title: "Grandchild", urlString: "https://c.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: c1.id, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])

    let expanded = TreeTabOrganizer.visibleRows(from: [p, c1, gc], collapsedIDs: [])
    #expect(expanded.count == 3)
    #expect(expanded.map(\.depth) == [0, 1, 2])
    #expect(expanded[0].hasChildren == true)

    let collapsed = TreeTabOrganizer.visibleRows(from: [p, c1, gc], collapsedIDs: [p.id])
    #expect(collapsed.count == 1)
    #expect(collapsed[0].hiddenDescendantCount == 2)

    let desc = Set(TreeTabOrganizer.descendantIDs(of: p.id, in: [p, c1, gc]))
    #expect(desc == [c1.id, gc.id])
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter treeTabOrganizer`
Expected: FAIL

- [ ] **Step 3: Implement `TreeTabOrganizer`, update `BrowserStore` and `SidebarView`**

Implement cycle-safe BFS/DFS in `TreeTabOrganizer.swift` (track `visited: Set<UUID>` so malformed `parentTabID` cycles can never loop infinitely). Cap visual indent depth at `maxVisualDepth = 3` (`9 + depth * 12` points). Add a compact disclosure chevron button on parent rows and show a muted `+N` pill when collapsed. Update `closeChildTabs(of:)` to iterate `TreeTabOrganizer.descendantIDs(of: parentID, in: tabs)` and close non-pinned descendants.

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/TreeTabOrganizer.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/SidebarView.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(tabs): add collapsible vertical tree tabs and recursive subtree close"
```

---

### Task 4: External Link Preview (Peek from Any App)

**Files:**
- Modify: `Sources/KestrelApp/BrowserStore.swift` (persist `externalLinksOpenInPeek: Bool`, default `false`)
- Modify: `Sources/KestrelApp/AppDelegate.swift:182-210`
- Modify: `Sources/KestrelApp/MainWindowController.swift` (expose `openPeek(urlString:)` helper reusing `peekController`)
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces pure helper on `AppDelegate`:
  - `nonisolated static func shouldOpenExternalInPeek(preferenceEnabled: Bool, shiftHeld: Bool, url: URL) -> Bool` (only `true` for `http`/`https` when preference is on or Shift is held; never opens `kestrel://` in Peek)

- [ ] **Step 1: Write failing test for `shouldOpenExternalInPeek`**

```swift
@Test("External link Peek routing respects preference, Shift modifier, and scheme")
func externalLinkPeekRouting() {
    let https = URL(string: "https://example.com")!
    let internalURL = URL(string: "kestrel://start#bookmarks")!
    #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: false, shiftHeld: false, url: https) == false)
    #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: true, shiftHeld: false, url: https) == true)
    #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: false, shiftHeld: true, url: https) == true)
    #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: true, shiftHeld: true, url: internalURL) == false)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter externalLinkPeekRouting`
Expected: FAIL

- [ ] **Step 3: Implement helper and route external opens to `PeekOverlayController`**

Check `NSEvent.modifierFlags.contains(.shift)` and `UserDefaults.standard.bool(forKey: "kestrel.externalLinksOpenInPeek")` in `handleOpenURLs(_:)`. When `shouldOpenExternalInPeek(...)` is true, call `mainWindow.openPeek(urlString: normalizedURL)` instead of creating a full tab (user can click "Open in tab" or "Split view" from Peek).

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/AppDelegate.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/BrowserStore.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(peek): support opening external app links in Peek preview window"
```

---

# Phase 2: Per-Site Customization & Distraction-Free Reading

### Task 5: Per-Host `SiteCustomization` (Force Dark, Kill Sticky, Unlock Copy, Block Webfonts, Block JS)

**Files:**
- Create: `Sources/KestrelApp/SiteCustomization.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift` (add `siteCustomizations: [String: SiteCustomization]`, LRU capped at `500` hosts, persisted in `state.json` as optional field)
- Modify: `Sources/KestrelApp/TabWebView.swift` (apply `allowsContentJavaScript = !customization.blockJS` on navigation + inject generated CSS/JS in `kestrel-shield` world at `.atDocumentStart`)
- Modify: `Sources/KestrelApp/SiteInfoPopover.swift` (add toggles for all 5 options)
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces in `SiteCustomization.swift`:
  - `struct SiteCustomization: Codable, Equatable, Sendable { var forceDark = false; var killSticky = false; var unlockCopyPaste = false; var blockWebfonts = false; var blockJS = false; var isDefault: Bool }`
  - `func generatedCSS() -> String`
  - `func generatedScriptJS() -> String`

- [ ] **Step 1: Write failing tests for `SiteCustomization`**

```swift
@Test("SiteCustomization generates targeted CSS/JS and detects default state")
func siteCustomizationGeneration() {
    let empty = SiteCustomization()
    #expect(empty.isDefault == true)
    #expect(empty.generatedCSS().isEmpty)
    #expect(empty.generatedScriptJS().isEmpty)

    let custom = SiteCustomization(forceDark: true, killSticky: true, unlockCopyPaste: true, blockWebfonts: true, blockJS: false)
    #expect(custom.isDefault == false)
    let css = custom.generatedCSS()
    #expect(css.contains("invert(1)"))
    #expect(css.contains("position: static"))
    #expect(css.contains("user-select: text"))
    #expect(css.contains("@font-face"))
    let js = custom.generatedScriptJS()
    #expect(js.contains("contextmenu"))
    #expect(js.contains("stopPropagation"))
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter siteCustomizationGeneration`
Expected: FAIL

- [ ] **Step 3: Implement `SiteCustomization`, store persistence, `TabWebView` injection, and `SiteInfoPopover` controls**

- `forceDark`: `html { filter: invert(0.92) hue-rotate(180deg) !important; background: #111 !important; } img, video, picture, canvas, svg { filter: invert(1) hue-rotate(180deg) !important; }`
- `killSticky`: `header, nav, [style*="fixed"], [style*="sticky"] { position: static !important; }` (plus small JS pass downgrading computed `fixed`/`sticky` elements with height `< 180px`).
- `unlockCopyPaste`: CSS `*, *::before, *::after { -webkit-user-select: text !important; user-select: text !important; }` + capture-phase listener blocking `stopPropagation`/preventDefault on `copy`, `cut`, `paste`, `contextmenu`, `selectstart`, `dragstart` and clearing `oncontextmenu`/`onselectstart`/`oncopy`.
- `blockWebfonts`: `@font-face { src: local("system-ui") !important; }` + neutralizes `document.fonts.add` in page context.
- `blockJS`: persists per-host JS blocking and reloads tab with `allowsContentJavaScript = false`.
- Remove dictionary entry automatically when `customization.isDefault == true` so `state.json` stays tiny.

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/SiteCustomization.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/TabWebView.swift Sources/KestrelApp/SiteInfoPopover.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(site-settings): add per-host dark mode, sticky killer, unlock copy, webfonts & JS toggle"
```

---

### Task 6: Client-Side Reader Mode & Strict-CSP Renderer

**Files:**
- Create: `Sources/KestrelApp/ReaderModeController.swift`
- Modify: `Sources/KestrelApp/WebScripts.swift` (add `readerExtractJS`)
- Modify: `Sources/KestrelApp/MainWindowController.swift` (`@objc func toggleReaderMode()`, shortcut `⇧⌘R`? No, `⇧⌘R` is Force Reload — use `⌥⌘R`)
- Modify: `Sources/KestrelApp/MainWindowPaletteAndExports.swift`
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces in `ReaderModeController`:
  - `struct ReaderArticle: Equatable, Sendable { let title: String; let byline: String; let host: String; let paragraphs: [String]; let readingTimeMinutes: Int }`
  - `enum ReaderTypography: String, Codable, Sendable { case serif, sans, mono }`
  - `nonisolated static func estimateReadingTime(wordCount: Int) -> Int`
  - `nonisolated static func renderHTML(article: ReaderArticle, typography: ReaderTypography, fontSizePx: Int, dark: Bool) -> String` (strictly escapes all text — **zero raw HTML passthrough**, `Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'`)

- [ ] **Step 1: Write failing tests for `ReaderModeController`**

```swift
@Test("ReaderModeController escapes untrusted content and enforces CSP")
func readerModeEscapingAndCSP() {
    let article = ReaderArticle(
        title: "Hello <script>alert(1)</script>",
        byline: "Jane",
        host: "example.com",
        paragraphs: ["First paragraph with <b>tags</b>.", "Second paragraph."],
        readingTimeMinutes: ReaderModeController.estimateReadingTime(wordCount: 450)
    )
    #expect(article.readingTimeMinutes == 2)
    let html = ReaderModeController.renderHTML(article: article, typography: .serif, fontSizePx: 19, dark: false)
    #expect(html.contains("default-src 'none'"))
    #expect(!html.contains("<script>"))
    #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
    #expect(html.contains("font-size: 19px"))
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter readerModeEscapingAndCSP`
Expected: FAIL

- [ ] **Step 3: Implement `readerExtractJS`, `ReaderModeController`, and toggle action**

`readerExtractJS` selects `<article>`, `<main>`, or the block element with highest paragraph text density (ignoring `nav`, `aside`, `footer`, `script`, `style`, `[role="banner"]`, `[aria-hidden="true"]`), extracts `{ title, byline, host, blocks }` (plain text strings + heading markers `# ` / `## `), and returns JSON. `ReaderModeController` renders escaped semantic HTML with generous line measure (`max-width: 68ch`), reading-time badge, and no JS execution. Toggling Reader Mode off navigates back to the original tab URL cleanly.

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/ReaderModeController.swift Sources/KestrelApp/WebScripts.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/MainWindowPaletteAndExports.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(reader): add client-side distraction-free Reader Mode with strict CSP"
```

---

### Task 7: Reading List Store & Sidebar/Dashboard Integration

**Files:**
- Create: `Sources/KestrelApp/ReadingListStore.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift` (attach `let readingListStore: ReadingListStore`)
- Modify: `Sources/KestrelApp/MainWindowController.swift` (`@objc func saveToReadingList()`)
- Modify: `Sources/KestrelApp/MainWindowPaletteAndExports.swift`
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces in `ReadingListStore`:
  - `struct ReadingListItem: Identifiable, Codable, Equatable, Sendable { let id: UUID; var title: String; var url: String; var excerpt: String; var isRead: Bool; var addedAt: Date }`
  - `func add(title: String, url: String, excerpt: String) -> ReadingListItem?`
  - `func toggleRead(id: UUID)`
  - `func remove(id: UUID)`
  - `func items(unreadOnly: Bool) -> [ReadingListItem]`

- [ ] **Step 1: Write failing tests for `ReadingListStore`**

```swift
@Test("ReadingListStore validates URLs, deduplicates, and toggles read state")
func readingListCRUD() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-rl-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = ReadingListStore(isPrivate: false, storageURL: tmp)
    #expect(store.add(title: "Bad", url: "javascript:alert(1)", excerpt: "") == nil)
    let item = try #require(store.add(title: "Article", url: "https://example.com/post", excerpt: "Summary"))
    #expect(store.add(title: "Dup", url: "https://example.com/post", excerpt: "")?.id == item.id)
    #expect(store.items(unreadOnly: true).count == 1)
    store.toggleRead(id: item.id)
    #expect(store.items(unreadOnly: true).isEmpty)
    store.remove(id: item.id)
    #expect(store.items(unreadOnly: false).isEmpty)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter readingListCRUD`
Expected: FAIL

- [ ] **Step 3: Implement `ReadingListStore` (mirroring `BookmarksStore`) and wire actions**

Persist atomically to `~/Library/Application Support/Kestrel/reading_list.json` (`maxItems = 500`; no-op in Private windows). Wire "Save to Reading List" into `moreBtn`, `TabRowView` context menu, and `CommandPalette`. Expose unread list inside the `kestrel://start#bookmarks` view or a lightweight popover list accessible from the sidebar footer.

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/ReadingListStore.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/MainWindowPaletteAndExports.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(reading-list): add persistent local Reading List with unread filtering"
```

---

# Phase 3: Native macOS Polish (Battery, Switcher, Translation, Local PDF, Space Moves)

### Task 8: Battery-Aware Low Power Mode

**Files:**
- Create: `Sources/KestrelApp/PowerMonitor.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift:1108-1135, 1290-1305`
- Modify: `Sources/KestrelApp/MainWindowPaletteAndExports.swift`
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces in `PowerMonitor`:
  - `enum PowerState: Equatable, Sendable { case acPower, onBattery, systemLowPower }`
  - `nonisolated static func effectiveHibernationMinutes(baseMinutes: Int, state: PowerState, userForcedLowPower: Bool) -> Int`
  - `static func currentState() -> PowerState` (reads `ProcessInfo.processInfo.isLowPowerModeEnabled` + `IOPSCopyPowerSourcesInfo`)

- [ ] **Step 1: Write failing tests for `PowerMonitor`**

```swift
@Test("PowerMonitor tightens tab hibernation on battery or Low Power Mode")
func powerMonitorEffectiveInterval() {
    #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .acPower, userForcedLowPower: false) == 15)
    #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .onBattery, userForcedLowPower: false) == 5)
    #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .systemLowPower, userForcedLowPower: false) == 3)
    #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 2, state: .onBattery, userForcedLowPower: false) == 2)
    #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .acPower, userForcedLowPower: true) == 3)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter powerMonitorEffectiveInterval`
Expected: FAIL

- [ ] **Step 3: Implement `PowerMonitor` and wire into `BrowserStore.hibernationCandidates`**

Compute threshold dynamically using `PowerMonitor.effectiveHibernationMinutes(baseMinutes: hibernationMinutes, state: PowerMonitor.currentState(), userForcedLowPower: lowPowerModeEnabled)`. Toggle exposed in `CommandPalette` ("Toggle Low Power Mode").

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/PowerMonitor.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/MainWindowPaletteAndExports.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(perf): add battery-aware Low Power Mode for faster idle tab hibernation"
```

---

### Task 9: Lazy Visual Tab Switcher HUD (`⌃Tab` Preview)

**Files:**
- Create: `Sources/KestrelApp/TabSwitcherHUD.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift` (wire `⌃Tab` / `⌃⇧Tab` hold-to-preview, release to switch)
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- Produces pure selection state:
  - `struct TabSwitcherState: Equatable, Sendable { var orderedTabIDs: [UUID]; var selectedIndex: Int; mutating func step(delta: Int); var selectedTabID: UUID? }`

- [ ] **Step 1: Write failing tests for `TabSwitcherState`**

```swift
@Test("TabSwitcherState wraps forward and backward cleanly")
func tabSwitcherWraparound() {
    let a = UUID(), b = UUID(), c = UUID()
    var state = TabSwitcherState(orderedTabIDs: [a, b, c], selectedIndex: 0)
    state.step(delta: 1)
    #expect(state.selectedTabID == b)
    state.step(delta: -2)
    #expect(state.selectedTabID == c)
    state.step(delta: 1)
    #expect(state.selectedTabID == a)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter tabSwitcherWraparound`
Expected: FAIL

- [ ] **Step 3: Implement `TabSwitcherHUD` with zero idle memory**

Create a floating `NSPanel` showing up to 8 visible tab cards (favicon + title + domain + live thumbnail captured via `WKWebView.takeSnapshot` **only while the HUD is open**). Clear all cached `NSImage` thumbnails in `dismiss()` so idle RSS returns to baseline immediately. Monitor `flagsChanged` for `control` release to activate the selected tab and dismiss.

- [ ] **Step 4: Run tests to verify pass**

Run: `make test-swift`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/TabSwitcherHUD.swift Sources/KestrelApp/MainWindowController.swift Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(tabs): add lazy visual Tab Switcher HUD on Ctrl+Tab"
```

---

### Task 10: Local PDF Viewer (`PDFKit`), On-Device Translation (`Translation`), and Move Tab to Space

**Files:**
- Create: `Sources/KestrelApp/PDFViewerWindowController.swift`
- Modify: `Sources/KestrelApp/Models.swift` (add optional `badgeEmoji: String? = nil` to `SpaceModel`, backwards-compatible `Codable`)
- Modify: `Sources/KestrelApp/BrowserStore.swift` (add `moveTab(id:toSpace:)`)
- Modify: `Sources/KestrelApp/SidebarView.swift` (add "Move to Space" submenu + Space emoji prefix)
- Modify: `Sources/KestrelApp/MainWindowController.swift` (add `@objc func translateActivePage()` using macOS 15 `Translation` framework on user click only)
- Modify: `Sources/KestrelApp/AppDelegate.swift` (open local `.pdf` files in `PDFViewerWindowController`)
- Modify: `Package.swift` (add `.linkedFramework("PDFKit")`)
- Modify: `Resources/Info.plist` (add `CFBundleDocumentTypes` for `com.adobe.pdf`)
- Test: `Tests/KestrelAppTests/OrionFeaturesTests.swift`

**Interfaces:**
- `BrowserStore.moveTab(id: UUID, toSpace spaceID: UUID)` (clears `parentTabID` if parent stays in old Space; updates active space/tab cleanly)
- `PDFViewerWindowController(fileURL: URL)` (validates `fileURL.isFileURL` and `.pdf` extension; displays via `PDFKit.PDFView` with search, zoom, and print — never touches `WKWebView`)

- [ ] **Step 1: Write failing tests for `moveTab(id:toSpace:)` and `SpaceModel` backwards-compatible decoding**

```swift
@Test("SpaceModel decodes legacy JSON without badgeEmoji")
func spaceModelLegacyDecode() throws {
    let json = #"{"id":"11111111-1111-4111-8111-111111111111","name":"Personal","dataStoreID":"11111111-1111-4111-8111-111111111111","policy":"readonly","isEphemeral":false,"shieldEnabled":true}"#
    let decoded = try JSONDecoder().decode(SpaceModel.self, from: Data(json.utf8))
    #expect(decoded.name == "Personal")
    #expect(decoded.badgeEmoji == nil)
}

@Test("moveTab reassigns space and clears cross-space parentTabID")
@MainActor
func moveTabCrossSpace() {
    let store = BrowserStore(isPrivate: true)
    store.createSpace(name: "Secondary", ephemeral: true, policy: .readonly)
    guard store.spaces.count >= 2 else { return }
    let targetSpace = store.spaces[1].id
    let parent = store.openTab(urlString: "https://parent.example", spaceID: store.spaces[0].id)
    let child = store.openTab(urlString: "https://child.example", spaceID: store.spaces[0].id, parentID: parent.id)
    store.moveTab(id: child.id, toSpace: targetSpace)
    let moved = store.tabs.first { $0.id == child.id }
    #expect(moved?.spaceID == targetSpace)
    #expect(moved?.parentTabID == nil)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter "spaceModelLegacyDecode|moveTabCrossSpace"`
Expected: FAIL

- [ ] **Step 3: Implement `PDFViewerWindowController`, `badgeEmoji`, `moveTab`, and user-initiated on-device Translation**

For on-device Translation: extract visible text chunks via JS, run Apple's `Translation` framework (`if #available(macOS 15.0, *)` + `translationTask` / `TranslationSession` using a tiny SwiftUI `NSHostingController` sheet so zero third-party APIs or network calls leave the device), and present side-by-side or replace-in-page toggle strictly after user invokes "Translate Page (On-Device)".

- [ ] **Step 4: Run full verification suite**

Run: `make test-swift && ./scripts/verify-metrics.sh`
Expected: All Swift tests pass, `.app` `< 10 MB`, `.dmg` `< 6 MB`, idle RSS `< 60 MB`, `telemetry_bytes: 0`.

- [ ] **Step 5: Commit**

```bash
git add Sources/KestrelApp/PDFViewerWindowController.swift Sources/KestrelApp/Models.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/SidebarView.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/AppDelegate.swift Package.swift Resources/Info.plist Tests/KestrelAppTests/OrionFeaturesTests.swift
git commit -m "feat(macos): add PDFKit local reader, on-device translation, Space badges & move tab to Space"
```
