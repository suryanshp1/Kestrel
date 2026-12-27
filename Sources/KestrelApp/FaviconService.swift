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
    private var missingDiskHosts: Set<String> = []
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
              typeID != UTType.svg.identifier,
              !typeID.lowercased().contains("svg") else {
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
        let h = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        if let mem = memoryCache.object(forKey: h as NSString) {
            return mem
        }
        guard !isPrivate, !missingDiskHosts.contains(h) else { return nil }
        let path = Self.diskCacheDirectory.appendingPathComponent(Self.cacheFilename(forHost: h))
        guard let data = try? Data(contentsOf: path),
              let img = NSImage(data: data) else {
            missingDiskHosts.insert(h)
            return nil
        }
        img.size = NSSize(width: 14, height: 14)
        memoryCache.setObject(img, forKey: h as NSString)
        return img
    }

    func fetchAndCache(iconURL: URL, pageHost: String, pageURL: String = "", shieldEnabled: Bool) async -> NSImage? {
        let h = pageHost.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        if let existing = cachedIcon(forHost: h) { return existing }
        guard let scheme = iconURL.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        let guardRes = KestrelCoreBridge.validateURL(iconURL.absoluteString, profile: "human")
        guard guardRes.allowed else { return nil }
        if shieldEnabled {
            let sourceURL = pageURL.isEmpty ? "https://\(h)/" : pageURL
            let check = KestrelCoreBridge.checkShieldURL(url: iconURL.absoluteString, sourceURL: sourceURL, type: "image")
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
                  http.expectedContentLength <= Int64(Self.maxDownloadBytes),
                  data.count <= Self.maxDownloadBytes else { return nil }
            let mime = (http.mimeType ?? "").lowercased()
            if !mime.isEmpty && !mime.hasPrefix("image/") && mime != "application/octet-stream" {
                return nil
            }
            if mime.contains("svg") {
                return nil
            }
            let pngData = await Task.detached(priority: .utility) {
                Self.transcodeToPNG32(data: data)
            }.value
            guard let pngData, let img = NSImage(data: pngData) else { return nil }
            img.size = NSSize(width: 14, height: 14)
            memoryCache.setObject(img, forKey: h as NSString)
            missingDiskHosts.remove(h)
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
        missingDiskHosts.removeAll()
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
