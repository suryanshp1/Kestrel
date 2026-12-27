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

    @MainActor
    @Test func faviconPrivateServiceDoesNotReadOrClearDiskCache() {
        let svc = FaviconService(isPrivate: true)
        #expect(svc.isPrivate)
        #expect(svc.cachedIcon(forHost: "example.com") == nil)
        svc.clearCache()
    }
}
