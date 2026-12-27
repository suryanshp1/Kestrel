# Kestrel Minimal Production-Ready Browser Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close every remaining day-1 daily-driver gap in Kestrel (favicons, persistent bookmarks, history + omnibox autocomplete, crash recovery, zoom memory, media mute indicator, print, TLS/site-info popover, missing permission delegates, external link handling, search engine choice, tab reorder/cycling, and opt-in update check) while keeping the app minimal, native, `< 10 MB`, `< 60 MB` idle RSS, and `0 B` telemetry.

**Architecture:** Extend Kestrel's Dual-Lane Hybrid Architecture with small, single-responsibility native Swift services (`FaviconService`, `BookmarksStore`, `HistoryStore`, `OmniboxSuggestionsController`, `SiteInfoPopoverController`, `UpdateChecker`) backed by bounded atomic `0600` files in `~/Library/Application Support/Kestrel` (and LRU favicon PNGs in `~/Library/Caches/dev.kestrel.browser/favicons/`). Zero third-party dependencies, zero private WebKit SPIs, zero external favicon/telemetry proxies, and strict Private Browsing non-persistence across every store.

**Tech Stack:** Swift 6.2 / AppKit / WebKit (`macOS 15.4+`), Rust (`kestrel-core` for search URL normalization & tracking stripping), HTML/CSS/JS (`Resources/web/`, Taste Skill 2.6, `Instrument Sans`).

## Global Constraints

- Zero Chromium fork, zero Electron, zero new Swift/Cargo dependencies, zero private WebKit APIs (no `_setPageMuted`).
- Zero telemetry (`telemetry_bytes: 0`): zero outbound calls on cold launch; no third-party favicon proxy (never send visited hosts to Google/DuckDuckGo favicon APIs).
- Resource budgets enforced in `./scripts/verify-metrics.sh`: `.app < 10 MB` (currently `8.2 MB`), `.dmg < 6 MB` (currently `4.2 MB`), idle RSS `< 60 MB` (currently `~43–53 MB`), CLI startup `< 25 ms`, `adblock-rust` lookup `< 15 µs`.
- Private Browsing guarantee: Private windows write **zero** favicons, bookmarks, history, zoom levels, or site permissions to disk.
- Preserve Taste Skill 2.6 aesthetic (`Theme.swift` + `Resources/web/styles.css` dynamic light/dark tokens; zero purple, neon, or chrome clutter).
- Keep `⌘D` bound to Cycle Split View (existing contract) — bind Bookmark toggle to `⌘⌥D` + Omnibox star icon, and History to `⌘Y`, Bookmarks view to `⌘⇧B`, Print to `⌘P`.
- All persisted files written atomically with `0600` permissions on a serial utility `DispatchQueue`.
- Every task must keep `cargo test --workspace` and `make test-swift` green.

---

## Community Research Summary (Reddit & Lightweight Browser Benchmarks)

Distilled from `r/browsers`, `r/macapps`, and custom-browser feedback threads across **Orion, Safari, Min, Qutebrowser, Zen, Ungoogled-Chromium, and LibreWolf**:

| Gap Users Flag Immediately | Why It Matters in Daily Use | Kestrel Status Today | Plan Task |
| :--- | :--- | :--- | :--- |
| **Favicons in tabs & pins** | Hardcoded globe icons make 6+ tabs unscannable | **Missing** (`SidebarView.swift:562`) | Task 1 |
| **Bookmarks persistence + star** | Ephemeral imports vanish on restart | **Partial** (in-memory only, `BrowserStore.swift:41`) | Task 2 |
| **History + omnibox autocomplete** | Users re-visit docs/PRs by typing 2–3 chars | **Missing** (only 20 `recentlyClosed` in RAM) | Task 3 |
| **Crash recovery & `window.close()`** | Killed WebContent process leaves white tab | **Missing** (`TabWebView.swift`) | Task 4 |
| **Per-site zoom memory + pill** | Zoom resets on restart/hibernation; no % indicator | **Partial** (`adjustZoom` exists, no memory/UI) | Task 5 |
| **Audio playing badge + mute** | Can't find/silence noisy tab in vertical rail | **Missing** (public JS mute + `requestMediaPlaybackState`) | Task 6 |
| **Print (`⌘P`), match count, context actions** | `⌘P` does nothing; Find only says `"Match"` | **Missing** (`AppDelegate.swift`, `FindBarView.swift`) | Task 7 |
| **Site Info / TLS / Permissions** | Lock icon isn't clickable; geolocation denied silently | **Partial** (camera/mic only, `TabWebView.swift:592`) | Task 8 |
| **Default browser / external links** | `Info.plist` registers `http`/`https`, but never handles them | **Missing** (`AppDelegate.swift` lacks `application(_:open:)`) | Task 9 |
| **Search engine choice** | Hardcoded DuckDuckGo in `url_guard.rs:146` | **Missing** | Task 10 |
| **Tab cycling (`⌃Tab`) & drag reorder** | Core muscle memory for vertical tabs | **Missing** (`SidebarView.swift`, `AppDelegate.swift`) | Task 11 |
| **Manual update check + budget gate** | Users need updates without background pings | **Missing** (`appcast.xml` unused) | Task 12 |

**Deliberately Excluded (to stay light):** Chrome Sync server/accounts, built-in VPN/crypto wallet, sidebar social apps, tab-preview video hover thumbnails, and heavy PDF annotation suite.

---

## File Structure

### Created Files
- `Sources/KestrelApp/FaviconService.swift` — Privacy-first origin favicon fetcher, `CGImageSource` safe `32×32` PNG transcoder (no SVG rendering in UI), `NSCache` + 500-host disk LRU cache.
- `Sources/KestrelApp/BookmarksStore.swift` — Persisted `bookmarks.json` (`0600`), folder/URL CRUD, dedup, and Netscape HTML export.
- `Sources/KestrelApp/HistoryStore.swift` — Bounded `history.json` (max 2,500 unique URLs, visit count + frecency score, `0600`), search, and time-range pruning.
- `Sources/KestrelApp/OmniboxSuggestions.swift` — Borderless autocomplete popover under `OmniboxView` ranking Open Tabs → Bookmarks → History → Search.
- `Sources/KestrelApp/SiteInfoPopover.swift` — Clickable lock/warning popover displaying TLS summary (`SecTrust`), Shield toggle, JS toggle, permission resets, and per-site cookie clear.
- `Sources/KestrelApp/UpdateChecker.swift` — Strictly user-triggered (`Check for Updates…`) HTTPS appcast version comparator.
- `Tests/KestrelAppTests/ProductionFeaturesTests.swift` — Unit tests covering all new pure logic, persistence, bounds, and privacy invariants.

### Modified Files
- `Sources/KestrelApp/Models.swift` — Add `BookmarkItem`, `HistoryEntry`, `SearchEnginePreset`, `SitePermissionRecord`; add `isLoading`, `isPlayingAudio`, `isMuted` to `BrowserTabModel`.
- `Sources/KestrelApp/BrowserStore.swift` — Own `bookmarksStore`, `historyStore`, `faviconService`; persist `siteZoomLevels`, `searchEngine`, `sitePermissions`; add `moveTab`, `duplicateTab`, `closeOtherTabs`, `closeTabsBelow`.
- `Sources/KestrelApp/DataMaintenanceService.swift` — Clear in-memory `faviconService` cache alongside cache sweeps and add `historyRetentionDays` pruning.
- `Sources/KestrelApp/WebScripts.swift` — Add `faviconExtractJS`, `mediaStateAndMuteJS`, `findMatchCountJS`.
- `Sources/KestrelApp/TabWebView.swift` — Wire favicon extraction on `didFinish`, `webViewWebContentProcessDidTerminate`, `webViewDidClose`, `⌘+Click`/middle-click background tab, geolocation/orientation delegates, TLS challenge handler, `mediaEvent` handler, and per-site zoom apply.
- `Sources/KestrelApp/KestrelWebView.swift` — Add `"Copy Clean Link"` item using `KestrelCoreBridge.cleanTracking`.
- `Sources/KestrelApp/SidebarView.swift` — Render favicons + loading indicator + audio/mute toggle button; add tab context menu items; add drag-and-drop reorder.
- `Sources/KestrelApp/OmniboxView.swift` — Add bookmark star button, clickable zoom pill, clickable security lock icon, and autocomplete delegate hooks.
- `Sources/KestrelApp/FindBarView.swift` — Display `"1 of N"` match counts.
- `Sources/KestrelApp/MainWindowController.swift` — Wire `SiteInfoPopover`, `OmniboxSuggestions`, Print (`⌘P`), background tab creation, tab reorder, zoom persistence, and `didReceive` callbacks.
- `Sources/KestrelApp/TabRPCDispatcher.swift` — Add RPC handlers for `#bookmarks`, `#history`, default browser check/set, and search engine update.
- `Sources/KestrelApp/AppDelegate.swift` — Add `application(_:open:)`, Print (`⌘P`), History (`⌘Y`), Bookmarks (`⌘⇧B`), Bookmark Page (`⌘⌥D`), `⌘=` zoom alias, `⌃Tab`/`⌃⇧Tab` tab cycling, and `Check for Updates…`.
- `Resources/Info.plist` — Add `NSLocationWhenInUseUsageDescription`.
- `Resources/web/index.html`, `Resources/web/app.js`, `Resources/web/styles.css` — Add `#bookmarks`, `#history`, Search Engine selector, and Default Browser row inside Settings.
- `crates/kestrel-core/src/url_guard.rs` — No change required if search query resolution runs in Swift before `validateURL` (keeps CLI/MCP default intact).
- `scripts/verify-metrics.sh` — Add explicit size/RSS/telemetry regression gates.

---

## Phase 1 — Core Daily-Driver Parity (P0)

### Task 1: Privacy-First Favicon Service & Tab Rendering

**Files:**
- Create: `Sources/KestrelApp/FaviconService.swift`
- Modify: `Sources/KestrelApp/Models.swift`
- Modify: `Sources/KestrelApp/WebScripts.swift`
- Modify: `Sources/KestrelApp/TabWebView.swift`
- Modify: `Sources/KestrelApp/SidebarView.swift`
- Modify: `Sources/KestrelApp/DataMaintenanceService.swift`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

**Interfaces:**
- Produces:
  - `FaviconService.init(isPrivate: Bool)`
  - `FaviconService.cachedIcon(forHost host: String) -> NSImage?`
  - `FaviconService.fetchAndCache(iconURL: URL, pageHost: String, shieldEnabled: Bool) async -> NSImage?`
  - `FaviconService.clearCache()`
  - `FaviconService.transcodeToPNG32(data: Data) -> Data?` (nonisolated, pure)
  - `BrowserTabModel.isLoading: Bool = false`
  - `KestrelWebScripts.extractFaviconURLJS: String`

- [ ] **Step 1: Write failing tests for safe favicon transcoding, host normalization, and byte caps**

Add to `Tests/KestrelAppTests/ProductionFeaturesTests.swift`:
```swift
import AppKit
import Foundation
import Testing
@testable import KestrelApp

struct ProductionFeaturesTests {
    @Test func faviconRejectsOversizedAndInvalidData() {
        let garbage = Data("not an image".utf8)
        #expect(FaviconService.transcodeToPNG32(data: garbage) == nil)
        let oversized = Data(count: FaviconService.maxDownloadBytes + 1)
        #expect(FaviconService.transcodeToPNG32(data: oversized) == nil)
    }

    @Test func faviconTranscodesValidPNGTo32px() {
        let img = NSImage(size: NSSize(width: 64, height: 64))
        img.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill()
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            Issue.record("Failed to generate fixture PNG")
            return
        }
        let transcoded = FaviconService.transcodeToPNG32(data: png)
        #expect(transcoded != nil)
        let decoded = transcoded.flatMap(NSImage.init(data:))
        #expect(decoded != nil)
    }

    @Test func faviconDiskKeyIsDeterministicSHA256AndSafe() {
        let k1 = FaviconService.cacheFilename(forHost: "Example.COM")
        let k2 = FaviconService.cacheFilename(forHost: "example.com")
        #expect(k1 == k2)
        #expect(!k1.contains("/"))
        #expect(k1.hasSuffix(".png"))
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `make test-swift`
Expected: FAIL with `cannot find 'FaviconService' in scope`.

- [ ] **Step 3: Implement `Sources/KestrelApp/FaviconService.swift`**

```swift
import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Privacy-first favicon fetcher and bounded cache.
/// - Zero third-party proxy calls (fetches directly from page origin with ephemeral, cookie-less session).
/// - Rejects SVG scripts and oversized payloads; decodes raster icons via ImageIO to 32x32 PNG.
/// - Private windows keep icons strictly in memory (zero disk writes).
@MainActor
final class FaviconService {
    nonisolated static let maxDownloadBytes = 128 * 1024
    nonisolated static let maxMemoryEntries = 100
    nonisolated static let maxDiskEntries = 500
    nonisolated static let targetPixels = 32

    let isPrivate: Bool
    private let memoryCache = NSCache<NSString, NSImage>()
    private var inFlightHosts: Set<String> = []
    private let session: URLSession
    private let ioQueue = DispatchQueue(label: "dev.kestrel.favicons", qos: .utility)

    nonisolated static var diskCacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let bundle = Bundle.main.bundleIdentifier ?? "dev.kestrel.browser"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("favicons", isDirectory: true)
    }

    init(isPrivate: Bool) {
        self.isPrivate = isPrivate
        self.memoryCache.countLimit = Self.maxMemoryEntries
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 4.0
        cfg.timeoutIntervalForResource = 6.0
        self.session = URLSession(configuration: cfg)
    }

    nonisolated static func cacheFilename(forHost host: String) -> String {
        let normalized = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".png"
    }

    nonisolated static func transcodeToPNG32(data: Data) -> Data? {
        guard !data.isEmpty, data.count <= maxDownloadBytes else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: false,
        ] as CFDictionary) else { return nil }
        guard let typeID = CGImageSourceGetType(source) as String?,
              typeID != UTType.svg.identifier else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: targetPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    func cachedIcon(forHost host: String) -> NSImage? {
        let h = host.lowercased()
        guard !h.isEmpty else { return nil }
        if let mem = memoryCache.object(forKey: h as NSString) {
            return mem
        }
        guard !isPrivate else { return nil }
        let path = Self.diskCacheDirectory.appendingPathComponent(Self.cacheFilename(forHost: h))
        guard let data = try? Data(contentsOf: path),
              let img = NSImage(data: data) else { return nil }
        img.size = NSSize(width: 14, height: 14)
        memoryCache.setObject(img, forKey: h as NSString)
        return img
    }

    func fetchAndCache(iconURL: URL, pageHost: String, pageURL: String, shieldEnabled: Bool) async -> NSImage? {
        let h = pageHost.lowercased()
        guard !h.isEmpty else { return nil }
        if let existing = cachedIcon(forHost: h) { return existing }
        guard let scheme = iconURL.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        let guardRes = KestrelCoreBridge.validateURL(iconURL.absoluteString, profile: "human")
        guard guardRes.allowed else { return nil }
        if shieldEnabled {
            let check = KestrelCoreBridge.checkShieldURL(url: iconURL.absoluteString, sourceURL: pageURL, type: "image")
            if check.blocked { return nil }
        }
        guard !inFlightHosts.contains(h) else { return nil }
        inFlightHosts.insert(h)
        defer { inFlightHosts.remove(h) }

        do {
            var req = URLRequest(url: iconURL)
            req.setValue("image/png,image/x-icon,image/jpeg,image/webp,*/*;q=0.5", forHTTPHeaderField: "Accept")
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  data.count <= Self.maxDownloadBytes else { return nil }
            let mime = (http.mimeType ?? "").lowercased()
            if !mime.isEmpty && !mime.hasPrefix("image/") && mime != "application/octet-stream" {
                return nil
            }
            let pngData = await Task.detached(priority: .utility) {
                Self.transcodeToPNG32(data: data)
            }.value
            guard let pngData, let img = NSImage(data: pngData) else { return nil }
            img.size = NSSize(width: 14, height: 14)
            memoryCache.setObject(img, forKey: h as NSString)
            if !isPrivate {
                let filename = Self.cacheFilename(forHost: h)
                ioQueue.async {
                    Self.writeToDiskAndPrune(pngData: pngData, filename: filename)
                }
            }
            return img
        } catch {
            return nil
        }
    }

    func clearCache() {
        memoryCache.removeAllObjects()
        guard !isPrivate else { return }
        ioQueue.async {
            try? FileManager.default.removeItem(at: Self.diskCacheDirectory)
        }
    }

    nonisolated private static func writeToDiskAndPrune(pngData: Data, filename: String) {
        let dir = diskCacheDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(filename)
        try? pngData.write(to: target, options: .atomic)
        chmod(target.path, 0o600)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), files.count > maxDiskEntries else { return }
        let sorted = files.sorted {
            let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return d0 < d1
        }
        for stale in sorted.prefix(files.count - maxDiskEntries) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}
```

- [ ] **Step 4: Wire `extractFaviconURLJS` in `WebScripts.swift`, trigger in `TabWebView.swift`, add `isLoading` to `BrowserTabModel`, and render favicons + spinner in `SidebarView.swift`**

In `Sources/KestrelApp/Models.swift` inside `BrowserTabModel`, add:
```swift
var isLoading: Bool = false
var isPlayingAudio: Bool = false
var isMuted: Bool = false
```

In `Sources/KestrelApp/WebScripts.swift`, add:
```swift
/// Extracts the highest-priority raster favicon URL from the loaded document.
static let extractFaviconURLJS = #"""
(() => {
  const links = Array.from(document.querySelectorAll('link[rel]')).filter((el) => {
    const rel = (el.getAttribute('rel') || '').toLowerCase();
    return rel.split(/\s+/).includes('icon') || rel === 'apple-touch-icon';
  });
  const scored = links.map((el) => {
    const href = el.getAttribute('href') || '';
    const type = (el.getAttribute('type') || '').toLowerCase();
    const rel = (el.getAttribute('rel') || '').toLowerCase();
    const sizes = (el.getAttribute('sizes') || '').toLowerCase();
    if (!href || type.includes('svg') || href.toLowerCase().endsWith('.svg')) return null;
    let score = rel.includes('icon') ? 10 : 5;
    if (sizes.includes('32x32') || sizes.includes('64x64')) score += 5;
    if (type.includes('png')) score += 2;
    try { return { url: new URL(href, location.href).href, score }; } catch (_) { return null; }
  }).filter(Boolean).sort((a, b) => b.score - a.score);
  if (scored.length) return scored[0].url;
  try { return new URL('/favicon.ico', location.origin).href; } catch (_) { return ''; }
})();
"""#
```

In `Sources/KestrelApp/BrowserStore.swift`, add `let faviconService: FaviconService`, initialize `self.faviconService = FaviconService(isPrivate: isPrivate)`, and call `faviconService.clearCache()` inside `DataMaintenanceService.clear(request:)` when `request.caches` is `true` (note: `sweepAppCacheDirectory()` already sweeps `~/Library/Caches/<bundleID>/`, which covers the `favicons/` subdirectory automatically).

In `Sources/KestrelApp/TabWebView.swift` inside `webView(_:didFinish:)`, extract favicon and call:
```swift
if let host = webView.url?.host, !host.isEmpty, let pageURL = webView.url?.absoluteString, let store {
    let shieldOn = store.isShieldEnabled(for: host)
    Task { @MainActor [weak self, weak store] in
        guard let self, let store else { return }
        if let iconStr = try? await self.webView.evaluateJavaScript(KestrelWebScripts.extractFaviconURLJS) as? String,
           let iconURL = URL(string: iconStr) {
            if await store.faviconService.fetchAndCache(iconURL: iconURL, pageHost: host, pageURL: pageURL, shieldEnabled: shieldOn) != nil {
                store.markDirty(.tabs)
            }
        }
    }
}
```
Update `SidebarView.swift` `TabRowView` & `PinTileButton` to accept `favicon: NSImage?` (replacing the `"globe"` SF Symbol when present) and show a `12×12` `NSProgressIndicator` (`.spinning`, `.small`, hidden when `!tab.isLoading`). Include `tab.isLoading` and `favicon != nil` in `lastRenderSignature`.

- [ ] **Step 5: Run tests & commit**

Run: `make test-swift`
Expected: PASS (all existing + 3 new favicon tests).
```bash
git add Sources/KestrelApp/FaviconService.swift Sources/KestrelApp/Models.swift Sources/KestrelApp/WebScripts.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/TabWebView.swift Sources/KestrelApp/SidebarView.swift Tests/KestrelAppTests/ProductionFeaturesTests.swift
git commit -m "feat: add privacy-first favicon cache, tab icons, and loading indicator"
```

---

### Task 2: Persistent Bookmarks Store + Omnibox Star + Netscape HTML Export

**Files:**
- Create: `Sources/KestrelApp/BookmarksStore.swift`
- Modify: `Sources/KestrelApp/Models.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Modify: `Sources/KestrelApp/OmniboxView.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift`
- Modify: `Sources/KestrelApp/TabRPCDispatcher.swift`
- Modify: `Sources/KestrelApp/AppDelegate.swift`
- Modify: `Resources/web/index.html`, `Resources/web/app.js`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

**Interfaces:**
- Produces:
  - `struct BookmarkItem: Identifiable, Codable, Equatable, Sendable { let id: UUID; var title: String; var url: String; var folder: String; var createdAt: Date }`
  - `BookmarksStore.init(isPrivate: Bool, storageURL: URL? = nil)`
  - `BookmarksStore.add(title: String, url: String, folder: String = "Bookmarks") -> BookmarkItem?`
  - `BookmarksStore.remove(id: UUID)` / `remove(url: String)`
  - `BookmarksStore.update(id: UUID, title: String, folder: String)`
  - `BookmarksStore.isBookmarked(url: String) -> Bool`
  - `BookmarksStore.search(query: String, limit: Int = 8) -> [BookmarkItem]`
  - `BookmarksStore.exportNetscapeHTML() -> String`

- [ ] **Step 1: Write failing tests for CRUD, dedup, Private non-persistence, and Netscape HTML export**

```swift
@Test func bookmarksCRUDDedupAndNetscapeExport() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-bm-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = BookmarksStore(isPrivate: false, storageURL: tmp)
    let a = store.add(title: "Example", url: "https://example.com", folder: "Reading")
    let dup = store.add(title: "Example 2", url: "https://example.com/", folder: "Reading")
    #expect(a != nil && dup?.id == a?.id)
    #expect(store.isBookmarked(url: "https://example.com"))
    #expect(store.search(query: "exam").count == 1)
    let html = store.exportNetscapeHTML()
    #expect(html.contains("<!DOCTYPE NETSCAPE-Bookmark-file-1>"))
    #expect(html.contains("https://example.com"))
    #expect(html.contains("Reading"))
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `make test-swift`
Expected: FAIL (`BookmarksStore` undefined).

- [ ] **Step 3: Implement `Sources/KestrelApp/BookmarksStore.swift` (atomic `0600` JSON, HTML-escaped export, capped at 2,000 items)**

```swift
import Foundation

struct BookmarkItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var url: String
    var folder: String
    var createdAt: Date
}

@MainActor
final class BookmarksStore {
    nonisolated static let maxItems = 2_000
    let isPrivate: Bool
    private let storageURL: URL
    private(set) var items: [BookmarkItem] = []
    private let ioQueue = DispatchQueue(label: "dev.kestrel.bookmarks", qos: .utility)

    init(isPrivate: Bool, storageURL: URL? = nil) {
        self.isPrivate = isPrivate
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Kestrel")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.storageURL = dir.appendingPathComponent("bookmarks.json")
        }
        if !isPrivate {
            self.items = Self.load(from: self.storageURL)
        }
    }

    nonisolated static func normalizeURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("/"), s.filter({ $0 == "/" }).count == 3 {
            s.removeLast()
        }
        return s
    }

    func isBookmarked(url: String) -> Bool {
        let norm = Self.normalizeURL(url).lowercased()
        return items.contains { Self.normalizeURL($0.url).lowercased() == norm }
    }

    @discardableResult
    func add(title: String, url: String, folder: String = "Bookmarks") -> BookmarkItem? {
        let norm = Self.normalizeURL(url)
        guard !norm.isEmpty,
              let scheme = URL(string: norm)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        if let existing = items.first(where: { Self.normalizeURL($0.url).lowercased() == norm.lowercased() }) {
            return existing
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = BookmarkItem(
            id: UUID(),
            title: cleanTitle.isEmpty ? (URL(string: norm)?.host ?? norm) : String(cleanTitle.prefix(160)),
            url: norm,
            folder: folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Bookmarks" : String(folder.prefix(64)),
            createdAt: Date()
        )
        items.insert(item, at: 0)
        if items.count > Self.maxItems { items = Array(items.prefix(Self.maxItems)) }
        persist()
        return item
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        persist()
    }

    func remove(url: String) {
        let norm = Self.normalizeURL(url).lowercased()
        items.removeAll { Self.normalizeURL($0.url).lowercased() == norm }
        persist()
    }

    func update(id: UUID, title: String, folder: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        items[idx].folder = String(folder.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        persist()
    }

    func search(query: String, limit: Int = 8) -> [BookmarkItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(items.prefix(limit)) }
        return Array(items.filter {
            $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) || $0.folder.lowercased().contains(q)
        }.prefix(limit))
    }

    func exportNetscapeHTML() -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        var lines = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Kestrel Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>"
        ]
        let grouped = Dictionary(grouping: items, by: \.folder)
        for folder in grouped.keys.sorted() {
            lines.append("    <DT><H3>\(esc(folder))</H3>")
            lines.append("    <DL><p>")
            for bm in grouped[folder] ?? [] {
                let ts = Int(bm.createdAt.timeIntervalSince1970)
                lines.append("        <DT><A HREF=\"\(esc(bm.url))\" ADD_DATE=\"\(ts)\">\(esc(bm.title))</A>")
            }
            lines.append("    </DL><p>")
        }
        lines.append("</DL><p>")
        return lines.joined(separator: "\n")
    }

    func payloadList() -> [[String: Any]] {
        let iso = ISO8601DateFormatter()
        return items.map {
            ["id": $0.id.uuidString, "title": $0.title, "url": $0.url, "folder": $0.folder, "createdAt": iso.string(from: $0.createdAt)]
        }
    }

    private func persist() {
        guard !isPrivate else { return }
        let snapshot = items
        let url = storageURL
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let data = try? enc.encode(snapshot)
        ioQueue.async {
            if let data {
                try? data.write(to: url, options: .atomic)
                chmod(url.path, 0o600)
            }
        }
    }

    private static func load(from url: URL) -> [BookmarkItem] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([BookmarkItem].self, from: data)) ?? []
    }
}
```

- [ ] **Step 4: Wire `BookmarksStore` into `BrowserStore`, `applyImportedData`, `OmniboxView` star button, `AppDelegate` (`⌘⌥D` toggle, `⌘⇧B` view), `TabRPCDispatcher`, and `kestrel://start#bookmarks` (including Export HTML button)**

- [ ] **Step 5: Run tests & commit**

Run: `make test-swift`
Expected: PASS.
```bash
git add Sources/KestrelApp/BookmarksStore.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/OmniboxView.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/TabRPCDispatcher.swift Sources/KestrelApp/AppDelegate.swift Resources/web/index.html Resources/web/app.js Tests/KestrelAppTests/ProductionFeaturesTests.swift
git commit -m "feat: persist bookmarks with omnibox star toggle and Netscape HTML export"
```

---

### Task 3: Persistent Browsing History + Omnibox Autocomplete

**Files:**
- Create: `Sources/KestrelApp/HistoryStore.swift`
- Create: `Sources/KestrelApp/OmniboxSuggestions.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Modify: `Sources/KestrelApp/DataMaintenanceService.swift`
- Modify: `Sources/KestrelApp/OmniboxView.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift`
- Modify: `Sources/KestrelApp/TabRPCDispatcher.swift`
- Modify: `Sources/KestrelApp/AppDelegate.swift`
- Modify: `Resources/web/index.html`, `Resources/web/app.js`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

**Interfaces:**
- Produces:
  - `struct HistoryEntry: Identifiable, Codable, Equatable, Sendable { let id: UUID; var url: String; var title: String; var visitCount: Int; var lastVisitedAt: Date }`
  - `HistoryStore.init(isPrivate: Bool, storageURL: URL? = nil)`
  - `HistoryStore.recordVisit(url: String, title: String?, now: Date = Date())`
  - `HistoryStore.suggestions(query: String, limit: Int = 6) -> [HistoryEntry]`
  - `HistoryStore.clear(since cutoff: Date?)` / `prune(olderThan cutoff: Date)` / `remove(id: UUID)`
  - `OmniboxSuggestionsController` (borderless `NSPanel` with `NSTableView`, `moveSelection(_:)`, `acceptSelection()`)

**Design note (JSON vs SQLite):** Capping unique URLs at `2,500` keeps `history.json` under `~350 KB` on disk and in RAM, avoiding raw C `sqlite3` pointer surface while staying well within Kestrel's `< 60 MB` RSS budget. The `HistoryStore` interface allows swapping to `libsqlite3` (already linked) transparently if needed later.

- [ ] **Step 1: Write failing tests for history visit deduplication, frecency ranking, Private non-recording, and pruning**

```swift
@Test func historyRanksByFrecencyAndRespectsPrivateMode() {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-hist-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let h = HistoryStore(isPrivate: false, storageURL: tmp)
    h.recordVisit(url: "https://docs.swift.org", title: "Swift Docs")
    h.recordVisit(url: "https://docs.swift.org", title: "Swift Docs")
    h.recordVisit(url: "https://swift.org", title: "Swift")
    let top = h.suggestions(query: "swift", limit: 5)
    #expect(top.count == 2)
    #expect(top[0].url == "https://docs.swift.org")
    #expect(top[0].visitCount == 2)

    let priv = HistoryStore(isPrivate: true, storageURL: tmp)
    priv.recordVisit(url: "https://secret.example", title: "Secret")
    #expect(priv.suggestions(query: "secret").isEmpty)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `make test-swift`
Expected: FAIL (`HistoryStore` undefined).

- [ ] **Step 3: Implement `HistoryStore.swift` (debounced `0600` atomic write, `http`/`https` only, ignores `kestrel://`) and `OmniboxSuggestions.swift` (keyboard-navigable dropdown ranking Open Tabs → Bookmarks → History → Search)**

- [ ] **Step 4: Wire `recordVisit` on `TabWebViewHost.webView(_:didFinish:)`, add `historyRetentionDays` (default `90`) to `DataRetentionPolicy`, add `history` toggle to `ClearDataRequest`, add `⌘Y` History menu item + `kestrel://start#history` panel, and attach `OmniboxSuggestionsController` to `OmniboxView`**

- [ ] **Step 5: Run tests & commit**

Run: `make test-swift`
Expected: PASS.
```bash
git add Sources/KestrelApp/HistoryStore.swift Sources/KestrelApp/OmniboxSuggestions.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/DataMaintenanceService.swift Sources/KestrelApp/OmniboxView.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/TabRPCDispatcher.swift Sources/KestrelApp/AppDelegate.swift Resources/web/index.html Resources/web/app.js Tests/KestrelAppTests/ProductionFeaturesTests.swift
git commit -m "feat: add persistent browsing history and omnibox autocomplete"
```

---

### Task 4: WebContent Crash Recovery, `webViewDidClose`, & Background Tab Opening

**Files:**
- Modify: `Sources/KestrelApp/TabWebView.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

**Interfaces:**
- Produces:
  - `BrowserStore.openTab(..., activate: Bool = true) -> BrowserTabModel`
  - `TabWebViewHost.webViewWebContentProcessDidTerminate(_:)` (single auto-reload guard + static error page on repeated crash)
  - `TabWebViewHost.webViewDidClose(_:)`
  - Background tab opening on `⌘+Click` or middle-click (`navigationAction.buttonNumber == 2`)

- [ ] **Step 1: Write failing test for `openTab(activate: false)` preserving `activeTabID`**

```swift
@Test @MainActor func openTabBackgroundDoesNotStealFocus() {
    let store = BrowserStore(isPrivate: true)
    let firstID = store.activeTabID
    let bg = store.openTab(urlString: "https://example.com", activate: false)
    #expect(store.activeTabID == firstID)
    #expect(store.tabs.contains(where: { $0.id == bg.id }))
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `make test-swift`
Expected: FAIL (missing `activate:` parameter).

- [ ] **Step 3: Implement `activate: Bool = true` on `openTab`, implement `webViewWebContentProcessDidTerminate` (timestamped single retry within 10 s, else clean recovery HTML with Reload link), implement `webViewDidClose` calling `store?.closeTab(id: tabID)`, and handle `navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber == 2` in `decidePolicyFor`**

```swift
func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    let now = Date()
    let shouldAutoRetry = lastCrashAt.map { now.timeIntervalSince($0) > 10 } ?? true
    lastCrashAt = now
    store?.recordEvent(actor: "system", action: "webcontent_crash", target: webView.url?.absoluteString ?? "tab", status: "warn", detail: shouldAutoRetry ? "WebContent terminated; reloading once" : "Repeated crash; showing recovery page", tokens: 0, owasp: nil)
    if shouldAutoRetry, let u = webView.url, !u.absoluteString.hasPrefix("about:") {
        webView.reload()
    } else {
        renderErrorPage(title: "This tab stopped responding", detail: "The web process exited unexpectedly. Click Reload (⌘R) to try again.", failedURL: webView.url?.absoluteString ?? "")
    }
}

func webViewDidClose(_ webView: WKWebView) {
    store?.closeTab(id: tabID)
}
```

- [ ] **Step 4: Run tests & commit**

Run: `make test-swift`
Expected: PASS.
```bash
git add Sources/KestrelApp/TabWebView.swift Sources/KestrelApp/MainWindowController.swift Sources/KestrelApp/BrowserStore.swift Tests/KestrelAppTests/ProductionFeaturesTests.swift
git commit -m "feat: add WebContent crash recovery, window.close handling, and background tab open"
```

---

## Phase 2 — Trust, Permissions & Navigation Ergonomics (P1)

### Task 5: Per-Site Zoom Persistence & Omnibox Zoom Pill

**Files:**
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Modify: `Sources/KestrelApp/OmniboxView.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift`
- Modify: `Sources/KestrelApp/TabWebView.swift`
- Modify: `Sources/KestrelApp/AppDelegate.swift`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

- [ ] **Step 1: Write failing test for clamped per-host zoom storage (50%–300%) and reset at 100%**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Persist `siteZoomLevels: [String: Double]?` in `PersistedState` (backwards-compatible optional decoding, capped at 500 hosts, omitted in Private mode); add subtle clickable percentage button in `OmniboxView` (hidden when `abs(zoom - 1.0) < 0.01`); apply zoom on `webView(_:didCommit:)`; register hidden `⌘=` Zoom In alias alongside `⌘+`**
- [ ] **Step 4: Run `make test-swift` to confirm pass & commit**

---

### Task 6: Tab Media Indicator & One-Click Audio Mute/Pause (Public API Only)

**Files:**
- Modify: `Sources/KestrelApp/WebScripts.swift`
- Modify: `Sources/KestrelApp/TabWebView.swift`
- Modify: `Sources/KestrelApp/TabRPCDispatcher.swift`
- Modify: `Sources/KestrelApp/SidebarView.swift`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

**Public API constraint:** Do **not** call private `_setPageMuted`. Use JS `<audio>/<video>` event listeners (`play`/`pause`/`ended` posting `mediaState`) + public `el.muted = true/false` with `MutationObserver` for newly inserted media elements, and expose `Pause All Media` via public `webView.pauseAllMediaPlayback {}`.

- [ ] **Step 1: Write failing test for tab `isPlayingAudio` / `isMuted` state transitions**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Add `mediaObserverJS` & `setMediaMutedJS(_ muted: Bool)` to `WebScripts.swift`; handle `mediaState` in `TabRPCDispatcher.swift`; render clickable `speaker.wave.2` / `speaker.slash` button in `TabRowView` right next to the close button**
- [ ] **Step 4: Run `make test-swift` to confirm pass & commit**

---

### Task 7: Native Print (`⌘P`), Find Match Count (`1 of N`), & Context Menu Polish

**Files:**
- Modify: `Sources/KestrelApp/MainWindowController.swift`
- Modify: `Sources/KestrelApp/AppDelegate.swift`
- Modify: `Sources/KestrelApp/FindBarView.swift`
- Modify: `Sources/KestrelApp/WebScripts.swift`
- Modify: `Sources/KestrelApp/KestrelWebView.swift`
- Modify: `Sources/KestrelApp/SidebarView.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

**Critical macOS WebKit Print quirk:** Always set `printOp.view?.frame = webView.bounds` and execute via `printOp.runModal(for:delegate:didRun:contextInfo:)` — calling `printOp.run()` yields blank pages.

- [ ] **Step 1: Write failing tests for `duplicateTab`, `closeOtherTabs`, `closeTabsBelow`, and `formatMatchStatus(found:current:total:)`**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Add Print (`⌘P`) in `AppDelegate` & `MainWindowController`; add `countFindMatchesJS` (TreeWalker text count capped at `999`) for `FindBarView`; add `"Copy Clean Link"` in `KestrelWebView.willOpenMenu`; add `Duplicate Tab`, `Close Other Tabs`, `Close Tabs Below` to `TabRowView` context menu**
- [ ] **Step 4: Run `make test-swift` to confirm pass & commit**

---

### Task 8: Site-Info / TLS Popover & Missing Permission Delegates

**Files:**
- Create: `Sources/KestrelApp/SiteInfoPopover.swift`
- Modify: `Sources/KestrelApp/OmniboxView.swift`
- Modify: `Sources/KestrelApp/MainWindowController.swift`
- Modify: `Sources/KestrelApp/TabWebView.swift`
- Modify: `Resources/Info.plist`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

- [ ] **Step 1: Write failing test for `SiteInfoSnapshot` summarizing HTTPS/HTTP/internal/trust states**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Build `SiteInfoPopoverController` (clickable lock/warning button in `OmniboxView`) with TLS status (`SecTrustCopyCertificateChain` summary), Shield toggle, JS Lockdown toggle, persisted Camera/Mic/Geolocation permission reset, and "Clear Cookies & Data for This Site"; add `requestGeolocationPermissionFor`, `requestDeviceOrientationAndMotionPermissionFor`, and TLS `didReceive challenge` interstitial handling to `TabWebView.swift`; add `NSLocationWhenInUseUsageDescription` to `Resources/Info.plist`**
- [ ] **Step 4: Run `make test-swift` to confirm pass & commit**

---

## Phase 3 — Production Polish & Default-Browser Readiness (P2)

### Task 9: External Link Handling (`application(_:open:)`) & Default Browser Toggle

**Files:**
- Modify: `Sources/KestrelApp/AppDelegate.swift`
- Modify: `Sources/KestrelApp/TabRPCDispatcher.swift`
- Modify: `Resources/web/index.html`, `Resources/web/app.js`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

- [ ] **Step 1: Write failing test for external URL classification (allows `http`/`https`/`kestrel`, rejects `javascript:`/`vbscript:`/`userinfo@`)**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Implement `application(_:open urls: [URL])` in `AppDelegate.swift` opening validated URLs in new tab (bringing main window forward); add `setDefaultBrowser` / `isDefaultBrowser` RPC using `NSWorkspace.shared.urlForApplication(toOpen:)` and `NSWorkspace.shared.setDefaultApplication(at:toOpenURLsWithScheme:)` for `http` & `https`; add row in `#profiles` Settings**
- [ ] **Step 4: Run `make test-swift` to confirm pass & commit**

---

### Task 10: Configurable Privacy Search Engine

**Files:**
- Modify: `Sources/KestrelApp/Models.swift`
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Modify: `Sources/KestrelApp/TabWebView.swift`
- Modify: `Sources/KestrelApp/TabRPCDispatcher.swift`
- Modify: `Resources/web/index.html`, `Resources/web/app.js`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

- [ ] **Step 1: Write failing tests for search query resolution across presets (DuckDuckGo, Brave Search, Kagi, Startpage, Google, Custom `%s`) and rejection of non-`https://` custom templates**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Add `SearchEnginePreset` + `SearchEngineConfig.resolve(input:)` in Swift before calling `KestrelCoreBridge.validateURL` (keeps Rust `validate_url` backwards-compatible for CLI/MCP/tests!); persist in `state.json`; add picker in `#profiles` Settings**
- [ ] **Step 4: Run `cargo test --workspace && make test-swift` to confirm pass & commit**

---

### Task 11: Tab Keyboard Cycling (`⌃Tab` / `⌃⇧Tab`) & Drag-and-Drop Reordering

**Files:**
- Modify: `Sources/KestrelApp/BrowserStore.swift`
- Modify: `Sources/KestrelApp/AppDelegate.swift`
- Modify: `Sources/KestrelApp/SidebarView.swift`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

- [ ] **Step 1: Write failing tests for `moveTab(id:toIndexInActiveSpace:)` and `cycleTab(delta:)` wrapping**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Add `moveTab` and `cycleTab` to `BrowserStore`; add local `NSEvent` keyDown monitor (or Menu item) for `⌃Tab` / `⌃⇧Tab` scoped to the key window; wire `NSDraggingSource` / `NSDraggingDestination` on `TabRowView` with a crisp `2px` accent drop indicator line**
- [ ] **Step 4: Run `make test-swift` to confirm pass & commit**

---

### Task 12: User-Triggered Update Check & Production Metrics Gate

**Files:**
- Create: `Sources/KestrelApp/UpdateChecker.swift`
- Modify: `Sources/KestrelApp/AppDelegate.swift`
- Modify: `scripts/verify-metrics.sh`
- Test: `Tests/KestrelAppTests/ProductionFeaturesTests.swift`

- [ ] **Step 1: Write failing tests for semantic version comparison (`0.1.0` vs `0.2.0`, `0.10.0` vs `0.2.0`) and `appcast.xml` parsing**
- [ ] **Step 2: Run `make test-swift` to confirm fail**
- [ ] **Step 3: Implement `UpdateChecker.swift` (HTTPS only, runs strictly when user clicks `Check for Updates…` in App Menu — zero background calls); add `< 10 MB .app` and `< 60 MB idle RSS` assertions to `scripts/verify-metrics.sh`**
- [ ] **Step 4: Run full verification gate**

Run: `make test && make dmg && ./scripts/verify-metrics.sh`
Expected: `cargo test` PASS, `make test-swift` PASS, OWASP redteam `17/17`, `.app < 10 MB`, `.dmg < 6 MB`, idle RSS `< 60 MB`, `telemetry_bytes: 0`.
```bash
git add Sources/KestrelApp/UpdateChecker.swift Sources/KestrelApp/AppDelegate.swift scripts/verify-metrics.sh Tests/KestrelAppTests/ProductionFeaturesTests.swift
git commit -m "feat: add opt-in update check and enforce production size/RSS budgets"
```

---

## Execution Handoff

Plan complete and saved to `docs/superpowers/plans/2026-12-27-production-minimal-browser-plan.md`.
Two execution options:
1. **Subagent-Driven (recommended)** — fresh subagent per task, review between tasks, fast iteration.
2. **Inline Execution** — batch execution in this session with checkpoints for review.
