import AppKit
import Foundation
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
}
