import Foundation
import Testing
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
}
