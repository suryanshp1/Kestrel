import AppKit
import CryptoKit
import Foundation

/// Represents a validated release entry parsed from a Sparkle-compatible `appcast.xml`.
struct UpdateRelease: Equatable, Sendable {
    let shortVersion: String
    let build: String?
    let downloadURL: URL
    let edSignature: String?
    let sha256: String?

    init(
        shortVersion: String,
        build: String? = nil,
        downloadURL: URL,
        edSignature: String? = nil,
        sha256: String? = nil
    ) {
        self.shortVersion = shortVersion
        self.build = build
        self.downloadURL = downloadURL
        self.edSignature = edSignature
        self.sha256 = sha256
    }

    /// Canonical signed payload verified when `KestrelUpdatePublicKey` is pinned in Info.plist.
    var canonicalManifestPayload: Data {
        let joined = "\(shortVersion)|\(build ?? "")|\(downloadURL.absoluteString)"
        return Data(joined.utf8)
    }
}

private final class UpdateRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var hops = 0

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
        guard currentHops < UpdateChecker.maxRedirects,
              UpdateChecker.isAllowedHTTPSURL(nextURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class AppcastXMLParserDelegate: NSObject, XMLParserDelegate {
    private(set) var releases: [UpdateRelease] = []

    private var inItem = false
    private var currentElement = ""
    private var currentText = ""
    private var itemShortVersion = ""
    private var itemBuild = ""
    private var itemEnclosureURL = ""
    private var itemEdSignature = ""
    private var itemSHA256 = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        if name == "item" {
            inItem = true
            itemShortVersion = ""
            itemBuild = ""
            itemEnclosureURL = ""
            itemEdSignature = ""
            itemSHA256 = ""
            currentElement = ""
            currentText = ""
            return
        }
        guard inItem else { return }
        currentElement = name
        currentText = ""

        if name == "enclosure" || name.hasSuffix(":enclosure") {
            if let urlStr = attributeDict["url"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
                itemEnclosureURL = urlStr
            }
            if let sig = attributeDict["sparkle:edSignature"]?.trimmingCharacters(in: .whitespacesAndNewlines), !sig.isEmpty {
                itemEdSignature = sig
            }
            if let sum = attributeDict["kestrel:sha256"]?.trimmingCharacters(in: .whitespacesAndNewlines), !sum.isEmpty {
                itemSHA256 = sum
            }
            if itemShortVersion.isEmpty,
               let attrShort = attributeDict["sparkle:shortVersionString"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
                itemShortVersion = attrShort
            }
            if itemBuild.isEmpty,
               let attrBuild = attributeDict["sparkle:version"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
                itemBuild = attrBuild
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem else { return }
        currentText.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard inItem else { return }
        let name = elementName.lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if name == "sparkle:shortversionstring" || name == "shortversionstring" {
            if !trimmed.isEmpty { itemShortVersion = trimmed }
        } else if name == "sparkle:version" || name == "version" {
            if !trimmed.isEmpty { itemBuild = trimmed }
        } else if name == "item" {
            if !itemShortVersion.isEmpty,
               let url = URL(string: itemEnclosureURL),
               UpdateChecker.isAllowedHTTPSURL(url) {
                let build = itemBuild.isEmpty ? nil : itemBuild
                let sig = itemEdSignature.isEmpty ? nil : itemEdSignature
                let sum = itemSHA256.isEmpty ? nil : itemSHA256
                releases.append(UpdateRelease(shortVersion: itemShortVersion, build: build, downloadURL: url, edSignature: sig, sha256: sum))
            }
            inItem = false
        }

        if name == currentElement {
            currentElement = ""
            currentText = ""
        }
    }
}

/// Strictly opt-in, user-triggered update checker.
/// - Zero background requests, timers, or launch checks (`telemetry_bytes == 0`).
/// - Ephemeral cookie-less HTTPS-only `URLSession` with 8s timeout and 256 KB cap.
/// - Never auto-downloads or executes unsigned binaries; only opens the release page on user click.
@MainActor
final class UpdateChecker {
    nonisolated static let maxAppcastBytes = 256 * 1024
    nonisolated static let maxRedirects = 3
    nonisolated static let requestTimeoutSeconds: TimeInterval = 8.0
    nonisolated static let defaultAppcastURLString = "https://github.com/suryanshp1/Kestrel/releases/latest/download/appcast.xml"

    nonisolated static func verifyEd25519Signature(
        message: Data,
        signatureBase64: String,
        publicKeyBase64: String
    ) -> Bool {
        guard let sigData = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let keyData = Data(base64Encoded: publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            return false
        }
        return publicKey.isValidSignature(sigData, for: message)
    }

    private static var configuredPublicKeyBase64: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "KestrelUpdatePublicKey") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static let shared = UpdateChecker()

    private var isChecking = false

    private init() {}

    private enum FetchError: LocalizedError {
        case invalidAppcastURL
        case httpError(Int)
        case payloadTooLarge
        case invalidFeed

        var errorDescription: String? {
            switch self {
            case .invalidAppcastURL:
                return "The configured update feed URL is not a valid HTTPS address."
            case .httpError(let code):
                return "Update server responded with HTTP \(code)."
            case .payloadTooLarge:
                return "The update feed exceeded the maximum allowed size."
            case .invalidFeed:
                return "The update feed could not be parsed safely."
            }
        }
    }

    nonisolated static func isAllowedHTTPSURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard !raw.isEmpty,
              !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return false
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return false
        }
        if components.user != nil || components.password != nil || url.user != nil || url.password != nil {
            return false
        }
        if let schemeRange = raw.range(of: "://") {
            let afterScheme = raw[schemeRange.upperBound...]
            let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
            if afterScheme[..<authorityEnd].contains("@") {
                return false
            }
        }
        return true
    }

    nonisolated static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        let partsA = numericComponents(from: a)
        let partsB = numericComponents(from: b)
        let count = max(partsA.count, partsB.count)
        for idx in 0..<count {
            let va = idx < partsA.count ? partsA[idx] : 0
            let vb = idx < partsB.count ? partsB[idx] : 0
            if va < vb { return .orderedAscending }
            if va > vb { return .orderedDescending }
        }
        return .orderedSame
    }

    nonisolated private static func numericComponents(from version: String) -> [Int] {
        var trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        let core = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        if core.isEmpty { return [0] }
        return core.split(separator: ".").map { part in
            let digits = part.prefix(while: { $0.isNumber })
            return Int(digits) ?? 0
        }
    }

    nonisolated static func parseLatestRelease(from xmlData: Data) -> UpdateRelease? {
        guard !xmlData.isEmpty, xmlData.count <= maxAppcastBytes else { return nil }
        let delegate = AppcastXMLParserDelegate()
        let parser = XMLParser(data: xmlData)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { return nil }

        return delegate.releases.max { lhs, rhs in
            let cmp = compareVersions(lhs.shortVersion, rhs.shortVersion)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            let lhsBuild = lhs.build.flatMap(Int.init) ?? 0
            let rhsBuild = rhs.build.flatMap(Int.init) ?? 0
            return lhsBuild < rhsBuild
        }
    }

    private static var configuredAppcastURL: URL? {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "KestrelAppcastURL") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed), isAllowedHTTPSURL(url) {
                return url
            }
            return nil
        }
        guard let fallback = URL(string: defaultAppcastURLString), isAllowedHTTPSURL(fallback) else {
            return nil
        }
        return fallback
    }

    private static var currentAppVersion: String {
        if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "0.1.0"
    }

    func checkForUpdates(attachedTo window: NSWindow? = nil) {
        guard !isChecking else { return }
        guard let appcastURL = Self.configuredAppcastURL else {
            presentError(FetchError.invalidAppcastURL.localizedDescription, attachedTo: window)
            return
        }
        isChecking = true
        let currentVersion = Self.currentAppVersion
        let targetWindow = window ?? NSApp.keyWindow ?? NSApp.mainWindow

        Task { @MainActor [weak self] in
            defer { self?.isChecking = false }
            do {
                let data = try await Self.fetchAppcast(from: appcastURL)
                guard let latest = Self.parseLatestRelease(from: data) else {
                    self?.presentError(FetchError.invalidFeed.localizedDescription, attachedTo: targetWindow)
                    return
                }
                if Self.compareVersions(latest.shortVersion, currentVersion) == .orderedDescending {
                    if let pubKey = Self.configuredPublicKeyBase64 {
                        guard let sig = latest.edSignature,
                              Self.verifyEd25519Signature(message: latest.canonicalManifestPayload, signatureBase64: sig, publicKeyBase64: pubKey) else {
                            self?.presentError("Update feed signature verification failed. Refusing to present unverified release.", attachedTo: targetWindow)
                            return
                        }
                    }
                    self?.presentUpdateAvailable(latest: latest, currentVersion: currentVersion, attachedTo: targetWindow)
                } else {
                    self?.presentUpToDate(currentVersion: currentVersion, attachedTo: targetWindow)
                }
            } catch {
                self?.presentError(error.localizedDescription, attachedTo: targetWindow)
            }
        }
    }

    nonisolated private static func fetchAppcast(from url: URL) async throws -> Data {
        guard isAllowedHTTPSURL(url) else { throw FetchError.invalidAppcastURL }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = requestTimeoutSeconds
        cfg.timeoutIntervalForResource = requestTimeoutSeconds

        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("application/rss+xml,application/xml;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")
        let redirectGuard = UpdateRedirectGuard()
        let (bytes, response) = try await session.bytes(for: request, delegate: redirectGuard)

        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw FetchError.invalidFeed
        }
        guard (200...299).contains(http.statusCode) else {
            bytes.task.cancel()
            throw FetchError.httpError(http.statusCode)
        }
        if http.expectedContentLength > Int64(maxAppcastBytes) {
            bytes.task.cancel()
            throw FetchError.payloadTooLarge
        }

        var buffer = Data()
        if http.expectedContentLength > 0 {
            buffer.reserveCapacity(min(maxAppcastBytes, Int(http.expectedContentLength)))
        }
        for try await byte in bytes {
            if buffer.count >= maxAppcastBytes {
                bytes.task.cancel()
                throw FetchError.payloadTooLarge
            }
            buffer.append(byte)
        }
        return buffer
    }

    private func presentUpToDate(currentVersion: String, attachedTo window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "You're up to date"
        alert.informativeText = "Kestrel \(currentVersion) is the latest available version."
        alert.addButton(withTitle: "OK")
        present(alert, attachedTo: window)
    }

    private func presentUpdateAvailable(latest: UpdateRelease, currentVersion: String, attachedTo window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Kestrel \(latest.shortVersion) is available"
        let sigStatus = (Self.configuredPublicKeyBase64 != nil)
            ? "Ed25519 signature verified."
            : "Verify the DMG SHA-256 checksum on the GitHub Releases page before installing."
        alert.informativeText = "You are currently running Kestrel \(currentVersion). Open the release page to download the update. \(sigStatus)"
        alert.addButton(withTitle: "Open Release Page")
        alert.addButton(withTitle: "Later")

        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn,
                  Self.isAllowedHTTPSURL(latest.downloadURL) else { return }
            NSWorkspace.shared.open(latest.downloadURL)
        }

        if let window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    private func presentError(_ detail: String, attachedTo window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not check for updates"
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        present(alert, attachedTo: window)
    }

    private func present(_ alert: NSAlert, attachedTo window: NSWindow?) {
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
