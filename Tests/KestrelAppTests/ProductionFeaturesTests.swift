import AppKit
import CryptoKit
import Foundation
import Security
import Testing
@testable import KestrelApp

struct ProductionFeaturesTests {
    private static func makeFixturePNG(width: Int = 64, height: Int = 64) -> Data? {
        let img = NSImage(size: NSSize(width: width, height: height))
        img.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    @Test func faviconRejectsOversizedAndInvalidData() {
        #expect(FaviconService.transcodeToPNG32(data: Data()) == nil)
        let garbage = Data("not an image".utf8)
        #expect(FaviconService.transcodeToPNG32(data: garbage) == nil)
        let oversized = Data(count: FaviconService.maxDownloadBytes + 1)
        #expect(FaviconService.transcodeToPNG32(data: oversized) == nil)
    }

    @Test func faviconTranscodesValidPNGTo32px() {
        guard let png = Self.makeFixturePNG() else {
            Issue.record("Failed to generate fixture PNG")
            return
        }
        let transcoded = FaviconService.transcodeToPNG32(data: png)
        #expect(transcoded != nil)
        let decoded = transcoded.flatMap(NSImage.init(data:))
        #expect(decoded != nil)
        if let transcoded, let outRep = NSBitmapImageRep(data: transcoded) {
            #expect(outRep.pixelsWide <= FaviconService.targetPixels)
            #expect(outRep.pixelsHigh <= FaviconService.targetPixels)
        }
    }

    @Test func faviconDiskKeyIsDeterministicSHA256AndSafe() {
        let k1 = FaviconService.cacheFilename(forHost: "Example.COM")
        let k2 = FaviconService.cacheFilename(forHost: "example.com")
        #expect(k1 == k2)
        #expect(!k1.contains("/"))
        #expect(k1.hasSuffix(".png"))
    }

    @Test func faviconRejectsSVGPayload() {
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><script>alert(1)</script></svg>"#.utf8)
        #expect(FaviconService.transcodeToPNG32(data: svg) == nil)
    }

    @Test func faviconRedirectGuardValidatesHopsAndSchemes() {
        let okURL = URL(string: "https://example.com/favicon.png")!
        #expect(FaviconService.isAllowedRedirect(url: okURL, pageURL: "https://example.com/", shieldEnabled: false, hops: 0))
        #expect(FaviconService.isAllowedRedirect(url: okURL, pageURL: "https://example.com/", shieldEnabled: false, hops: 2))
        #expect(!FaviconService.isAllowedRedirect(url: okURL, pageURL: "https://example.com/", shieldEnabled: false, hops: 3))
        #expect(!FaviconService.isAllowedRedirect(url: okURL, pageURL: "https://example.com/", shieldEnabled: false, hops: -1))

        let fileURL = URL(string: "file:///etc/passwd")!
        #expect(!FaviconService.isAllowedRedirect(url: fileURL, pageURL: "https://example.com/", shieldEnabled: false, hops: 0))

        let jsURL = URL(string: "javascript:alert(1)")!
        #expect(!FaviconService.isAllowedRedirect(url: jsURL, pageURL: "https://example.com/", shieldEnabled: false, hops: 0))

        let dataURL = URL(string: "data:image/png;base64,iVBORw0KGgo=")!
        #expect(!FaviconService.isAllowedRedirect(url: dataURL, pageURL: "https://example.com/", shieldEnabled: false, hops: 0))
    }

    @MainActor
    @Test func faviconPrivateServiceDoesNotReadOrClearDiskCache() throws {
        guard let png = Self.makeFixturePNG(width: 32, height: 32) else {
            Issue.record("Failed to generate fixture PNG")
            return
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-favicon-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let seededURL = tempDir.appendingPathComponent(FaviconService.cacheFilename(forHost: "example.com"))
        try png.write(to: seededURL)

        let normalSvc = FaviconService(isPrivate: false, cacheDirectory: tempDir)
        #expect(normalSvc.cachedIcon(forHost: "example.com") != nil)

        let privateSvc = FaviconService(isPrivate: true, cacheDirectory: tempDir)
        #expect(privateSvc.isPrivate)
        #expect(privateSvc.cachedIcon(forHost: "example.com") == nil)
        privateSvc.clearCache()
        #expect(FileManager.default.fileExists(atPath: seededURL.path))
    }

    @MainActor
    @Test func faviconCachedDataURLValidatesPNGWwwFallbackAndPrivateIsolation() throws {
        guard let png = Self.makeFixturePNG(width: 32, height: 32) else {
            Issue.record("Failed to generate fixture PNG")
            return
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-favicon-dataurl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let seededURL = tempDir.appendingPathComponent(FaviconService.cacheFilename(forHost: "youtube.com"))
        try png.write(to: seededURL)
        let badURL = tempDir.appendingPathComponent(FaviconService.cacheFilename(forHost: "evil.example"))
        try Data("<svg></svg>".utf8).write(to: badURL)

        let normalSvc = FaviconService(isPrivate: false, cacheDirectory: tempDir)
        let direct = normalSvc.cachedIconDataURL(forHost: "youtube.com")
        #expect(direct?.hasPrefix("data:image/png;base64,") == true)
        // www. variant resolves cleanly from local cache without network calls
        #expect(normalSvc.cachedIconDataURL(forHost: "www.youtube.com") == direct)
        // Non-PNG bytes on disk are strictly rejected
        #expect(normalSvc.cachedIconDataURL(forHost: "evil.example") == nil)
        #expect(normalSvc.cachedIconDataURL(forHost: "missing.example") == nil)

        // Private window must never read disk cache
        let privateSvc = FaviconService(isPrivate: true, cacheDirectory: tempDir)
        #expect(privateSvc.cachedIconDataURL(forHost: "youtube.com") == nil)

        // KESTREL_DATA_DIR isolates disk cache directory when absolute; relative values fall back safely
        let isolated = FaviconService.resolveDiskCacheDirectory(environment: ["KESTREL_DATA_DIR": "/tmp/kestrel-isolated-qa"])
        #expect(isolated.path == "/tmp/kestrel-isolated-qa/favicons")
        let rel = FaviconService.resolveDiskCacheDirectory(environment: ["KESTREL_DATA_DIR": "relative/path"])
        #expect(!rel.path.hasSuffix("relative/path/favicons"))
    }

    @MainActor
    @Test func bookmarksCRUDDedupAndNetscapeExport() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-bm-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = BookmarksStore(isPrivate: false, storageURL: tmp)
        let a = store.add(title: "Example", url: "https://example.com", folder: "Reading")
        let dup = store.add(title: "Example 2", url: "https://example.com/", folder: "Reading")
        let dupCase = store.add(title: "Example 3", url: "HTTPS://EXAMPLE.COM/", folder: "Other")
        #expect(a != nil && dup?.id == a?.id)
        #expect(dupCase?.id == a?.id)
        #expect(store.items.count == 1)
        #expect(store.isBookmarked(url: "https://example.com"))
        #expect(store.isBookmarked(url: "https://example.com/"))
        #expect(store.search(query: "exam").count == 1)
        #expect(store.search(query: "read").count == 1)

        if let id = a?.id {
            store.update(id: id, title: "Updated Example", folder: "Work")
            #expect(store.items.first?.title == "Updated Example")
            #expect(store.items.first?.folder == "Work")
        }

        let html = store.exportNetscapeHTML()
        #expect(html.contains("<!DOCTYPE NETSCAPE-Bookmark-file-1>"))
        #expect(html.contains("https://example.com"))
        #expect(html.contains("Updated Example"))
        #expect(html.contains("Work"))

        store.flush()
        let attrs = try FileManager.default.attributesOfItem(atPath: tmp.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posix == 0o600)

        let reloaded = BookmarksStore(isPrivate: false, storageURL: tmp)
        #expect(reloaded.items.count == 1)
        #expect(reloaded.items.first?.title == "Updated Example")

        store.remove(url: "https://example.com/")
        #expect(store.items.isEmpty)
        #expect(!store.isBookmarked(url: "https://example.com"))

        if let b = store.add(title: "Docs", url: "https://developer.apple.com", folder: "Dev") {
            store.remove(id: b.id)
            #expect(store.items.isEmpty)
        }
    }

    @MainActor
    @Test func bookmarksRejectsUnsafeSchemesAndEscapesHTML() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-bm-sec-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = BookmarksStore(isPrivate: false, storageURL: tmp)

        #expect(store.add(title: "Empty", url: "") == nil)
        #expect(store.add(title: "JS", url: "javascript:alert(1)") == nil)
        #expect(store.add(title: "File", url: "file:///etc/passwd") == nil)
        #expect(store.add(title: "Data", url: "data:text/html,<h1>x</h1>") == nil)
        #expect(store.add(title: "Internal", url: "kestrel://start") == nil)
        #expect(store.items.isEmpty)

        let added = store.add(
            title: "Tom & Jerry <\"Show\">",
            url: "https://example.com/search?a=1&b=2",
            folder: "Fun & <Games>"
        )
        #expect(added != nil)
        let html = store.exportNetscapeHTML()
        #expect(html.contains("Tom &amp; Jerry &lt;&quot;Show&quot;&gt;"))
        #expect(html.contains("https://example.com/search?a=1&amp;b=2"))
        #expect(html.contains("Fun &amp; &lt;Games&gt;"))
        #expect(!html.contains("<Games>"))
    }

    @MainActor
    @Test func bookmarksPrivateStoreDoesNotReadOrPersistToDisk() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-bm-priv-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let normal = BookmarksStore(isPrivate: false, storageURL: tmp)
        #expect(normal.add(title: "Seeded", url: "https://seeded.example", folder: "Bookmarks") != nil)
        normal.flush()
        let originalBytes = try Data(contentsOf: tmp)

        let priv = BookmarksStore(isPrivate: true, storageURL: tmp)
        #expect(priv.isPrivate)
        #expect(priv.items.isEmpty)
        #expect(!priv.isBookmarked(url: "https://seeded.example"))

        let privItem = priv.add(title: "Secret", url: "https://secret.example", folder: "Hidden")
        #expect(privItem != nil)
        #expect(priv.isBookmarked(url: "https://secret.example"))
        if let privItem {
            priv.update(id: privItem.id, title: "Updated Secret", folder: "Temp")
            priv.remove(id: privItem.id)
        }
        priv.flush()
        let afterBytes = try Data(contentsOf: tmp)
        #expect(afterBytes == originalBytes)

        let freshTmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-bm-priv-fresh-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: freshTmp) }
        let privFresh = BookmarksStore(isPrivate: true, storageURL: freshTmp)
        _ = privFresh.add(title: "NoWrite", url: "https://nowrite.example")
        privFresh.flush()
        #expect(!FileManager.default.fileExists(atPath: freshTmp.path))
    }

    @MainActor
    @Test func bookmarksAddBatchDedupLoadFilteringAndEmptyHost() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-bm-batch-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = BookmarksStore(isPrivate: false, storageURL: tmp)
        #expect(store.add(title: "NoHostHTTPS", url: "https://") == nil)
        #expect(store.add(title: "NoHostHTTP", url: "http://") == nil)
        #expect(store.add(title: "Existing", url: "https://existing.example", folder: "Core") != nil)

        let inserted = store.addBatch([
            ("DupExisting", "https://existing.example/", "Other"),
            ("One", "https://one.example", "Line1\r\nLine2"),
            ("DupOne", "HTTPS://ONE.EXAMPLE/", "Dup"),
            ("Two", "http://two.example/path", "TwoFolder"),
            ("BadJS", "javascript:alert(1)", "Bad"),
            ("BadEmptyHost", "https://", "Bad")
        ])
        #expect(inserted == 2)
        #expect(store.items.count == 3)
        #expect(store.items[0].title == "One")
        #expect(store.items[1].title == "Two")
        #expect(store.items[2].title == "Existing")

        let html = store.exportNetscapeHTML()
        #expect(html.contains("Line1 Line2"))
        #expect(!html.contains("Line1\r\nLine2"))

        // Drain pending async writes from add/addBatch before overwriting the fixture file.
        store.flush()

        // Seed file directly with mixed valid and invalid schemes, verify load(from:) filters strictly.
        let now = ISO8601DateFormatter().string(from: Date())
        let seeded: [[String: String]] = [
            ["id": UUID().uuidString, "title": "ValidHTTPS", "url": "https://valid.example", "folder": "OK", "createdAt": now],
            ["id": UUID().uuidString, "title": "ValidHTTP", "url": "http://valid-http.example/a", "folder": "OK", "createdAt": now],
            ["id": UUID().uuidString, "title": "BadJS", "url": "javascript:alert(1)", "folder": "Bad", "createdAt": now],
            ["id": UUID().uuidString, "title": "BadFile", "url": "file:///etc/passwd", "folder": "Bad", "createdAt": now],
            ["id": UUID().uuidString, "title": "BadData", "url": "data:text/html,x", "folder": "Bad", "createdAt": now],
            ["id": UUID().uuidString, "title": "BadInternal", "url": "kestrel://start", "folder": "Bad", "createdAt": now],
            ["id": UUID().uuidString, "title": "BadNoHost", "url": "https://", "folder": "Bad", "createdAt": now]
        ]
        let seededData = try JSONSerialization.data(withJSONObject: seeded)
        try seededData.write(to: tmp, options: .atomic)

        let reloaded = BookmarksStore(isPrivate: false, storageURL: tmp)
        #expect(reloaded.items.count == 2)
        #expect(reloaded.isBookmarked(url: "https://valid.example"))
        #expect(reloaded.isBookmarked(url: "http://valid-http.example/a"))
        #expect(!reloaded.isBookmarked(url: "javascript:alert(1)"))
    }

    @MainActor
    @Test func historyRanksByFrecencyAndRespectsPrivateMode() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-hist-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        let h = HistoryStore(isPrivate: false, storageURL: tmp)
        h.recordVisit(url: "https://docs.swift.org", title: "Swift Docs", now: base)
        h.recordVisit(url: "https://docs.swift.org/", title: "Swift Documentation", now: base.addingTimeInterval(60))
        h.recordVisit(url: "https://swift.org", title: "Swift", now: base.addingTimeInterval(120))
        h.recordVisit(url: "kestrel://start", title: "New Tab", now: base.addingTimeInterval(180))
        h.recordVisit(url: "javascript:alert(1)", title: "Bad", now: base.addingTimeInterval(180))
        h.recordVisit(url: "file:///etc/passwd", title: "File", now: base.addingTimeInterval(180))
        h.recordVisit(url: "https://", title: "EmptyHost", now: base.addingTimeInterval(180))

        let top = h.suggestions(query: "swift", limit: 5, now: base.addingTimeInterval(200))
        #expect(top.count == 2)
        #expect(top[0].url == "https://docs.swift.org")
        #expect(top[0].visitCount == 2)
        #expect(top[0].title == "Swift Documentation")
        #expect(top[1].url == "https://swift.org")
        #expect(top[1].visitCount == 1)

        // Persist and check 0600 permissions.
        h.flush()
        let attrs = try FileManager.default.attributesOfItem(atPath: tmp.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posix == 0o600)
        let originalBytes = try Data(contentsOf: tmp)

        // Private mode reads ZERO seeded history and records/writes ZERO history.
        let priv = HistoryStore(isPrivate: true, storageURL: tmp)
        #expect(priv.isPrivate)
        #expect(priv.items.isEmpty)
        #expect(priv.suggestions(query: "swift").isEmpty)
        priv.recordVisit(url: "https://secret.example", title: "Secret", now: base.addingTimeInterval(300))
        #expect(priv.suggestions(query: "secret").isEmpty)
        priv.flush()
        let afterBytes = try Data(contentsOf: tmp)
        #expect(afterBytes == originalBytes)

        let privFreshTmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-hist-priv-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: privFreshTmp) }
        let privFresh = HistoryStore(isPrivate: true, storageURL: privFreshTmp)
        privFresh.recordVisit(url: "https://nowrite.example", title: "NoWrite", now: base)
        privFresh.flush()
        #expect(!FileManager.default.fileExists(atPath: privFreshTmp.path))
    }

    @MainActor
    @Test func historyEnforcesMaxItemsLoadFilterClearPruneAndRemove() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-hist-bound-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        let h = HistoryStore(isPrivate: false, storageURL: tmp)
        for i in 0..<(HistoryStore.maxItems + 15) {
            h.recordVisit(url: "https://site-\(i).example", title: "Site \(i)", now: base.addingTimeInterval(Double(i)))
        }
        #expect(h.items.count == HistoryStore.maxItems)
        // Oldest entries should have been evicted.
        #expect(h.suggestions(query: "site-0.example").isEmpty)
        #expect(!h.suggestions(query: "site-\(HistoryStore.maxItems + 14).example").isEmpty)

        // Remove single entry.
        if let target = h.suggestions(query: "site-\(HistoryStore.maxItems + 14).example").first {
            #expect(h.remove(id: target.id))
            #expect(h.suggestions(query: "site-\(HistoryStore.maxItems + 14).example").isEmpty)
        }

        // Prune older than cutoff.
        let pruneCutoff = base.addingTimeInterval(Double(HistoryStore.maxItems + 5))
        let pruned = h.prune(olderThan: pruneCutoff)
        #expect(pruned > 0)
        #expect(h.items.allSatisfy { $0.lastVisitedAt >= pruneCutoff })

        // Clear since cutoff.
        let clearCutoff = base.addingTimeInterval(Double(HistoryStore.maxItems + 10))
        let clearedRecent = h.clear(since: clearCutoff)
        #expect(clearedRecent > 0)
        #expect(h.items.allSatisfy { $0.lastVisitedAt < clearCutoff })

        // Clear all.
        let clearedAll = h.clear(since: nil)
        #expect(clearedAll > 0)
        #expect(h.items.isEmpty)
        h.flush()

        // Seed file directly with invalid schemes; load(from:) must strip them.
        let iso = ISO8601DateFormatter().string(from: base)
        let seeded: [[String: Any]] = [
            ["id": UUID().uuidString, "url": "https://valid.example", "title": "Valid", "visitCount": 3, "lastVisitedAt": iso],
            ["id": UUID().uuidString, "url": "http://valid-http.example/a", "title": "ValidHTTP", "visitCount": 1, "lastVisitedAt": iso],
            ["id": UUID().uuidString, "url": "javascript:alert(1)", "title": "JS", "visitCount": 99, "lastVisitedAt": iso],
            ["id": UUID().uuidString, "url": "file:///etc/passwd", "title": "File", "visitCount": 99, "lastVisitedAt": iso],
            ["id": UUID().uuidString, "url": "data:text/html,x", "title": "Data", "visitCount": 99, "lastVisitedAt": iso],
            ["id": UUID().uuidString, "url": "kestrel://start", "title": "Internal", "visitCount": 99, "lastVisitedAt": iso],
            ["id": UUID().uuidString, "url": "https://", "title": "NoHost", "visitCount": 99, "lastVisitedAt": iso]
        ]
        let data = try JSONSerialization.data(withJSONObject: seeded)
        try data.write(to: tmp, options: .atomic)

        let reloaded = HistoryStore(isPrivate: false, storageURL: tmp)
        #expect(reloaded.items.count == 2)
        #expect(reloaded.items.contains { $0.url == "https://valid.example" })
        #expect(reloaded.items.contains { $0.url == "http://valid-http.example/a" })
    }

    @Test func omniboxSuggestionRankerOrdersTabsBookmarksHistorySearchAndDedups() {
        let spaceID = UUID()
        let activeID = UUID()
        let otherTabID = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let tabs = [
            BrowserTabModel(id: activeID, spaceID: spaceID, title: "Swift Active", urlString: "https://active.swift.org", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: nil, lastActiveAt: now, blockedCount: 0, webMCPTools: []),
            BrowserTabModel(id: otherTabID, spaceID: spaceID, title: "Swift Evolution", urlString: "https://forums.swift.org", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: nil, lastActiveAt: now, blockedCount: 0, webMCPTools: []),
        ]
        let bookmarks = [
            BookmarkItem(id: UUID(), title: "Swift Forums Dup", url: "https://forums.swift.org/", folder: "Dev", createdAt: now),
            BookmarkItem(id: UUID(), title: "Swift Book", url: "https://docs.swift.org/swift-book", folder: "Dev", createdAt: now),
        ]
        let history = [
            HistoryEntry(id: UUID(), url: "https://docs.swift.org/swift-book/", title: "Swift Book Dup", visitCount: 10, lastVisitedAt: now),
            HistoryEntry(id: UUID(), url: "https://swift.org", title: "Swift Home", visitCount: 2, lastVisitedAt: now),
            HistoryEntry(id: UUID(), url: "https://pkg.swift.org", title: "Swift Packages", visitCount: 5, lastVisitedAt: now),
        ]

        let ranked = OmniboxSuggestionRanker.build(
            query: "swift",
            tabs: tabs,
            activeTabID: activeID,
            bookmarks: bookmarks,
            history: history,
            maxTotal: 8,
            now: now
        )

        #expect(ranked.map(\.kind) == [.tab, .bookmark, .history, .history, .search])
        #expect(ranked[0].url == "https://forums.swift.org")
        #expect(ranked[0].targetTabID == otherTabID)
        #expect(ranked[1].url == "https://docs.swift.org/swift-book")
        #expect(ranked[2].url == "https://pkg.swift.org")
        #expect(ranked[3].url == "https://swift.org")
        #expect(ranked[4].url == "https://duckduckgo.com/?q=swift")
        #expect(ranked.count == 5)

        // Backwards-compatible DataRetentionPolicy decoding when historyRetentionDays is absent.
        let legacyJSON = Data(#"{"autoCleanEnabled":true,"cacheRetentionDays":7,"downloadHistoryDays":14,"auditRetentionDays":14,"auditMaxBytes":10485760,"idleSiteDataDays":0,"clearLogsOnQuit":false}"#.utf8)
        let decoded = try? JSONDecoder().decode(DataRetentionPolicy.self, from: legacyJSON)
        #expect(decoded?.historyRetentionDays == 90)
    }

    @Test @MainActor func openTabBackgroundDoesNotStealFocus() {
        let store = BrowserStore(isPrivate: true)
        let firstSpaceID = store.activeSpaceID
        let firstID = store.activeTabID
        let bg = store.openTab(urlString: "https://example.com", activate: false)
        #expect(store.activeTabID == firstID)
        #expect(store.activeSpaceID == firstSpaceID)
        #expect(store.tabs.contains(where: { $0.id == bg.id }))
    }

    @Test func crashAutoRetryCooldownLogic() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // First crash ever -> auto-retry once.
        #expect(TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: nil, now: base))
        // Repeated crash within 10 s (including exact boundary 10 s) -> show recovery page.
        #expect(!TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(0)))
        #expect(!TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(5)))
        #expect(!TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(10)))
        // Clock skew (now < lastCrashAt) -> fail safe, do not retry.
        #expect(!TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(-1)))
        // Crash after cooldown expires -> auto-retry allowed again.
        #expect(TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(10.01)))
        #expect(TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(60)))
        // Custom cooldown window.
        #expect(!TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(30), cooldownSeconds: 30))
        #expect(TabWebViewHost.shouldAutoRetryCrash(lastCrashAt: base, now: base.addingTimeInterval(31), cooldownSeconds: 30))
    }

    @Test func siteZoomClampingBoundsAndNonFinite() {
        #expect(BrowserStore.clampedZoom(0.5) == 0.5)
        #expect(BrowserStore.clampedZoom(3.0) == 3.0)
        #expect(BrowserStore.clampedZoom(1.25) == 1.25)
        #expect(BrowserStore.clampedZoom(0.1) == 0.5)
        #expect(BrowserStore.clampedZoom(-2.0) == 0.5)
        #expect(BrowserStore.clampedZoom(4.5) == 3.0)
        #expect(BrowserStore.clampedZoom(.nan) == 1.0)
        #expect(BrowserStore.clampedZoom(.infinity) == 1.0)
        #expect(BrowserStore.clampedZoom(-.infinity) == 1.0)
    }

    @MainActor
    @Test func siteZoomPerHostStorageResetAndLowercase() {
        let store = BrowserStore(isPrivate: true)
        #expect(store.zoomLevel(forHost: nil) == 1.0)
        #expect(store.zoomLevel(forHost: "") == 1.0)
        #expect(store.zoomLevel(forHost: "   ") == 1.0)
        #expect(store.zoomLevel(forHost: "example.com") == 1.0)

        store.setZoomLevel(1.25, forHost: "Example.COM")
        #expect(store.zoomLevel(forHost: "example.com") == 1.25)
        #expect(store.zoomLevel(forHost: "  EXAMPLE.COM ") == 1.25)
        #expect(store.siteZoomLevels["example.com"] == 1.25)

        store.setZoomLevel(0.1, forHost: "tiny.example")
        #expect(store.zoomLevel(forHost: "tiny.example") == 0.5)

        store.setZoomLevel(9.0, forHost: "huge.example")
        #expect(store.zoomLevel(forHost: "huge.example") == 3.0)

        // Reset at 100% (within 0.01 tolerance) removes the stored entry.
        store.setZoomLevel(1.005, forHost: "EXAMPLE.COM")
        #expect(store.zoomLevel(forHost: "example.com") == 1.0)
        #expect(store.siteZoomLevels["example.com"] == nil)

        store.setZoomLevel(1.0, forHost: "tiny.example")
        #expect(store.siteZoomLevels["tiny.example"] == nil)

        // Invalid hosts are ignored.
        store.setZoomLevel(1.5, forHost: nil)
        store.setZoomLevel(1.5, forHost: "   ")
        #expect(store.siteZoomLevels.count == 1)
    }

    @MainActor
    @Test func siteZoomEnforcesMaxHostsCapAndEvictsOldest() {
        let store = BrowserStore(isPrivate: true)
        let total = BrowserStore.maxSiteZoomHosts + 20
        for i in 0..<total {
            if i == 50 {
                // Touch host-0 so it moves to the back of the recency order.
                store.setZoomLevel(1.4, forHost: "host-0.example")
            }
            store.setZoomLevel(1.2, forHost: "host-\(i).example")
        }
        #expect(store.siteZoomLevels.count == BrowserStore.maxSiteZoomHosts)
        // host-0 was refreshed, so it must survive eviction.
        #expect(store.zoomLevel(forHost: "host-0.example") == 1.4)
        // host-1 through host-20 should be evicted (20 oldest untouched hosts).
        #expect(store.zoomLevel(forHost: "host-1.example") == 1.0)
        #expect(store.zoomLevel(forHost: "host-20.example") == 1.0)
        #expect(store.zoomLevel(forHost: "host-21.example") == 1.2)
        #expect(store.zoomLevel(forHost: "host-\(total - 1).example") == 1.2)
    }

    @MainActor
    @Test func siteZoomPrivateModeDoesNotPersistToDisk() {
        let stateURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kestrel/state.json")
        let existedBefore = FileManager.default.fileExists(atPath: stateURL.path)
        let bytesBefore = existedBefore ? (try? Data(contentsOf: stateURL)) : nil

        let priv = BrowserStore(isPrivate: true)
        priv.setZoomLevel(1.5, forHost: "private-only.example")
        #expect(priv.zoomLevel(forHost: "private-only.example") == 1.5)
        priv.scheduleSave()
        priv.saveState(sync: true)

        let existedAfter = FileManager.default.fileExists(atPath: stateURL.path)
        #expect(existedAfter == existedBefore)
        if existedBefore {
            let bytesAfter = try? Data(contentsOf: stateURL)
            #expect(bytesAfter == bytesBefore)
        }
    }

    @Test func siteZoomSanitizeAndOmniboxLabel() {
        var raw: [String: Double] = [
            "  ": 1.5,
            "One.Example": 1.0,
            "NearOne.Example": 0.995,
            "Low.Example": 0.2,
            "High.Example": 4.2,
            "Bad.Example": .nan,
            "Mixed.Example": 1.25,
        ]
        for i in 0..<520 {
            raw["z-\(String(format: "%03d", i)).example"] = 1.3
        }
        let clean = BrowserStore.sanitizeZoomLevels(raw)
        #expect(clean.count == BrowserStore.maxSiteZoomHosts)
        #expect(clean["one.example"] == nil)
        #expect(clean["nearone.example"] == nil)
        #expect(clean["bad.example"] == nil)
        #expect(clean["low.example"] == 0.5)
        #expect(clean["high.example"] == 3.0)
        #expect(clean["mixed.example"] == 1.25)

        #expect(OmniboxView.formattedZoomLabel(1.0) == nil)
        #expect(OmniboxView.formattedZoomLabel(1.005) == nil)
        #expect(OmniboxView.formattedZoomLabel(0.995) == nil)
        #expect(OmniboxView.formattedZoomLabel(1.25) == "125%")
        #expect(OmniboxView.formattedZoomLabel(0.9) == "90%")
        #expect(OmniboxView.formattedZoomLabel(0.2) == "50%")
        #expect(OmniboxView.formattedZoomLabel(5.0) == "300%")
    }

    @MainActor
    @Test func tabMediaStateTransitionsAndNoOpSuppression() async {
        let store = BrowserStore(isPrivate: true)
        guard let tabID = store.activeTabID else {
            Issue.record("Expected active tab")
            return
        }

        // Initial defaults.
        #expect(store.activeTab?.isPlayingAudio == false)
        #expect(store.activeTab?.isMuted == false)

        func flushMain() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }

        // Flip playing -> true marks dirty once; repeating same value does not mark dirty.
        // Attach before init-time compileContentRuleLists() completes so we also verify
        // rule compilation never emits spurious `.tabs` dirty notifications.
        var dirtyCalls = 0
        store.onDirty = { flags in
            if flags.contains(.tabs) { dirtyCalls += 1 }
        }

        store.setTabMediaState(id: tabID, isPlaying: true)
        #expect(store.activeTab?.isPlayingAudio == true)
        #expect(store.activeTab?.isMuted == false)
        await flushMain()
        #expect(dirtyCalls == 1)

        // Repeating identical values must suppress dirty notification.
        store.setTabMediaState(id: tabID, isPlaying: true, isMuted: false)
        await flushMain()
        #expect(dirtyCalls == 1)

        // Toggle mute flips and returns new state.
        let muted1 = store.toggleTabMute(id: tabID)
        #expect(muted1 == true)
        #expect(store.activeTab?.isMuted == true)
        await flushMain()
        #expect(dirtyCalls == 2)

        // Resetting playing on navigation keeps muted intact.
        store.setTabMediaState(id: tabID, isPlaying: false)
        #expect(store.activeTab?.isPlayingAudio == false)
        #expect(store.activeTab?.isMuted == true)
        await flushMain()
        #expect(dirtyCalls == 3)

        // Unmute returns false.
        let muted2 = store.toggleTabMute(id: tabID)
        #expect(muted2 == false)
        #expect(store.activeTab?.isMuted == false)
        await flushMain()
        #expect(dirtyCalls == 4)

        // Unknown tab ID is a safe no-op.
        let unknown = UUID()
        store.setTabMediaState(id: unknown, isPlaying: true, isMuted: true)
        #expect(store.toggleTabMute(id: unknown) == false)
        await flushMain()
        #expect(dirtyCalls == 4)
        store.shutdown()
    }

    @Test func mediaScriptsSanityAndStrictBoolValidation() {
        let observer = KestrelWebScripts.mediaObserverJS
        #expect(observer.contains("mediaState"))
        #expect(observer.contains("kestrel:"))
        #expect(observer.contains("frameId"))
        #expect(observer.contains("crypto.randomUUID"))
        #expect(observer.contains("volumechange"))
        #expect(observer.contains("__kestrelMuted === true"))
        #expect(observer.contains("el.muted = true"))
        #expect(observer.contains("__kestrelWasMuted"))
        #expect(observer.contains("pagehide"))

        let muteJS = KestrelWebScripts.setMediaMutedJS(true)
        #expect(muteJS.contains("__kestrelMuted = true"))
        #expect(muteJS.contains("__kestrelWasMuted"))
        #expect(muteJS.contains("MutationObserver"))
        #expect(muteJS.contains("audio, video"))

        let unmuteJS = KestrelWebScripts.setMediaMutedJS(false)
        #expect(unmuteJS.contains("__kestrelMuted = false"))
        #expect(unmuteJS.contains("__kestrelWasMuted === '1'"))
        #expect(unmuteJS.contains("disconnect"))

        let valid = TabWebViewHost.parseMediaStatePayload(["playing": true, "muted": false, "frameId": "abc-123_!@#"])
        #expect(valid?.playing == true)
        #expect(valid?.muted == false)
        #expect(valid?.frameID == "abc-123")

        let overlong = TabWebViewHost.parseMediaStatePayload([
            "playing": false,
            "muted": true,
            "frameId": String(repeating: "a", count: 60)
        ])
        #expect(overlong?.frameID?.count == 40)

        let badID = TabWebViewHost.parseMediaStatePayload(["playing": true, "muted": false, "frameId": "$$$"])
        #expect(badID?.frameID == nil)

        #expect(TabWebViewHost.parseMediaStatePayload(["playing": 1, "muted": 0]) == nil)
        #expect(TabWebViewHost.parseMediaStatePayload(["playing": "true", "muted": false]) == nil)
        #expect(TabWebViewHost.parseMediaStatePayload(["playing": true]) == nil)
    }

    @MainActor
    @Test func mediaFrameTrackerFIFOOrderCapAndReset() {
        var tracker = MediaFrameTracker()
        #expect(!tracker.isAnyPlaying)

        // Fill to capacity (16) with frame-0 playing, frames 1..15 silent.
        let r0 = tracker.update(key: "frame-0", playing: true)
        #expect(r0)
        for i in 1..<MediaFrameTracker.maxFrames {
            let ri = tracker.update(key: "frame-\(i)", playing: false)
            #expect(ri)
        }
        #expect(tracker.entries.count == MediaFrameTracker.maxFrames)
        #expect(tracker.entries.first?.key == "frame-0")

        // Updating an existing entry does not evict anything or grow count.
        let r2 = tracker.update(key: "frame-2", playing: true)
        #expect(r2)
        #expect(tracker.entries.count == MediaFrameTracker.maxFrames)
        #expect(tracker.entries.first?.key == "frame-0")

        // Adding a 17th frame deterministically evicts oldest (frame-0) in FIFO order.
        let r16 = tracker.update(key: "frame-16", playing: false)
        #expect(r16)
        #expect(tracker.entries.count == MediaFrameTracker.maxFrames)
        #expect(tracker.entries.first?.key == "frame-1")
        #expect(tracker.entries.last?.key == "frame-16")
        #expect(tracker.isAnyPlaying) // frame-2 is still playing

        // Stopping frame-2 clears aggregate playback.
        let rStop = tracker.update(key: "frame-2", playing: false)
        #expect(!rStop)
        #expect(!tracker.isAnyPlaying)

        // Reset clears all entries.
        let rRestart = tracker.update(key: "frame-16", playing: true)
        #expect(rRestart)
        tracker.removeAll()
        #expect(tracker.entries.isEmpty)
        #expect(!tracker.isAnyPlaying)
    }

    @MainActor
    @Test func duplicateTabInsertsAfterSourceAndActivates() {
        let store = BrowserStore(isPrivate: true)
        let first = store.activeTab!
        store.updateTab(id: first.id, url: "https://source.example", title: "Source Page")
        store.togglePin(tabID: first.id)
        let tail = store.openTab(urlString: "https://tail.example", title: "Tail", activate: false)

        let dup = store.duplicateTab(id: first.id)
        #expect(dup != nil)
        guard let dup else { return }

        let activeSpaceTabs = store.tabsInActiveSpace
        #expect(activeSpaceTabs.count == 3)
        #expect(activeSpaceTabs[0].id == first.id)
        #expect(activeSpaceTabs[1].id == dup.id)
        #expect(activeSpaceTabs[2].id == tail.id)
        #expect(dup.urlString == "https://source.example")
        #expect(dup.title == "Source Page")
        #expect(dup.spaceID == first.spaceID)
        #expect(!dup.isPinned)
        #expect(store.activeTabID == dup.id)

        #expect(store.duplicateTab(id: UUID()) == nil)
        #expect(store.tabsInActiveSpace.count == 3)
    }

    @MainActor
    @Test func closeOtherTabsPreservesPinnedKeptAndOtherSpaces() {
        let store = BrowserStore(isPrivate: true)
        let spaceA = store.activeSpaceID
        let pinned = store.activeTab!
        store.updateTab(id: pinned.id, url: "https://pinned.example", title: "Pinned")
        store.togglePin(tabID: pinned.id)

        let t1 = store.openTab(urlString: "https://one.example", title: "One")
        let kept = store.openTab(urlString: "https://keep.example", title: "Keep")
        let t2 = store.openTab(urlString: "https://two.example", title: "Two")

        // Add a tab in a second space to verify cross-space isolation.
        store.createSpace(name: "Other", ephemeral: true)
        let spaceB = store.activeSpaceID
        let otherSpaceTab = store.tabs.first(where: { $0.spaceID == spaceB })!
        store.switchSpace(id: spaceA)
        store.activeTabID = t2.id

        store.closeOtherTabs(keeping: kept.id)

        let remainingA = store.tabs.filter { $0.spaceID == spaceA }.map(\.id)
        #expect(remainingA == [pinned.id, kept.id])
        #expect(!remainingA.contains(t1.id))
        #expect(!remainingA.contains(t2.id))
        #expect(store.tabs.contains(where: { $0.id == otherSpaceTab.id }))
        #expect(store.activeTabID == kept.id)

        // Unknown ID is a safe no-op.
        store.closeOtherTabs(keeping: UUID())
        #expect(store.tabs.filter { $0.spaceID == spaceA }.count == 2)
    }

    @MainActor
    @Test func closeTabsBelowPreservesAboveTargetPinnedAndOtherSpaces() {
        let store = BrowserStore(isPrivate: true)
        let spaceA = store.activeSpaceID
        let top = store.activeTab!
        store.updateTab(id: top.id, url: "https://top.example", title: "Top")

        let target = store.openTab(urlString: "https://target.example", title: "Target")
        let below1 = store.openTab(urlString: "https://below1.example", title: "Below 1")
        let belowPinned = store.openTab(urlString: "https://below-pinned.example", title: "Below Pinned")
        store.togglePin(tabID: belowPinned.id)
        let below2 = store.openTab(urlString: "https://below2.example", title: "Below 2")

        // Add a tab in a second space to verify cross-space isolation.
        store.createSpace(name: "Other", ephemeral: true)
        let spaceB = store.activeSpaceID
        let otherSpaceTab = store.tabs.first(where: { $0.spaceID == spaceB })!
        store.switchSpace(id: spaceA)
        store.activeTabID = below2.id

        store.closeTabsBelow(id: target.id)

        let remainingA = store.tabs.filter { $0.spaceID == spaceA }.map(\.id)
        #expect(remainingA == [top.id, target.id, belowPinned.id])
        #expect(!remainingA.contains(below1.id))
        #expect(!remainingA.contains(below2.id))
        #expect(store.tabs.contains(where: { $0.id == otherSpaceTab.id }))
        #expect(store.activeTabID == target.id)

        // Unknown ID is a safe no-op.
        store.closeTabsBelow(id: UUID())
        #expect(store.tabs.filter { $0.spaceID == spaceA }.count == 3)
    }

    @Test func findBarFormatMatchStatusHandlesCountsAndCaps() {
        #expect(FindBarView.formatMatchStatus(found: false, current: 0, total: 0) == "No match")
        #expect(FindBarView.formatMatchStatus(found: false, current: 1, total: 5) == "No match")
        #expect(FindBarView.formatMatchStatus(found: true, current: 1, total: 0) == "Match")
        #expect(FindBarView.formatMatchStatus(found: true, current: 1, total: 7) == "1 of 7")
        #expect(FindBarView.formatMatchStatus(found: true, current: 7, total: 7) == "7 of 7")
        #expect(FindBarView.formatMatchStatus(found: true, current: 0, total: 4) == "1 of 4")
        #expect(FindBarView.formatMatchStatus(found: true, current: 9, total: 4) == "4 of 4")
        #expect(FindBarView.formatMatchStatus(found: true, current: 3, total: 1000) == "3 of 999+")
        #expect(FindBarView.formatMatchStatus(found: true, current: 1000, total: 1000) == "999 of 999+")
        #expect(FindBarView.formatMatchStatus(found: true, current: 3, total: 1500) == "3 of 999+")
    }

    @Test func countFindMatchesJSUsesTreeWalkerCapAndSafeEscaping() {
        let normal = KestrelWebScripts.countFindMatchesJS(query: "kestrel", caseSensitive: false)
        #expect(normal.contains("createTreeWalker"))
        #expect(normal.contains("NodeFilter.SHOW_TEXT"))
        #expect(normal.contains("SCRIPT"))
        #expect(normal.contains("STYLE"))
        #expect(normal.contains("NOSCRIPT"))
        #expect(normal.contains("TEXTAREA"))
        #expect(normal.contains("INPUT"))
        #expect(normal.contains("1000"))
        #expect(normal.contains("false"))

        let cs = KestrelWebScripts.countFindMatchesJS(query: "Kestrel", caseSensitive: true)
        #expect(cs.contains("true"))

        let evil = "a\"); alert('xss'); //\n\\"
        let escaped = KestrelWebScripts.countFindMatchesJS(query: evil, caseSensitive: false)
        // Must be JSON-encoded via jsonLiteral rather than interpolated raw.
        #expect(escaped.contains(KestrelWebScripts.jsonLiteral(evil)))
        #expect(!escaped.contains("a\"); alert('xss')"))
    }

    @Test func siteInfoSnapshotSummarizesHTTPSHTTPInternalAndUntrusted() {
        let validCert = SiteCertificateSummary(subject: "example.com", issuer: "Let's Encrypt", isTrusted: true, errorReason: nil)
        let https = SiteInfoSnapshot.build(
            urlString: "https://Example.COM/docs?q=1",
            isShieldEnabled: true,
            isLockdown: false,
            certificateSummary: validCert,
            permissions: [.camera: .allow, .microphone: .deny]
        )
        #expect(https.connectionState == .secure)
        #expect(https.scheme == "https")
        #expect(https.host == "example.com")
        #expect(https.symbolName == "lock.fill")
        #expect(https.canToggleSiteControls)
        #expect(https.statusTitle == "Connection is secure")
        #expect(https.statusDetail.contains("example.com"))
        #expect(https.statusDetail.contains("Let's Encrypt"))
        #expect(https.permissions[.camera] == .allow)
        #expect(https.permissions[.microphone] == .deny)

        let badCert = SiteCertificateSummary(subject: "bad.example", issuer: nil, isTrusted: false, errorReason: "Certificate has expired.")
        let untrusted = SiteInfoSnapshot.build(
            urlString: "https://bad.example/",
            isShieldEnabled: true,
            isLockdown: true,
            certificateSummary: badCert,
            permissions: [:]
        )
        #expect(untrusted.connectionState == .untrusted)
        #expect(untrusted.symbolName == "exclamationmark.shield.fill")
        #expect(untrusted.statusTitle == "Certificate not trusted")
        #expect(untrusted.statusDetail.contains("expired"))
        #expect(untrusted.canToggleSiteControls)
        #expect(untrusted.isLockdown)

        let http = SiteInfoSnapshot.build(
            urlString: "http://plain.example/login",
            isShieldEnabled: false,
            isLockdown: false,
            certificateSummary: nil,
            permissions: [:]
        )
        #expect(http.connectionState == .insecure)
        #expect(http.symbolName == "exclamationmark.triangle.fill")
        #expect(http.statusTitle.contains("Not secure"))
        #expect(http.canToggleSiteControls)
        #expect(!http.isShieldEnabled)

        let internalPage = SiteInfoSnapshot.build(
            urlString: "kestrel://start#shields",
            isShieldEnabled: true,
            isLockdown: false,
            certificateSummary: nil,
            permissions: [:]
        )
        #expect(internalPage.connectionState == .internalPage)
        #expect(internalPage.symbolName == "terminal")
        #expect(!internalPage.canToggleSiteControls)

        let blank = SiteInfoSnapshot.build(
            urlString: "about:blank",
            isShieldEnabled: true,
            isLockdown: false,
            certificateSummary: nil,
            permissions: [:]
        )
        #expect(blank.connectionState == .other)
        #expect(!blank.canToggleSiteControls)
    }

    @Test func siteInfoTLSErrorClassificationAndHostMatching() {
        let expiredErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateHasBadDate)
        #expect(SiteInfoSnapshot.classifyTLSError(expiredErr).lowercased().contains("expired"))

        let untrustedErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        #expect(SiteInfoSnapshot.classifyTLSError(untrustedErr).lowercased().contains("untrusted"))

        let hostErr = NSError(domain: NSOSStatusErrorDomain, code: Int(errSSLHostNameMismatch))
        #expect(SiteInfoSnapshot.classifyTLSError(hostErr).lowercased().contains("hostname"))

        #expect(SiteInfoSnapshot.matchesHost(recordDisplayName: "example.com", targetHost: "example.com"))
        #expect(SiteInfoSnapshot.matchesHost(recordDisplayName: "example.com", targetHost: "www.example.com"))
        #expect(SiteInfoSnapshot.matchesHost(recordDisplayName: "sub.example.com", targetHost: "example.com"))
        #expect(!SiteInfoSnapshot.matchesHost(recordDisplayName: "notexample.com", targetHost: "example.com"))
        #expect(!SiteInfoSnapshot.matchesHost(recordDisplayName: "example.com", targetHost: "notexample.com"))
        #expect(!SiteInfoSnapshot.matchesHost(recordDisplayName: "", targetHost: "example.com"))
    }

    @MainActor
    @Test func sitePermissionsSetResetCapAndPrivateNonPersistence() {
        let stateURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kestrel/state.json")
        let existedBefore = FileManager.default.fileExists(atPath: stateURL.path)
        let bytesBefore = existedBefore ? (try? Data(contentsOf: stateURL)) : nil

        let store = BrowserStore(isPrivate: true)
        #expect(store.sitePermission(forHost: "example.com", kind: .camera) == nil)
        #expect(store.sitePermissions(forHost: nil).isEmpty)

        store.setSitePermission(.allow, forHost: "Example.COM", kind: .camera)
        store.setSitePermission(.deny, forHost: "  example.com ", kind: .microphone)
        #expect(store.sitePermission(forHost: "example.com", kind: .camera) == .allow)
        #expect(store.sitePermission(forHost: "EXAMPLE.COM", kind: .microphone) == .deny)
        #expect(store.sitePermission(forHost: "example.com", kind: .geolocation) == nil)

        // Reset removes all permissions for that host.
        store.resetSitePermissions(forHost: "EXAMPLE.COM")
        #expect(store.sitePermissions(forHost: "example.com").isEmpty)

        // Ignored empty/nil hosts.
        store.setSitePermission(.allow, forHost: nil, kind: .camera)
        store.setSitePermission(.allow, forHost: "   ", kind: .camera)
        #expect(store.sitePermissions.isEmpty)

        // Bounded max host cap with oldest eviction (touch host-0 so it survives).
        let total = BrowserStore.maxSitePermissionHosts + 15
        for i in 0..<total {
            if i == 25 {
                store.setSitePermission(.deny, forHost: "perm-0.example", kind: .microphone)
            }
            store.setSitePermission(.allow, forHost: "perm-\(i).example", kind: .camera)
        }
        #expect(store.sitePermissions.count == BrowserStore.maxSitePermissionHosts)
        #expect(store.sitePermission(forHost: "perm-0.example", kind: .microphone) == .deny)
        #expect(store.sitePermission(forHost: "perm-1.example", kind: .camera) == nil)
        #expect(store.sitePermission(forHost: "perm-15.example", kind: .camera) == nil)
        #expect(store.sitePermission(forHost: "perm-16.example", kind: .camera) == .allow)

        // Private mode MUST NOT persist to disk.
        store.scheduleSave()
        store.saveState(sync: true)
        let existedAfter = FileManager.default.fileExists(atPath: stateURL.path)
        #expect(existedAfter == existedBefore)
        if existedBefore {
            #expect((try? Data(contentsOf: stateURL)) == bytesBefore)
        }

        // Sanitizer strips unknown keys and caps count.
        var raw: [String: [String: String]] = [
            "Bad.Example": ["bogus": "allow", "camera": "maybe"],
            "Valid.Example": ["camera": "allow", "geolocation": "deny"],
            "  ": ["camera": "allow"],
        ]
        for i in 0..<520 {
            raw["s-\(String(format: "%03d", i)).example"] = ["camera": "allow"]
        }
        let clean = BrowserStore.sanitizeSitePermissions(raw)
        #expect(clean.count == BrowserStore.maxSitePermissionHosts)
        #expect(clean["bad.example"] == nil)
        #expect(clean["valid.example"] == [.camera: .allow, .geolocation: .deny])
    }

    @Test func normalizePermissionOriginHandlesDefaultsIPv6AndRejectsOpaque() {
        #expect(BrowserStore.normalizePermissionOrigin(protocol: "HTTPS", host: "Example.COM", port: 443) == "https://example.com")
        #expect(BrowserStore.normalizePermissionOrigin(protocol: "http", host: "localhost", port: 80) == "http://localhost")
        #expect(BrowserStore.normalizePermissionOrigin(protocol: "http", host: "127.0.0.1", port: 8765) == "http://127.0.0.1:8765")
        #expect(BrowserStore.normalizePermissionOrigin(protocol: "https", host: "::1", port: 8443) == "https://[::1]:8443")
        #expect(BrowserStore.normalizePermissionOrigin(protocol: "file", host: "", port: 0) == nil)
        #expect(BrowserStore.normalizePermissionOrigin(protocol: "data", host: "example.com", port: 0) == nil)
        #expect(BrowserStore.normalizePermissionOrigin(urlString: "https://Example.COM:443/path?q=1") == "https://example.com")
        #expect(BrowserStore.normalizePermissionOrigin(urlString: "http://127.0.0.1:3000/login") == "http://127.0.0.1:3000")
        #expect(BrowserStore.normalizePermissionOrigin(urlString: "kestrel://start") == nil)
    }

    @Test func tlsEndpointMatchingPreservesPortsAndClassifiesCertErrors() {
        let defaultHTTPS = TabWebViewHost.TLSEndpoint.from(url: URL(string: "https://Example.COM/path"))
        let explicit443 = TabWebViewHost.TLSEndpoint.fromChallenge(host: "example.com", port: 443)
        let altPort = TabWebViewHost.TLSEndpoint.fromChallenge(host: "example.com", port: 8443)
        let explicitAltURL = TabWebViewHost.TLSEndpoint.from(url: URL(string: "https://example.com:8443/app"))

        #expect(defaultHTTPS == explicit443)
        #expect(defaultHTTPS != altPort)
        #expect(altPort == explicitAltURL)
        #expect(defaultHTTPS?.httpsURLString == "https://example.com/")
        #expect(altPort?.httpsURLString == "https://example.com:8443/")
        #expect(TabWebViewHost.TLSEndpoint.from(url: URL(string: "kestrel://start")) == nil)

        #expect(TabWebViewHost.isTLSCertificateError(NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)))
        #expect(TabWebViewHost.isTLSCertificateError(NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateHasBadDate)))
        #expect(TabWebViewHost.isTLSCertificateError(NSError(domain: NSURLErrorDomain, code: NSURLErrorClientCertificateRejected)))
        #expect(!TabWebViewHost.isTLSCertificateError(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        #expect(!TabWebViewHost.isTLSCertificateError(NSError(domain: "other", code: NSURLErrorServerCertificateUntrusted)))
    }

    @Test func classifyExternalOpenURLAllowsSafeSchemesAndRejectsUnsafeInputs() {
        // Allowed HTTP / HTTPS URLs (including @ in path/query, which is NOT userinfo@)
        if case .open(let norm) = AppDelegate.classifyExternalOpenURL(URL(string: "https://example.com/docs?q=1")!) {
            #expect(norm == "https://example.com/docs?q=1")
        } else {
            Issue.record("Expected valid https URL to be allowed")
        }

        if case .open(let norm) = AppDelegate.classifyExternalOpenURL(URL(string: "http://example.com/path")!) {
            #expect(norm == "http://example.com/path")
        } else {
            Issue.record("Expected valid http URL to be allowed")
        }

        if case .open(let norm) = AppDelegate.classifyExternalOpenURL(URL(string: "HTTPS://EXAMPLE.COM/@user/post?email=a@b.com")!) {
            #expect(norm.lowercased().hasPrefix("https://example.com/@user/post"))
        } else {
            Issue.record("Expected uppercase https URL with @ in path/query to be allowed")
        }

        // Allowed known internal kestrel:// routes
        #expect(AppDelegate.classifyExternalOpenURL(URL(string: "kestrel://start")!) == .open(normalizedURL: "kestrel://start"))
        #expect(AppDelegate.classifyExternalOpenURL(URL(string: "kestrel://start#bookmarks")!) == .open(normalizedURL: "kestrel://start#bookmarks"))
        #expect(AppDelegate.classifyExternalOpenURL(URL(string: "kestrel://webmcp-demo")!) == .open(normalizedURL: "kestrel://webmcp-demo"))

        // Rejected dangerous schemes
        let rejectedURLs: [String] = [
            "javascript:alert(1)",
            "JAVASCRIPT:alert(document.cookie)",
            "vbscript:msgbox(1)",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "ftp://example.com/file",
            "mailto:user@example.com",
            "https://google.com@evil.example/",
            "https://user:pass@evil.example/login",
            "https://@evil.example/",
            "kestrel://user@start",
            "https://",
            "http://",
            "kestrel://",
            "kestrel://evil",
            "kestrel://start/evil",
            "kestrel://start#unknown-route",
            "kestrel://start?x=1",
        ]
        for raw in rejectedURLs {
            guard let url = URL(string: raw) else {
                Issue.record("Expected fixture URL to parse: \(raw)")
                continue
            }
            if case .reject = AppDelegate.classifyExternalOpenURL(url) {
                continue
            } else {
                Issue.record("Expected URL to be rejected: \(raw)")
            }
        }
    }

    @Test func classifyExternalOpenURLRejectsControlCharacters() {
        #expect(AppDelegate.containsControlCharacters("https://example.com/\n"))
        #expect(AppDelegate.containsControlCharacters("https://example.com/\r"))
        #expect(AppDelegate.containsControlCharacters("https://example.com/\t"))
        #expect(AppDelegate.containsControlCharacters("https://example.com/\0"))
        #expect(AppDelegate.containsControlCharacters("https://example.com/\u{7F}"))
        #expect(!AppDelegate.containsControlCharacters("https://example.com/path?a=1&b=2#top"))
        #expect(!AppDelegate.containsControlCharacters("kestrel://start#bookmarks"))

        let base = URL(string: "https://example.com/a%0Ab")!
        let ctrlPath = URL(string: "https://example.com/a%00b")!
        #expect(AppDelegate.classifyExternalOpenURL(base) == .open(normalizedURL: "https://example.com/a%0Ab"))
        #expect(AppDelegate.classifyExternalOpenURL(ctrlPath) == .open(normalizedURL: "https://example.com/a%00b"))

        // Verify matchesBundleURL standardizes paths properly
        let appURL = URL(fileURLWithPath: "/Applications/Kestrel.app")
        let sameWithTrailing = URL(fileURLWithPath: "/Applications/Kestrel.app/")
        let otherURL = URL(fileURLWithPath: "/Applications/Safari.app")
        #expect(AppDelegate.matchesBundleURL(sameWithTrailing, bundleURL: appURL))
        #expect(!AppDelegate.matchesBundleURL(otherURL, bundleURL: appURL))
        #expect(!AppDelegate.matchesBundleURL(nil, bundleURL: appURL))
    }

    @Test func searchEnginePresetsResolveQueriesWithEncoding() {
        let def = SearchEngineConfig()
        #expect(def.preset == .duckduckgo)
        #expect(def.activeDisplayName == "DuckDuckGo")

        let cases: [(SearchEnginePreset, String, String)] = [
            (.duckduckgo, "DuckDuckGo", "https://duckduckgo.com/?q=a%26b%2Bc%20d%3De%3Ff%23g%2Fh"),
            (.brave, "Brave Search", "https://search.brave.com/search?q=a%26b%2Bc%20d%3De%3Ff%23g%2Fh"),
            (.kagi, "Kagi", "https://kagi.com/search?q=a%26b%2Bc%20d%3De%3Ff%23g%2Fh"),
            (.startpage, "Startpage", "https://www.startpage.com/sp/search?query=a%26b%2Bc%20d%3De%3Ff%23g%2Fh"),
            (.google, "Google", "https://www.google.com/search?q=a%26b%2Bc%20d%3De%3Ff%23g%2Fh"),
        ]
        for (preset, name, expected) in cases {
            let cfg = SearchEngineConfig(preset: preset)
            #expect(cfg.activeDisplayName == name)
            #expect(cfg.resolve(input: "a&b+c d=e?f#g/h") == expected)
        }

        let custom = SearchEngineConfig(preset: .custom, customTemplate: "https://search.example.org/find?q=%s&safe=1")
        #expect(custom.activeDisplayName == "Custom")
        #expect(custom.resolve(input: "a&b+c") == "https://search.example.org/find?q=a%26b%2Bc&safe=1")

        let customPath = SearchEngineConfig(preset: .custom, customTemplate: "https://search.example.org/q/%s")
        #expect(customPath.resolve(input: "hello world") == "https://search.example.org/q/hello%20world")
    }

    @Test func searchEngineCustomTemplateValidationAndFallback() {
        #expect(SearchEngineConfig.validateCustomTemplate("https://search.example.org/?q=%s") == "https://search.example.org/?q=%s")
        #expect(SearchEngineConfig.validateCustomTemplate("https://search.example.org/search/%s?a=@user") == "https://search.example.org/search/%s?a=@user")
        #expect(SearchEngineConfig.validateCustomTemplate("  HTTPS://search.example.org/?q=%s  ") == "https://search.example.org/?q=%s")
        #expect(SearchEngineConfig.validateCustomTemplate("https://search.example.org/?q=%s&alt=%s") == "https://search.example.org/?q=%s&alt=%s")

        let rejected = [
            "",
            "   ",
            "http://example.com/?q=%s",
            "javascript:alert(%s)",
            "data:text/html,%s",
            "file:///%s",
            "https://example.com/search",
            "https:///?q=%s",
            "https://user:pass@example.com/?q=%s",
            "https://google.com@evil.com/?q=%s",
            "https://@example.com/?q=%s",
            "https://%s.example.com/search",
            "https://example.com/?q=%s\n",
            "https://example.com/?q=%s\r",
            "https://example.com/?q=%s\0",
            "https://example.com/search?q= %s",
            "ftp://example.com/?q=%s",
        ]
        for raw in rejected {
            #expect(SearchEngineConfig.validateCustomTemplate(raw) == nil)
        }

        // Invalid custom template falls back safely to DuckDuckGo.
        let bad = SearchEngineConfig(preset: .custom, customTemplate: "http://evil.example/?q=%s")
        #expect(bad.activeDisplayName == "DuckDuckGo")
        #expect(bad.resolve(input: "swift concurrency") == "https://duckduckgo.com/?q=swift%20concurrency")
    }

    @Test func searchEnginePassthroughForURLsAndExplicitSchemes() {
        let cfg = SearchEngineConfig(preset: .kagi)
        let passthroughInputs = [
            "github.com",
            "sub.example.org/path?x=1",
            "kestrel://start",
            "kestrel://start#profiles",
            "about:blank",
            "http://example.com",
            "https://example.com/docs",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<h1>hi</h1>",
            "vbscript:msgbox(1)",
            "  https://EXAMPLE.COM/test  ",
            "query\nwith\nctrl",
        ]
        for raw in passthroughInputs {
            let expected = raw.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
                ? raw
                : raw.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(cfg.resolve(input: raw) == expected)
        }

        // Contains dot AND space -> treated as search query, not URL host.
        #expect(cfg.resolve(input: "swift 6.2 concurrency") == "https://kagi.com/search?q=swift%206.2%20concurrency")
    }

    @MainActor
    @Test func searchEngineStoreValidationOmniboxAndPrivateNonPersistence() throws {
        let stateURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kestrel/state.json")
        let existedBefore = FileManager.default.fileExists(atPath: stateURL.path)
        let bytesBefore = existedBefore ? (try? Data(contentsOf: stateURL)) : nil

        let store = BrowserStore(isPrivate: true)
        #expect(store.searchEngine == SearchEngineConfig())

        // Reject invalid custom template without mutating.
        #expect(!store.setSearchEngine(SearchEngineConfig(preset: .custom, customTemplate: "javascript:alert(%s)")))
        #expect(store.searchEngine.preset == .duckduckgo)

        // Valid preset update (in-memory only in Private mode).
        #expect(store.setSearchEngine(SearchEngineConfig(preset: .brave)))
        #expect(store.searchEngine.preset == .brave)

        // Omnibox ranker reflects active search engine name & URL.
        let ranked = OmniboxSuggestionRanker.build(
            query: "rust",
            tabs: [],
            activeTabID: nil,
            bookmarks: [],
            history: [],
            maxTotal: 8,
            searchEngine: store.searchEngine
        )
        #expect(ranked.count == 1)
        #expect(ranked[0].subtitle == "Search Brave Search")
        #expect(ranked[0].url == "https://search.brave.com/search?q=rust")

        // Private mode MUST NOT persist to disk.
        store.scheduleSave()
        store.saveState(sync: true)
        #expect(FileManager.default.fileExists(atPath: stateURL.path) == existedBefore)
        if existedBefore {
            #expect((try? Data(contentsOf: stateURL)) == bytesBefore)
        }

        // Codable round-trip + tolerant decoding for unknown future preset.
        let custom = SearchEngineConfig(preset: .custom, customTemplate: "https://kagi.com/search?q=%s")
        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(SearchEngineConfig.self, from: encoded)
        #expect(decoded == custom)

        let futureJSON = Data(#"{"preset":"future_engine"}"#.utf8)
        let futureDecoded = try JSONDecoder().decode(SearchEngineConfig.self, from: futureJSON)
        #expect(futureDecoded == SearchEngineConfig(preset: .duckduckgo, customTemplate: ""))
    }

    @MainActor
    private static func waitForInitialCompile(_ store: BrowserStore) async {
        // Wait for BrowserStore's init-time compileContentRuleLists() to emit its `.all` dirty batch
        // so subsequent dirty-flag assertions never race the background rule loader.
        let deadline = Date().addingTimeInterval(2.0)
        var sawAll = false
        let prev = store.onDirty
        store.onDirty = { flags in
            if flags == .all { sawAll = true }
            prev?(flags)
        }
        while !sawAll && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // Drain any remaining main-queue turn.
        await Task.yield()
        store.onDirty = prev
    }

    @MainActor
    @Test func moveTabReordersWithinActiveSpacePreservesOthersAndClamps() async {
        let store = BrowserStore(isPrivate: true)
        await Self.waitForInitialCompile(store)
        let spaceA = store.activeSpaceID
        let t0 = store.activeTab!
        store.updateTab(id: t0.id, url: "https://zero.example", title: "Zero")
        let t1 = store.openTab(urlString: "https://one.example", title: "One")
        let t2 = store.openTab(urlString: "https://two.example", title: "Two")

        // Create a second space with two tabs to verify cross-space isolation & relative order.
        store.createSpace(name: "Other", ephemeral: true)
        let spaceB = store.activeSpaceID
        let b0 = store.tabs.first(where: { $0.spaceID == spaceB })!
        let b1 = store.openTab(urlString: "https://other.example", title: "Other")
        store.switchSpace(id: spaceA)

        // Interleave a third tab in spaceA after spaceB's tabs so global indices are non-contiguous.
        let t3 = store.openTab(urlString: "https://three.example", title: "Three")
        #expect(store.tabsInActiveSpace.map(\.id) == [t0.id, t1.id, t2.id, t3.id])
        let spaceBGlobalBefore = store.tabs.enumerated().filter { $0.element.spaceID == spaceB }.map { ($0.offset, $0.element.id) }

        func flushMain() async {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        await flushMain()

        var tabDirtyCount = 0
        store.onDirty = { flags in
            if flags.contains(.tabs) { tabDirtyCount += 1 }
        }

        // Move down: t0 (0) -> 2 => [t1, t2, t0, t3]
        store.moveTab(id: t0.id, toIndexInActiveSpace: 2)
        #expect(store.tabsInActiveSpace.map(\.id) == [t1.id, t2.id, t0.id, t3.id])
        await flushMain()
        #expect(tabDirtyCount == 1)

        // Move up: t3 (3) -> 1 => [t1, t3, t2, t0]
        store.moveTab(id: t3.id, toIndexInActiveSpace: 1)
        #expect(store.tabsInActiveSpace.map(\.id) == [t1.id, t3.id, t2.id, t0.id])
        await flushMain()
        #expect(tabDirtyCount == 2)

        // Clamp high out-of-bounds: t1 (0) -> 99 => [t3, t2, t0, t1]
        store.moveTab(id: t1.id, toIndexInActiveSpace: 99)
        #expect(store.tabsInActiveSpace.map(\.id) == [t3.id, t2.id, t0.id, t1.id])
        await flushMain()
        #expect(tabDirtyCount == 3)

        // Clamp low out-of-bounds: t1 (3) -> -5 => [t1, t3, t2, t0]
        store.moveTab(id: t1.id, toIndexInActiveSpace: -5)
        #expect(store.tabsInActiveSpace.map(\.id) == [t1.id, t3.id, t2.id, t0.id])
        await flushMain()
        #expect(tabDirtyCount == 4)

        // No-op when destination equals current index.
        store.moveTab(id: t3.id, toIndexInActiveSpace: 1)
        #expect(store.tabsInActiveSpace.map(\.id) == [t1.id, t3.id, t2.id, t0.id])
        await flushMain()
        #expect(tabDirtyCount == 4)

        // No-op on unknown ID and on a tab belonging to another Space.
        store.moveTab(id: UUID(), toIndexInActiveSpace: 0)
        store.moveTab(id: b0.id, toIndexInActiveSpace: 0)
        #expect(store.tabsInActiveSpace.map(\.id) == [t1.id, t3.id, t2.id, t0.id])
        await flushMain()
        #expect(tabDirtyCount == 4)

        // Other Space's tabs retain exact global slots and relative order.
        let spaceBGlobalAfter = store.tabs.enumerated().filter { $0.element.spaceID == spaceB }.map { ($0.offset, $0.element.id) }
        #expect(spaceBGlobalAfter.map(\.0) == spaceBGlobalBefore.map(\.0))
        #expect(spaceBGlobalAfter.map(\.1) == [b0.id, b1.id])
        store.shutdown()
    }

    @MainActor
    @Test func cycleTabWrapsForwardBackwardAndNoOpsOnSingleTab() async {
        let store = BrowserStore(isPrivate: true)
        await Self.waitForInitialCompile(store)
        let t0 = store.activeTab!

        func flushMain() async {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        await flushMain()

        var tabDirtyCount = 0
        store.onDirty = { flags in
            if flags.contains(.tabs) { tabDirtyCount += 1 }
        }

        // Single tab is a no-op.
        store.cycleTab(delta: 1)
        store.cycleTab(delta: -1)
        #expect(store.activeTabID == t0.id)
        await flushMain()
        #expect(tabDirtyCount == 0)

        let t1 = store.openTab(urlString: "https://one.example", title: "One")
        let t2 = store.openTab(urlString: "https://two.example", title: "Two")
        // Add a tab in another space to verify cycling stays inside activeSpace.
        let spaceA = store.activeSpaceID
        store.createSpace(name: "Other", ephemeral: true)
        _ = store.openTab(urlString: "https://other.example", title: "Other")
        store.switchSpace(id: spaceA)
        store.activeTabID = t0.id
        await flushMain()
        tabDirtyCount = 0

        // Forward step & wrap: t0 -> t1 -> t2 -> t0
        store.cycleTab(delta: 1)
        #expect(store.activeTabID == t1.id)
        store.cycleTab(delta: 1)
        #expect(store.activeTabID == t2.id)
        store.cycleTab(delta: 1)
        #expect(store.activeTabID == t0.id)

        // Backward wrap & step: t0 -> t2 -> t1
        store.cycleTab(delta: -1)
        #expect(store.activeTabID == t2.id)
        store.cycleTab(delta: -1)
        #expect(store.activeTabID == t1.id)

        // Large negative delta safely wraps without negative index crash.
        store.cycleTab(delta: -7) // (1 - 7) mod 3 = 0 -> t0
        #expect(store.activeTabID == t0.id)

        // Full-cycle delta is a no-op (activeTabID unchanged).
        await flushMain()
        let beforeNoOp = tabDirtyCount
        store.cycleTab(delta: 0)
        store.cycleTab(delta: 3)
        store.cycleTab(delta: -3)
        #expect(store.activeTabID == t0.id)
        await flushMain()
        #expect(tabDirtyCount == beforeNoOp)
        store.shutdown()
    }

    @Test func tabCycleKeyShortcutDetection() {
        #expect(AppDelegate.tabCycleDelta(keyCode: 48, modifierFlags: [.control]) == 1)
        #expect(AppDelegate.tabCycleDelta(keyCode: 48, modifierFlags: [.control, .shift]) == -1)
        #expect(AppDelegate.tabCycleDelta(keyCode: 48, modifierFlags: []) == nil)
        #expect(AppDelegate.tabCycleDelta(keyCode: 48, modifierFlags: [.shift]) == nil)
        #expect(AppDelegate.tabCycleDelta(keyCode: 48, modifierFlags: [.control, .command]) == nil)
        #expect(AppDelegate.tabCycleDelta(keyCode: 48, modifierFlags: [.control, .option]) == nil)
        #expect(AppDelegate.tabCycleDelta(keyCode: 49, modifierFlags: [.control]) == nil)
    }

    @Test func sidebarDropDestinationMapsInsertionGaps() {
        // [A, B, C] (count = 3, gaps = 0..3)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 0, sourceIndex: 0, count: 3) == 0)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 1, sourceIndex: 0, count: 3) == 0)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 2, sourceIndex: 0, count: 3) == 1)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 3, sourceIndex: 0, count: 3) == 2)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 0, sourceIndex: 2, count: 3) == 0)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 1, sourceIndex: 2, count: 3) == 1)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 2, sourceIndex: 2, count: 3) == 2)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 3, sourceIndex: 2, count: 3) == 2)
        // Clamping out-of-bounds dropSlot
        #expect(SidebarView.resolvedDropDestination(dropSlot: -3, sourceIndex: 2, count: 3) == 0)
        #expect(SidebarView.resolvedDropDestination(dropSlot: 10, sourceIndex: 0, count: 3) == 2)
    }

    @Test func sidebarNewTabButtonPinsOnlyWhenTabListOverflows() {
        // 1 tab needs 4 + 30 + 4 + 30 + 6 = 74pt
        #expect(!SidebarView.shouldPinNewTabButton(tabCount: 0, availableHeight: 50))
        #expect(!SidebarView.shouldPinNewTabButton(tabCount: 1, availableHeight: 74))
        #expect(SidebarView.shouldPinNewTabButton(tabCount: 1, availableHeight: 73))
        #expect(!SidebarView.shouldPinNewTabButton(tabCount: 1, availableHeight: 400))
        // 10 tabs need 4 + (10*30 + 9*2) + 4 + 30 + 6 = 362pt
        #expect(!SidebarView.shouldPinNewTabButton(tabCount: 10, availableHeight: 362))
        #expect(SidebarView.shouldPinNewTabButton(tabCount: 10, availableHeight: 361))
        // Non-positive height never pins prematurely before layout
        #expect(!SidebarView.shouldPinNewTabButton(tabCount: 20, availableHeight: 0))
    }

    @Test func sidebarClipboardWebURLValidatesHTTPAndHTTPSOnly() {
        #expect(SidebarView.validatedClipboardWebURL("https://example.com/path?q=1")?.absoluteString == "https://example.com/path?q=1")
        #expect(SidebarView.validatedClipboardWebURL("  http://localhost:3000/app\n")?.absoluteString == "http://localhost:3000/app")
        #expect(SidebarView.validatedClipboardWebURL("HTTPS://KESTREL.DEV") != nil)
        #expect(SidebarView.validatedClipboardWebURL("javascript:alert(1)") == nil)
        #expect(SidebarView.validatedClipboardWebURL("file:///etc/passwd") == nil)
        #expect(SidebarView.validatedClipboardWebURL("data:text/html,<h1>x</h1>") == nil)
        #expect(SidebarView.validatedClipboardWebURL("kestrel://start#shields") == nil)
        #expect(SidebarView.validatedClipboardWebURL("not a url") == nil)
        #expect(SidebarView.validatedClipboardWebURL("https://example.com/has space") == nil)
        #expect(SidebarView.validatedClipboardWebURL("https://") == nil)
        #expect(SidebarView.validatedClipboardWebURL("   ") == nil)
        #expect(SidebarView.validatedClipboardWebURL(nil) == nil)
        let oversized = "https://example.com/" + String(repeating: "a", count: 4096)
        #expect(SidebarView.validatedClipboardWebURL(oversized) == nil)
    }

    @Test func sidebarPinnedOverflowCountDetectsClippedTiles() {
        // 3 tiles * 60 + 2 gaps * 5 = 190
        #expect(SidebarView.pinnedOverflowCount(tileWidths: [60, 60, 60], spacing: 5, availableWidth: 190) == 0)
        #expect(SidebarView.pinnedOverflowCount(tileWidths: [60, 60, 60], spacing: 5, availableWidth: 189) == 1)
        #expect(SidebarView.pinnedOverflowCount(tileWidths: [60, 60, 60], spacing: 5, availableWidth: 125) == 1)
        #expect(SidebarView.pinnedOverflowCount(tileWidths: [60, 60, 60], spacing: 5, availableWidth: 124) == 2)
        #expect(SidebarView.pinnedOverflowCount(tileWidths: [60, 60, 60], spacing: 5, availableWidth: 40) == 3)
        #expect(SidebarView.pinnedOverflowCount(tileWidths: [], spacing: 5, availableWidth: 100) == 0)
        #expect(SidebarView.pinnedOverflowCount(tileWidths: [60, 60], spacing: 5, availableWidth: 0) == 0)
    }

    @Test func sidebarTabListTrailingInsetReservesScrollerGutter() {
        // Not overflowing: symmetric padding
        #expect(SidebarView.tabListTrailingInset(compact: false, scrollerStyle: .overlay, isOverflowing: false) == 8)
        #expect(SidebarView.tabListTrailingInset(compact: true, scrollerStyle: .overlay, isOverflowing: false) == 5)
        // Overlay scroller (expands to ~15pt on hover): trailing gutter prevents covering close button
        #expect(SidebarView.tabListTrailingInset(compact: false, scrollerStyle: .overlay, isOverflowing: true) >= 17)
        #expect(SidebarView.tabListTrailingInset(compact: true, scrollerStyle: .overlay, isOverflowing: true) >= 15)
        // Legacy scroller: contentView already reserves scroller width, so avoid double-padding
        #expect(SidebarView.tabListTrailingInset(compact: false, scrollerStyle: .legacy, isOverflowing: true) == 6)
        #expect(SidebarView.tabListTrailingInset(compact: true, scrollerStyle: .legacy, isOverflowing: true) == 4)
    }

    @MainActor
    @Test func tabListDropContainerMapsFlippedCoordinatesOverUnflippedStackView() {
        let container = TabListDropContainerView(frame: NSRect(x: 0, y: 0, width: 220, height: 200))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.attach(tabsStack: stack)
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        var rows: [NSView] = []
        for _ in 0..<3 {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            row.heightAnchor.constraint(equalToConstant: 30).isActive = true
            rows.append(row)
        }
        container.layoutSubtreeIfNeeded()

        // Sanity: NSStackView is unflipped, TabListDropContainerView is flipped.
        #expect(!stack.isFlipped)
        #expect(container.isFlipped)

        let frames = container.rowFramesInSelf()
        #expect(frames.count == 3)
        // Row 0 MUST sit above Row 1 above Row 2 in container's flipped (top-down) coords.
        #expect(frames[0].minY < frames[1].minY)
        #expect(frames[1].minY < frames[2].minY)

        // Pure helper + live container agree on top, middle, and bottom drop slots.
        #expect(container.computeDropSlot(pointInSelf: NSPoint(x: 10, y: frames[0].minY + 2)) == 0)
        #expect(container.computeDropSlot(pointInSelf: NSPoint(x: 10, y: frames[1].minY + 2)) == 1)
        #expect(container.computeDropSlot(pointInSelf: NSPoint(x: 10, y: frames[2].minY + 2)) == 2)
        #expect(container.computeDropSlot(pointInSelf: NSPoint(x: 10, y: frames[2].maxY + 10)) == 3)

        // Drop indicator Y increases monotonically from slot 0 -> 1 -> 2 -> 3.
        container.showIndicator(atDropSlot: 0)
        let y0 = container.dropIndicator.frame.minY
        #expect(!container.dropIndicator.isHidden)
        #expect(container.dropIndicator.frame.height == 2)
        container.showIndicator(atDropSlot: 1)
        let y1 = container.dropIndicator.frame.minY
        container.showIndicator(atDropSlot: 2)
        let y2 = container.dropIndicator.frame.minY
        container.showIndicator(atDropSlot: 3)
        let y3 = container.dropIndicator.frame.minY
        #expect(y0 < y1 && y1 < y2 && y2 < y3)
        // Slot 0 sits at top edge of row 0; slot 3 sits below bottom edge of row 2.
        #expect(abs(y0 - (frames[0].minY - 2)) <= 1)
        #expect(abs(y3 - frames[2].maxY) <= 1)

        // Z-order guard keeps dropIndicator on top without crashing on repeated calls.
        container.bringDropIndicatorToFront()
        #expect(container.subviews.last === container.dropIndicator)
    }

    @Test func updateCheckerComparesSemanticVersions() {
        #expect(UpdateChecker.compareVersions("0.1.0", "0.2.0") == .orderedAscending)
        #expect(UpdateChecker.compareVersions("0.2.0", "0.1.0") == .orderedDescending)
        #expect(UpdateChecker.compareVersions("0.10.0", "0.2.0") == .orderedDescending)
        #expect(UpdateChecker.compareVersions("0.2.0", "0.10.0") == .orderedAscending)
        #expect(UpdateChecker.compareVersions("1.0", "1.0.0") == .orderedSame)
        #expect(UpdateChecker.compareVersions("1.0.0", "1.0") == .orderedSame)
        #expect(UpdateChecker.compareVersions("v0.2.0", "0.2.0") == .orderedSame)
        #expect(UpdateChecker.compareVersions("V0.1.0", "v0.2.0") == .orderedAscending)
        #expect(UpdateChecker.compareVersions("v0.10.0", "v0.2.0") == .orderedDescending)
        #expect(UpdateChecker.compareVersions(" 1.2.3 ", "1.2.3") == .orderedSame)
    }

    @Test func updateCheckerParsesSparkleAppcastAndRejectsUnsafeURLs() {
        let validXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <channel>
            <title>Kestrel Updates</title>
            <link>https://updates.kestrel.local/appcast.xml</link>
            <item>
              <title>Kestrel 0.2.0</title>
              <sparkle:version>2</sparkle:version>
              <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>15.4</sparkle:minimumSystemVersion>
              <enclosure
                url="https://github.com/kestrel-browser/kestrel/releases/download/v0.2.0/Kestrel-0.2.0-arm64.zip"
                sparkle:edSignature="SIG"
                length="12345"
                type="application/octet-stream" />
            </item>
            <item>
              <title>Kestrel 0.10.0</title>
              <sparkle:version>10</sparkle:version>
              <sparkle:shortVersionString>0.10.0</sparkle:shortVersionString>
              <enclosure
                url="https://github.com/kestrel-browser/kestrel/releases/download/v0.10.0/Kestrel-0.10.0-arm64.zip"
                type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """.utf8)

        let release = UpdateChecker.parseLatestRelease(from: validXML)
        #expect(release != nil)
        #expect(release?.shortVersion == "0.10.0")
        #expect(release?.build == "10")
        #expect(release?.downloadURL.absoluteString == "https://github.com/kestrel-browser/kestrel/releases/download/v0.10.0/Kestrel-0.10.0-arm64.zip")

        // Rejects http:// enclosure URL.
        let httpXML = Data("""
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <sparkle:version>2</sparkle:version>
              <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
              <enclosure url="http://example.com/Kestrel-0.2.0.zip" />
            </item>
          </channel>
        </rss>
        """.utf8)
        #expect(UpdateChecker.parseLatestRelease(from: httpXML) == nil)

        // Rejects javascript: enclosure URL.
        let jsXML = Data("""
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
              <enclosure url="javascript:alert(1)" />
            </item>
          </channel>
        </rss>
        """.utf8)
        #expect(UpdateChecker.parseLatestRelease(from: jsXML) == nil)

        // Rejects userinfo@ HTTPS URL.
        let userinfoXML = Data("""
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
              <enclosure url="https://user:pass@example.com/Kestrel-0.2.0.zip" />
            </item>
          </channel>
        </rss>
        """.utf8)
        #expect(UpdateChecker.parseLatestRelease(from: userinfoXML) == nil)

        // Malformed XML returns nil.
        let malformedXML = Data("<rss><channel><item><sparkle:shortVersionString>0.2.0".utf8)
        #expect(UpdateChecker.parseLatestRelease(from: malformedXML) == nil)

        // Empty data returns nil.
        #expect(UpdateChecker.parseLatestRelease(from: Data()) == nil)

        // Oversized payload returns nil.
        let oversized = Data(count: UpdateChecker.maxAppcastBytes + 1)
        #expect(UpdateChecker.parseLatestRelease(from: oversized) == nil)
    }

    @Test func updateCheckerVerifiesEd25519SignatureAndUsesGitHubFeed() throws {
        #expect(UpdateChecker.defaultAppcastURLString.contains("github.com/suryanshp1/Kestrel/releases"))
        let url = try #require(URL(string: "https://github.com/suryanshp1/Kestrel/releases/download/v0.2.0/Kestrel-0.2.0-arm64.dmg"))
        let release = UpdateRelease(shortVersion: "0.2.0", build: "2", downloadURL: url)
        let priv = Curve25519.Signing.PrivateKey()
        let sig = try priv.signature(for: release.canonicalManifestPayload).base64EncodedString()
        let pub = priv.publicKey.rawRepresentation.base64EncodedString()

        #expect(UpdateChecker.verifyEd25519Signature(message: release.canonicalManifestPayload, signatureBase64: sig, publicKeyBase64: pub))
        #expect(!UpdateChecker.verifyEd25519Signature(message: Data("tampered".utf8), signatureBase64: sig, publicKeyBase64: pub))
        #expect(!UpdateChecker.verifyEd25519Signature(message: release.canonicalManifestPayload, signatureBase64: "not-base64", publicKeyBase64: pub))
    }

    @Test func agentEngineDeniesCrossSpaceTabTargeting() {
        let spaceA = UUID()
        let spaceB = UUID()
        let tabA = BrowserTabModel(id: UUID(), spaceID: spaceA, title: "A", urlString: "https://example.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: nil, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        let tabB = BrowserTabModel(id: UUID(), spaceID: spaceB, title: "B", urlString: "https://secret.example", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: nil, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        let tabs = [tabA, tabB]

        let ok = AgentEngine.resolveSpaceScopedTabID(rawTabID: tabA.id.uuidString, tabs: tabs, activeSpaceID: spaceA, activeTabID: tabA.id)
        #expect(ok == .success(tabA.id))

        let fallback = AgentEngine.resolveSpaceScopedTabID(rawTabID: nil, tabs: tabs, activeSpaceID: spaceA, activeTabID: tabA.id)
        #expect(fallback == .success(tabA.id))

        let cross = AgentEngine.resolveSpaceScopedTabID(rawTabID: tabB.id.uuidString, tabs: tabs, activeSpaceID: spaceA, activeTabID: tabA.id)
        if case .failure(let err) = cross {
            #expect(err.isCrossSpace)
        } else {
            Issue.record("Expected cross-Space tab access to fail closed")
        }

        let bad = AgentEngine.resolveSpaceScopedTabID(rawTabID: "not-a-uuid", tabs: tabs, activeSpaceID: spaceA, activeTabID: tabA.id)
        if case .failure(let err) = bad {
            #expect(!err.isCrossSpace)
        } else {
            Issue.record("Expected malformed UUID to fail")
        }
    }

    @Test func infoPlistAndEntitlementsDeclareWebRTCMediaKeys() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistData = try Data(contentsOf: repoRoot.appendingPathComponent("Resources/Info.plist"))
        let plist = try #require(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        #expect((plist["NSCameraUsageDescription"] as? String)?.isEmpty == false)
        #expect((plist["NSMicrophoneUsageDescription"] as? String)?.isEmpty == false)

        let entData = try Data(contentsOf: repoRoot.appendingPathComponent("Resources/Kestrel.entitlements"))
        let ent = try #require(PropertyListSerialization.propertyList(from: entData, format: nil) as? [String: Any])
        #expect(ent["com.apple.security.device.camera"] as? Bool == true)
        #expect(ent["com.apple.security.device.audio-input"] as? Bool == true)
    }

    @Test func keychainSummaryOmitsPasswordAndNormalizesHTTPS() {
        let summary = KeychainAutofill.StoredCredentialSummary(origin: "https://example.com", username: "alice@example.com")
        let dict = summary.toPayloadDictionary()
        #expect(dict["origin"] == "https://example.com")
        #expect(dict["username"] == "alice@example.com")
        #expect(dict["password"] == nil)
        #expect(KeychainAutofill.normalizeOrigin("http://example.com") == "")
        #expect(KeychainAutofill.normalizeOrigin("https://example.com:8443/login") == "https://example.com:8443")
    }

    @Test func socialMediaCompatPoliciesAndContactSchemes() {
        #expect(SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "https://web.whatsapp.com/"))
        #expect(SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "https://discord.com/channels/@me"))
        #expect(SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "https://acme.slack.com/client/T1"))
        #expect(SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "https://web.telegram.org/k/"))
        #expect(SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "https://www.twitch.tv/directory"))
        #expect(SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "https://music.youtube.com/"))
        #expect(!SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "https://news.example.com/article"))
        #expect(!SocialMediaCompat.shouldAvoidTimerThrottle(urlString: "kestrel://start"))

        #expect(SocialMediaCompat.isAllowedExternalContactScheme("mailto"))
        #expect(SocialMediaCompat.isAllowedExternalContactScheme("TEL"))
        #expect(SocialMediaCompat.isAllowedExternalContactScheme("sms"))
        #expect(!SocialMediaCompat.isAllowedExternalContactScheme("javascript"))
        #expect(!SocialMediaCompat.isAllowedExternalContactScheme("file"))
        #expect(!SocialMediaCompat.isAllowedExternalContactScheme("https"))

        #expect(SocialMediaCompat.shouldOpenExternalContactLink(scheme: "mailto", isUserLinkActivation: true, isAgentOwned: false, isLockdown: false))
        #expect(!SocialMediaCompat.shouldOpenExternalContactLink(scheme: "mailto", isUserLinkActivation: true, isAgentOwned: true, isLockdown: false))
        #expect(!SocialMediaCompat.shouldOpenExternalContactLink(scheme: "tel", isUserLinkActivation: true, isAgentOwned: false, isLockdown: true))
        #expect(!SocialMediaCompat.shouldOpenExternalContactLink(scheme: "sms", isUserLinkActivation: false, isAgentOwned: false, isLockdown: false))
    }

    @Test func fixedWindowRateLimiterCapsAndResets() {
        var limiter = FixedWindowRateLimiter(windowSeconds: 1.0, maxPerWindow: 5)
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(limiter.allow(cost: 3, now: t0) == 3)
        #expect(limiter.allow(cost: 4, now: t0.addingTimeInterval(0.2)) == 2)
        #expect(limiter.allow(cost: 1, now: t0.addingTimeInterval(0.5)) == 0)
        #expect(limiter.allow(cost: 4, now: t0.addingTimeInterval(1.1)) == 4)
    }

    @Test func socialSPAScriptsBatchNetworkLimitConsoleAndHandleShadowFS() {
        let netJS = KestrelWebScripts.networkCaptureJS
        #expect(netJS.contains("networkEventBatch"))
        #expect(netJS.contains("videoplayback"))
        #expect(netJS.contains("mp4"))
        #expect(netJS.contains("MAX_QUEUE"))
        #expect(netJS.contains("MAX_BATCH"))
        #expect(netJS.contains("pagehide"))

        let conJS = KestrelWebScripts.consoleCaptureJS
        #expect(conJS.contains("MAX_PER_WINDOW"))
        #expect(conJS.contains("[Circular]"))
        #expect(conJS.contains("[Node "))

        let fsJS = KestrelWebScripts.elementFullscreenBridgeJS
        #expect(fsJS.contains("getRootNode().host"))
        #expect(fsJS.contains("popstate"))
        #expect(fsJS.contains("hashchange"))
        #expect(fsJS.contains("pushState"))
        #expect(fsJS.contains("replaceState"))
        #expect(fsJS.contains("!fsElement.isConnected"))
    }
}
