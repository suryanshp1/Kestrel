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
}
