import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

private final class FaviconRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let pageURL: String
    let shieldEnabled: Bool
    private let lock = NSLock()
    private var hops = 0

    init(pageURL: String, shieldEnabled: Bool) {
        self.pageURL = pageURL
        self.shieldEnabled = shieldEnabled
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url else {
            completionHandler(nil)
            return
        }
        lock.lock()
        let currentHops = hops
        hops += 1
        lock.unlock()
        guard FaviconService.isAllowedRedirect(
            url: nextURL,
            pageURL: pageURL,
            shieldEnabled: shieldEnabled,
            hops: currentHops
        ) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Privacy-first favicon fetcher and bounded cache.
/// - Zero third-party proxy calls (fetches directly from page origin with ephemeral, cookie-less session).
/// - Validates every HTTP redirect hop (max 3) against URL Guard and Shield rules.
/// - Stream-enforces byte caps and rejects SVG/oversized dimensions; decodes raster icons via ImageIO to 32x32 PNG.
/// - Private windows keep icons strictly in memory (zero disk reads, writes, or deletes).
@MainActor
final class FaviconService {
    nonisolated static let maxDownloadBytes = 128 * 1024
    nonisolated static let maxMemoryEntries = 100
    nonisolated static let maxDiskEntries = 500
    nonisolated static let maxRedirects = 3
    nonisolated static let maxSourceDimension = 4096
    nonisolated static let targetPixels = 32
    nonisolated static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    let isPrivate: Bool
    let cacheDirectory: URL
    private let memoryCache = NSCache<NSString, NSImage>()
    private var missingDiskHosts: Set<String> = []
    private var missingDiskOrder: [String] = []
    private var inFlightHosts: Set<String> = []
    private let session: URLSession
    private let ioQueue = DispatchQueue(label: "dev.kestrel.favicons", qos: .utility)

    nonisolated static func resolveDiskCacheDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment["KESTREL_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw, isDirectory: true)
                .appendingPathComponent("favicons", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let bundle = Bundle.main.bundleIdentifier ?? "dev.kestrel.browser"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("favicons", isDirectory: true)
    }

    nonisolated static var diskCacheDirectory: URL {
        resolveDiskCacheDirectory()
    }

    init(isPrivate: Bool, cacheDirectory: URL? = nil) {
        self.isPrivate = isPrivate
        self.cacheDirectory = cacheDirectory ?? Self.diskCacheDirectory
        self.memoryCache.countLimit = Self.maxMemoryEntries
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 4.0
        cfg.timeoutIntervalForResource = 6.0
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        session.invalidateAndCancel()
    }

    nonisolated static func cacheFilename(forHost host: String) -> String {
        let normalized = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".png"
    }

    nonisolated static func isAllowedRedirect(
        url: URL,
        pageURL: String,
        shieldEnabled: Bool,
        hops: Int
    ) -> Bool {
        guard hops >= 0, hops < maxRedirects else { return false }
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return false
        }
        guard KestrelCoreBridge.validateURL(url.absoluteString, profile: "human").allowed else {
            return false
        }
        if shieldEnabled {
            let check = KestrelCoreBridge.checkShieldURL(
                url: url.absoluteString,
                sourceURL: pageURL,
                type: "image"
            )
            if check.blocked { return false }
        }
        return true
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
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               w <= 0 || w > maxSourceDimension {
                return nil
            }
            if let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
               h <= 0 || h > maxSourceDimension {
                return nil
            }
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

    nonisolated static func hostCandidates(for host: String) -> [String] {
        let normalized = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.count <= 253 else { return [] }
        let alt = normalized.hasPrefix("www.") ? String(normalized.dropFirst(4)) : "www.\(normalized)"
        return alt.isEmpty || alt == normalized ? [normalized] : [normalized, alt]
    }

    nonisolated private static func isValidPNGData(_ data: Data) -> Bool {
        guard data.count >= pngSignature.count, data.count <= maxDownloadBytes else { return false }
        return data.prefix(pngSignature.count).elementsEqual(pngSignature)
    }

    /// Returns a strictly validated `data:image/png;base64,...` URL from local cache only
    /// (zero outbound requests; private windows never touch disk).
    func cachedIconDataURL(forHost host: String) -> String? {
        for candidate in Self.hostCandidates(for: host) {
            if !isPrivate, !missingDiskHosts.contains(candidate) {
                let path = cacheDirectory.appendingPathComponent(Self.cacheFilename(forHost: candidate))
                if let data = try? Data(contentsOf: path), Self.isValidPNGData(data) {
                    return "data:image/png;base64," + data.base64EncodedString()
                }
                recordMissingDiskHost(candidate)
            }
            if let img = memoryCache.object(forKey: candidate as NSString),
               let tiff = img.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]),
               Self.isValidPNGData(png) {
                return "data:image/png;base64," + png.base64EncodedString()
            }
        }
        return nil
    }

    func cachedIcon(forHost host: String) -> NSImage? {
        let h = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        if let mem = memoryCache.object(forKey: h as NSString) {
            return mem
        }
        guard !isPrivate, !missingDiskHosts.contains(h) else { return nil }
        let path = cacheDirectory.appendingPathComponent(Self.cacheFilename(forHost: h))
        guard let data = try? Data(contentsOf: path),
              let img = NSImage(data: data) else {
            recordMissingDiskHost(h)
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
        let sourceURL = pageURL.isEmpty ? "https://\(h)/" : pageURL
        guard Self.isAllowedRedirect(
            url: iconURL,
            pageURL: sourceURL,
            shieldEnabled: shieldEnabled,
            hops: 0
        ) else { return nil }
        guard !inFlightHosts.contains(h) else { return nil }
        inFlightHosts.insert(h)
        defer { inFlightHosts.remove(h) }

        do {
            var req = URLRequest(url: iconURL)
            req.setValue("image/png,image/x-icon,image/jpeg,image/webp,*/*;q=0.5", forHTTPHeaderField: "Accept")
            let redirectGuard = FaviconRedirectGuard(pageURL: sourceURL, shieldEnabled: shieldEnabled)
            let (bytes, resp) = try await session.bytes(for: req, delegate: redirectGuard)
            guard let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  http.expectedContentLength <= Int64(Self.maxDownloadBytes) else {
                bytes.task.cancel()
                return nil
            }
            let mime = (http.mimeType ?? "").lowercased()
            if (!mime.isEmpty && !mime.hasPrefix("image/") && mime != "application/octet-stream")
                || mime.contains("svg") {
                bytes.task.cancel()
                return nil
            }
            var buffer = Data()
            if http.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Self.maxDownloadBytes, Int(http.expectedContentLength)))
            }
            for try await byte in bytes {
                if buffer.count >= Self.maxDownloadBytes {
                    bytes.task.cancel()
                    return nil
                }
                buffer.append(byte)
            }
            guard !buffer.isEmpty else { return nil }
            let rawData = buffer
            let pngData = await Task.detached(priority: .utility) {
                Self.transcodeToPNG32(data: rawData)
            }.value
            guard let pngData, let img = NSImage(data: pngData) else { return nil }
            img.size = NSSize(width: 14, height: 14)
            memoryCache.setObject(img, forKey: h as NSString)
            removeMissingDiskHost(h)
            if !isPrivate {
                let filename = Self.cacheFilename(forHost: h)
                let dir = cacheDirectory
                ioQueue.async {
                    Self.writeToDiskAndPrune(pngData: pngData, filename: filename, directory: dir)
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
        missingDiskOrder.removeAll()
        guard !isPrivate else { return }
        let dir = cacheDirectory
        ioQueue.async {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func recordMissingDiskHost(_ host: String) {
        guard !missingDiskHosts.contains(host) else { return }
        if missingDiskHosts.count >= Self.maxDiskEntries, let evicted = missingDiskOrder.first {
            missingDiskOrder.removeFirst()
            missingDiskHosts.remove(evicted)
        }
        missingDiskHosts.insert(host)
        missingDiskOrder.append(host)
    }

    private func removeMissingDiskHost(_ host: String) {
        guard missingDiskHosts.remove(host) != nil else { return }
        missingDiskOrder.removeAll { $0 == host }
    }

    nonisolated private static func writeToDiskAndPrune(pngData: Data, filename: String, directory dir: URL) {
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
