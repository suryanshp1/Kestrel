import AppKit
import Foundation
import Testing
import WebKit
@testable import KestrelApp

@Suite("Downloads & Theme")
struct DownloadsAndThemeTests {
    @Test func normalizeHexValidatesStrictly() {
        #expect(KestrelTheme.normalizeHex("#1f4b43") == "#1F4B43")
        #expect(KestrelTheme.normalizeHex("2352a0") == "#2352A0")
        #expect(KestrelTheme.normalizeHex("  #a13d2d  ") == "#A13D2D")
        #expect(KestrelTheme.normalizeHex("#123") == nil)
        #expect(KestrelTheme.normalizeHex("#ZZZZZZ") == nil)
        #expect(KestrelTheme.normalizeHex("#1F4B43;color:red") == nil)
        #expect(KestrelTheme.normalizeHex("") == nil)
    }

    @Test func derivePaletteUsesPresetAndAdjustsExtremeCustomColors() {
        let preset = KestrelTheme.derivePalette(from: "#1f4b43")
        #expect(preset.lightHex == "#1F4B43")
        #expect(preset.darkHex == "#68B0A1")

        // Very dark custom color gets lifted for dark-mode readability.
        let veryDark = KestrelTheme.derivePalette(from: "#08080A")
        let darkRGB = KestrelTheme.rgb(from: veryDark.darkHex)!
        let darkLum = 0.2126 * darkRGB.r + 0.7152 * darkRGB.g + 0.0722 * darkRGB.b
        #expect(darkLum > 0.45)

        // Very bright custom color gets darkened for light-mode contrast.
        let veryBright = KestrelTheme.derivePalette(from: "#FFFF00")
        let lightRGB = KestrelTheme.rgb(from: veryBright.lightHex)!
        let lightLum = 0.2126 * lightRGB.r + 0.7152 * lightRGB.g + 0.0722 * lightRGB.b
        #expect(lightLum < 0.65)
    }

    @Test @MainActor func themeApplyUpdatesStateWithoutPersistingInPrivateStore() {
        let prevHex = KestrelTheme.currentAccentHex
        let prevAppearance = KestrelTheme.currentAppearance
        defer {
            KestrelTheme.apply(accentHex: prevHex, appearance: prevAppearance, persist: false, postNotification: false)
        }

        let store = BrowserStore(isPrivate: true)
        store.setTheme(accentHex: "#2352A0", appearance: .dark)
        #expect(store.themeAccentHex == "#2352A0")
        #expect(store.themeAppearance == .dark)
        #expect(KestrelTheme.currentAccentHex == "#2352A0")
        #expect(KestrelTheme.currentAppearance == .dark)
    }

    @Test @MainActor func sanitizeFilenamePreventsTraversalAndForbiddenChars() {
        #expect(DownloadManager.sanitizeFilename("../../etc/passwd") == "passwd")
        #expect(DownloadManager.sanitizeFilename("report:2026\\q4.pdf") == "report_2026_q4.pdf")
        #expect(DownloadManager.sanitizeFilename("") == "download")
        #expect(DownloadManager.sanitizeFilename("..") == "download")
        #expect(DownloadManager.sanitizeFilename(".") == "download")

        let longName = String(repeating: "a", count: 240) + ".tar.gz"
        let sanitized = DownloadManager.sanitizeFilename(longName)
        #expect(sanitized.count <= 200)
        #expect(sanitized.hasSuffix(".gz"))
    }

    @Test @MainActor func uniqueDestinationURLDeduplicatesCollisions() {
        let dir = URL(fileURLWithPath: "/tmp/kestrel-dl-test", isDirectory: true)
        let taken: Set<String> = [
            dir.appendingPathComponent("archive.zip").path,
            dir.appendingPathComponent("archive-1.zip").path,
            dir.appendingPathComponent("README").path,
        ]
        let zipDest = DownloadManager.uniqueDestinationURL(
            directory: dir,
            suggestedFilename: "archive.zip",
            exists: { taken.contains($0) }
        )
        #expect(zipDest.lastPathComponent == "archive-2.zip")

        let noExtDest = DownloadManager.uniqueDestinationURL(
            directory: dir,
            suggestedFilename: "README",
            exists: { taken.contains($0) }
        )
        #expect(noExtDest.lastPathComponent == "README-1")
    }

    @Test @MainActor func downloadItemProgressAndTitleMapping() {
        let item = DownloadItem(
            id: UUID(),
            filename: "installer.dmg",
            sourceURL: "https://example.com/installer.dmg",
            destinationPath: "/tmp/nonexistent-installer.dmg",
            mimeType: "application/x-apple-diskimage",
            receivedBytes: 512,
            totalBytes: 1024,
            status: .inProgress,
            startedAt: Date(),
            finishedAt: nil,
            errorMessage: nil
        )
        #expect(item.progressFraction == 0.5)
        #expect(item.statusLabel == "50%")
        #expect(!item.fileExists)
        let payload = item.toPayloadDictionary()
        #expect(payload["filename"] as? String == "installer.dmg")
        #expect(payload["status"] as? String == "in_progress")
        #expect(BrowserStore.friendlyDashboardTitle(for: "kestrel://start#downloads") == "Downloads")
    }

    @Test @MainActor func downloadImageMenuItemMatchingAndZoomCoordinates() {
        let idItem = NSMenuItem(title: "Save", action: nil, keyEquivalent: "")
        idItem.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierDownloadImage")
        #expect(KestrelWebView.isDownloadImageMenuItem(idItem))

        let titleItem = NSMenuItem(title: "Download Image", action: nil, keyEquivalent: "")
        #expect(KestrelWebView.isDownloadImageMenuItem(titleItem))

        let otherItem = NSMenuItem(title: "Open Image in New Window", action: nil, keyEquivalent: "")
        #expect(!KestrelWebView.isDownloadImageMenuItem(otherItem))

        let linkedItem = NSMenuItem(title: "Download Linked File", action: nil, keyEquivalent: "")
        #expect(!KestrelWebView.isDownloadImageMenuItem(linkedItem))

        let zoomed = KestrelWebView.cssViewportPoint(
            viewPoint: NSPoint(x: 250, y: 125),
            boundsHeight: 600,
            isFlipped: true,
            pageZoom: 1.25
        )
        #expect(zoomed.x == 200)
        #expect(zoomed.y == 100)

        let unflipped = KestrelWebView.cssViewportPoint(
            viewPoint: NSPoint(x: 100, y: 150),
            boundsHeight: 500,
            isFlipped: false,
            pageZoom: 1.0
        )
        #expect(unflipped.x == 100)
        #expect(unflipped.y == 350)
    }

    @Test @MainActor func sanitizeSourceURLAndInitialFilenameHandleDataAndBlob() {
        let pngDataURL = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
        #expect(DownloadManager.sanitizeSourceURL(pngDataURL) == "data:image/png")
        #expect(DownloadManager.initialFilename(for: pngDataURL) == "download")

        let blobURL = "blob:https://example.com/12345678-1234-1234-1234-1234567890ab"
        #expect(DownloadManager.sanitizeSourceURL(blobURL) == blobURL)
        #expect(DownloadManager.initialFilename(for: blobURL) == "download")

        let httpsURL = "https://example.com/assets/admit-card.jpg"
        #expect(DownloadManager.sanitizeSourceURL(httpsURL) == httpsURL)
        #expect(DownloadManager.initialFilename(for: httpsURL) == "admit-card.jpg")
    }

    @Test @MainActor func validateImageDownloadURLGuardsSchemesAndBypasses() {
        #expect(DownloadManager.validateImageDownloadURL("https://example.com/photo.jpg").allowed)
        #expect(DownloadManager.validateImageDownloadURL("http://localhost:8080/a.png").allowed)
        #expect(DownloadManager.validateImageDownloadURL("blob:https://example.com/uuid-1").allowed)
        #expect(DownloadManager.validateImageDownloadURL("data:image/png;base64,iVBORw0KGgo=").allowed)

        #expect(!DownloadManager.validateImageDownloadURL("").allowed)
        #expect(!DownloadManager.validateImageDownloadURL("file:///etc/passwd").allowed)
        #expect(!DownloadManager.validateImageDownloadURL("javascript:alert(1)").allowed)
        #expect(!DownloadManager.validateImageDownloadURL("data:text/html,<script>alert(1)</script>").allowed)
        #expect(!DownloadManager.validateImageDownloadURL("https://user:pass@evil.example/img.png").allowed)
        #expect(!DownloadManager.validateImageDownloadURL("https://example.com/img.png\r\nX-Injected:1").allowed)
    }

    @Test @MainActor func resolveImageDownloadCandidateHandlesCSPSandboxImageDocuments() {
        let driveURL = URL(string: "https://drive.usercontent.google.com/download?id=abc123&export=view")!

        // 1. JS succeeded -> prefer resolved JS URL over main-frame fallback.
        let fromJS = TabWebViewHost.resolveImageDownloadCandidate(
            jsResult: "https://cdn.example.com/photo.webp",
            jsError: nil,
            mainFrameURL: driveURL,
            mainFrameMIMEType: "text/html",
            pageURL: driveURL
        )
        #expect(fromJS.url == "https://cdn.example.com/photo.webp")
        #expect(fromJS.errorDetail == nil)

        // 2. CSP: sandbox blocked JS on standalone image/* response -> fall back to pageURL.
        let sandboxFallback = TabWebViewHost.resolveImageDownloadCandidate(
            jsResult: nil,
            jsError: "Cannot execute JavaScript in this document",
            mainFrameURL: driveURL,
            mainFrameMIMEType: "image/jpeg",
            pageURL: driveURL
        )
        #expect(sandboxFallback.url == driveURL.absoluteString)
        #expect(sandboxFallback.errorDetail == nil)

        // 3. Stale MIME type for a different URL must NOT be used.
        let otherURL = URL(string: "https://example.com/page.html")!
        let staleMIME = TabWebViewHost.resolveImageDownloadCandidate(
            jsResult: nil,
            jsError: "Cannot execute JavaScript in this document",
            mainFrameURL: driveURL,
            mainFrameMIMEType: "image/jpeg",
            pageURL: otherURL
        )
        #expect(staleMIME.url.isEmpty)
        #expect(staleMIME.errorDetail == "Cannot execute JavaScript in this document")

        // 4. Non-image document with JS error surfaces the JS error cleanly.
        let htmlError = TabWebViewHost.resolveImageDownloadCandidate(
            jsResult: "",
            jsError: "Cannot execute JavaScript in this document",
            mainFrameURL: otherURL,
            mainFrameMIMEType: "text/html",
            pageURL: otherURL
        )
        #expect(htmlError.url.isEmpty)
        #expect(htmlError.errorDetail == "Cannot execute JavaScript in this document")
    }

    @Test @MainActor func imageDownloadRequestAddsRefererOnlyForHTTP() {
        let httpImg = URL(string: "https://cdn.example.com/img.jpg")!
        let httpPage = URL(string: "https://portal.example.com/admit-card")!
        let req = TabWebViewHost.makeImageDownloadRequest(for: httpImg, pageURL: httpPage)
        #expect(req.value(forHTTPHeaderField: "Referer") == httpPage.absoluteString)

        let dataImg = URL(string: "data:image/png;base64,iVBORw0KGgo=")!
        let dataReq = TabWebViewHost.makeImageDownloadRequest(for: dataImg, pageURL: httpPage)
        #expect(dataReq.value(forHTTPHeaderField: "Referer") == nil)
    }

    @Test @MainActor func imageURLAtPointJSResolvesImgOverlayAndBackground() async throws {
        let wv = KestrelWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let html = #"""
        <!doctype html>
        <body style="margin:0">
          <div style="position:relative;width:100px;height:100px">
            <img src="https://example.com/under-overlay.png" style="width:100px;height:100px;display:block">
            <div style="position:absolute;inset:0;background:transparent"></div>
          </div>
          <div style="width:100px;height:100px;background-image:url('https://example.com/bg.webp')"></div>
        </body>
        """#
        wv.loadHTMLString(html, baseURL: URL(string: "https://example.com/"))
        var ready = false
        for _ in 0..<60 {
            if let ok = try? await wv.evaluateJavaScript("Boolean(document.body && document.images.length > 0)") as? Bool, ok {
                ready = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(ready)

        let overlayRes = try await wv.evaluateJavaScript(KestrelWebScripts.imageURLAtPointJS(x: 50, y: 50)) as? String
        #expect(overlayRes == "https://example.com/under-overlay.png")

        let bgRes = try await wv.evaluateJavaScript(KestrelWebScripts.imageURLAtPointJS(x: 50, y: 150)) as? String
        #expect(bgRes == "https://example.com/bg.webp")
    }

    @Test @MainActor func downloadManagerEndToEndSavesDataImageViaWKDownload() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-img-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dm = DownloadManager(isPrivate: true)
        let prevAsk = dm.askBeforeDownload
        let prevDir = UserDefaults.standard.string(forKey: DownloadManager.downloadDirKey)
        dm.askBeforeDownload = false
        dm.setDownloadDirectory(tmpDir)
        defer {
            dm.askBeforeDownload = prevAsk
            if let prevDir {
                UserDefaults.standard.set(prevDir, forKey: DownloadManager.downloadDirKey)
            } else {
                UserDefaults.standard.removeObject(forKey: DownloadManager.downloadDirKey)
            }
        }

        let pngDataURL = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        wv.loadHTMLString("<img src=\"\(pngDataURL)\">", baseURL: nil)
        var ready = false
        for _ in 0..<60 {
            if let ok = try? await wv.evaluateJavaScript("Boolean(document.images.length > 0)") as? Bool, ok {
                ready = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(ready)

        let req = URLRequest(url: URL(string: pngDataURL)!)
        wv.startDownload(using: req) { download in
            dm.attach(download, suggestedSourceURL: DownloadManager.sanitizeSourceURL(pngDataURL))
        }

        var completed: DownloadItem?
        for _ in 0..<40 {
            if let item = dm.items.first, item.status == .completed {
                completed = item
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let finished = try #require(completed)
        #expect(finished.sourceURL == "data:image/png")
        #expect(finished.fileExists)
        #expect(finished.receivedBytes == 68)
        let written = try Data(contentsOf: finished.destinationURL)
        #expect(written.count == 68)
    }
}
