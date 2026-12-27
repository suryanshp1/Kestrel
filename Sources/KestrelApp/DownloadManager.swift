import AppKit
import Foundation
import WebKit

/// Central @MainActor download coordinator retained by BrowserStore so active WKDownloads
/// survive tab closures, update live progress, support cancel/open/reveal/clear, and persist
/// history for non-private sessions.
@MainActor
final class DownloadManager: NSObject, WKDownloadDelegate {
    static let downloadDirKey = "kestrel.downloadDirectory"
    static let askBeforeKey = "kestrel.askBeforeDownload"
    private static let maxHistoryItems = 200

    let isPrivate: Bool
    weak var store: BrowserStore?
    private(set) var items: [DownloadItem] = []
    private var activeDownloads: [UUID: WKDownload] = [:]
    private var downloadToID: [ObjectIdentifier: UUID] = [:]
    private var progressObservations: [UUID: NSKeyValueObservation] = [:]
    private var resumeDataByID: [UUID: Data] = [:]
    private var cancellingIDs: Set<UUID> = []
    private var lastProgressNotify: Date = .distantPast
    private var pendingSaveWork: DispatchWorkItem?
    private let saveQueue = DispatchQueue(label: "dev.kestrel.downloads-writer", qos: .utility)

    var onChange: (() -> Void)?
    var presentSavePanel: (@MainActor (_ suggestedFilename: String, _ defaultDir: URL, _ completion: @escaping @MainActor @Sendable (URL?) -> Void) -> Void)?

    private static var historyURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kestrel")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("downloads.json")
    }

    init(isPrivate: Bool) {
        self.isPrivate = isPrivate
        super.init()
        if !isPrivate {
            self.items = Self.loadHistory()
        }
    }

    var defaultDownloadsDirectory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    var downloadDirectory: URL {
        if let custom = UserDefaults.standard.string(forKey: Self.downloadDirKey),
           !custom.isEmpty {
            let url = URL(fileURLWithPath: custom, isDirectory: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return url
            }
        }
        return defaultDownloadsDirectory
    }

    var askBeforeDownload: Bool {
        get { UserDefaults.standard.bool(forKey: Self.askBeforeKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.askBeforeKey)
            notifyChange()
        }
    }

    func setDownloadDirectory(_ url: URL?) {
        if let url {
            UserDefaults.standard.set(url.path, forKey: Self.downloadDirKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.downloadDirKey)
        }
        notifyChange()
    }

    var activeCount: Int {
        items.reduce(0) { $0 + ($1.status == .inProgress ? 1 : 0) }
    }

    var hasFinishedItems: Bool {
        items.contains { $0.status != .inProgress }
    }

    var aggregateProgress: Double? {
        let active = items.filter { $0.status == .inProgress }
        guard !active.isEmpty else { return nil }
        let fractions = active.compactMap(\.progressFraction)
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0, +) / Double(fractions.count)
    }

    static func sanitizeFilename(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let forbidden = CharacterSet(charactersIn: "/\\:\0")
        let cleaned = base.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else {
            return "download"
        }
        if cleaned.count <= 200 { return cleaned }
        let url = URL(fileURLWithPath: cleaned)
        let ext = url.pathExtension
        if ext.isEmpty || ext.count > 16 {
            return String(cleaned.prefix(200))
        }
        let stemLimit = max(1, 200 - ext.count - 1)
        let stem = url.deletingPathExtension().lastPathComponent
        return "\(stem.prefix(stemLimit)).\(ext)"
    }

    static func uniqueDestinationURL(
        directory: URL,
        suggestedFilename: String,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL {
        let safeName = sanitizeFilename(suggestedFilename)
        var dest = directory.appendingPathComponent(safeName)
        let stem = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var counter = 1
        while exists(dest.path) {
            let candidate = ext.isEmpty ? "\(stem)-\(counter)" : "\(stem)-\(counter).\(ext)"
            dest = directory.appendingPathComponent(candidate)
            counter += 1
        }
        return dest
    }

    static func sanitizeSourceURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("data:") else { return trimmed }
        let body = trimmed.dropFirst(5)
        let mediaType = body.split(whereSeparator: { $0 == ";" || $0 == "," }).first.map(String.init) ?? ""
        let cleanType = mediaType.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanType.isEmpty { return "data:" }
        return "data:\(String(cleanType.prefix(64)))"
    }

    static func initialFilename(for rawURL: String) -> String {
        let lower = rawURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower.hasPrefix("data:") || lower.hasPrefix("blob:") {
            return "download"
        }
        return sanitizeFilename(URL(string: rawURL)?.lastPathComponent ?? "download")
    }

    static func validateImageDownloadURL(_ raw: String) -> (allowed: Bool, url: URL?, reason: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, nil, "No image URL found")
        }
        guard !trimmed.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f }) else {
            return (false, nil, "Blocked control characters in image URL")
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("data:") {
            guard lower.hasPrefix("data:image/"), let url = URL(string: trimmed) else {
                return (false, nil, "Blocked non-image data: URL")
            }
            return (true, url, nil)
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            return (false, nil, "Invalid image URL")
        }
        switch scheme {
        case "blob":
            return (true, url, nil)
        case "http", "https":
            let validation = KestrelCoreBridge.validateURL(trimmed, profile: "human")
            guard validation.allowed else {
                return (false, nil, validation.reason ?? "Blocked image URL")
            }
            return (true, url, nil)
        default:
            return (false, nil, "Blocked \(scheme): image download")
        }
    }

    func attach(_ download: WKDownload, suggestedSourceURL: String? = nil) {
        let objKey = ObjectIdentifier(download)
        if downloadToID[objKey] != nil { return }

        let id = UUID()
        downloadToID[objKey] = id
        activeDownloads[id] = download
        download.delegate = self

        let rawURL = suggestedSourceURL ?? download.originalRequest?.url?.absoluteString ?? ""
        let safeSourceURL = Self.sanitizeSourceURL(rawURL)
        let initialName = Self.initialFilename(for: rawURL)
        let item = DownloadItem(
            id: id,
            filename: initialName,
            sourceURL: safeSourceURL,
            destinationPath: downloadDirectory.appendingPathComponent(initialName).path,
            mimeType: nil,
            receivedBytes: 0,
            totalBytes: -1,
            status: .inProgress,
            startedAt: Date(),
            finishedAt: nil,
            errorMessage: nil
        )
        items.insert(item, at: 0)
        trimHistoryIfNeeded()
        observeProgress(download: download, id: id)
        notifyChange()
    }

    private func observeProgress(download: WKDownload, id: UUID) {
        let obs = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] prog, _ in
            let received = prog.completedUnitCount
            let total = prog.totalUnitCount
            Task { @MainActor [weak self] in
                self?.updateProgress(id: id, received: received, total: total)
            }
        }
        progressObservations[id] = obs
    }

    private func updateProgress(id: UUID, received: Int64, total: Int64) {
        guard let idx = items.firstIndex(where: { $0.id == id }),
              items[idx].status == .inProgress else { return }
        items[idx].receivedBytes = max(items[idx].receivedBytes, received)
        if total > 0 { items[idx].totalBytes = total }

        let now = Date()
        if now.timeIntervalSince(lastProgressNotify) >= 0.12 || (total > 0 && received >= total) {
            lastProgressNotify = now
            notifyChange()
        }
    }

    func cancel(id: UUID) {
        guard let download = activeDownloads[id] else { return }
        cancellingIDs.insert(id)
        download.cancel { [weak self] resumeData in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let resumeData { self.resumeDataByID[id] = resumeData }
                self.finishItem(id: id, status: .cancelled, errorMessage: "Cancelled by user")
            }
        }
    }

    func retry(id: UUID, webView: WKWebView?, fallbackOpenURL: (String) -> Void) {
        guard let item = items.first(where: { $0.id == id }),
              item.status == .failed || item.status == .cancelled else { return }
        if let resumeData = resumeDataByID[id], let webView {
            resumeDataByID.removeValue(forKey: id)
            let sourceURL = item.sourceURL
            webView.resumeDownload(fromResumeData: resumeData) { [weak self] resumed in
                self?.attach(resumed, suggestedSourceURL: sourceURL)
            }
            return
        }
        if !item.sourceURL.isEmpty,
           let url = URL(string: item.sourceURL),
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            fallbackOpenURL(item.sourceURL)
        }
    }

    func canResume(id: UUID) -> Bool {
        resumeDataByID[id] != nil
    }

    func openFile(id: UUID) {
        guard let item = items.first(where: { $0.id == id }), item.fileExists else { return }
        NSWorkspace.shared.open(item.destinationURL)
    }

    func revealInFinder(id: UUID) {
        guard let item = items.first(where: { $0.id == id }), item.fileExists else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.destinationURL])
    }

    func openDownloadsFolder() {
        NSWorkspace.shared.open(downloadDirectory)
    }

    func remove(id: UUID) {
        if activeDownloads[id] != nil {
            cancel(id: id)
        }
        resumeDataByID.removeValue(forKey: id)
        items.removeAll { $0.id == id }
        scheduleSave()
        notifyChange()
    }

    func clearFinished() {
        let removedIDs = items.filter { $0.status != .inProgress }.map(\.id)
        for id in removedIDs { resumeDataByID.removeValue(forKey: id) }
        items.removeAll { $0.status != .inProgress }
        scheduleSave()
        notifyChange()
    }

    /// Removes finished download metadata finished strictly before `cutoff`.
    /// Never removes in-progress downloads or actual files on disk.
    @discardableResult
    func pruneFinished(olderThan cutoff: Date) -> Int {
        let toRemove = items.filter { item in
            guard item.status != .inProgress else { return false }
            return (item.finishedAt ?? item.startedAt) < cutoff
        }
        guard !toRemove.isEmpty else { return 0 }
        let removeIDs = Set(toRemove.map(\.id))
        for id in removeIDs { resumeDataByID.removeValue(forKey: id) }
        items.removeAll { removeIDs.contains($0.id) }
        scheduleSave()
        notifyChange()
        return toRemove.count
    }

    /// Removes finished download metadata finished at or after `cutoff` (for manual time-range clears).
    /// Never removes in-progress downloads or actual files on disk.
    @discardableResult
    func clearFinished(since cutoff: Date?) -> Int {
        let toRemove = items.filter { item in
            guard item.status != .inProgress else { return false }
            guard let cutoff else { return true }
            return (item.finishedAt ?? item.startedAt) >= cutoff
        }
        guard !toRemove.isEmpty else { return 0 }
        let removeIDs = Set(toRemove.map(\.id))
        for id in removeIDs { resumeDataByID.removeValue(forKey: id) }
        items.removeAll { removeIDs.contains($0.id) }
        scheduleSave()
        notifyChange()
        return toRemove.count
    }

    var historyFileBytes: UInt64 {
        guard !isPrivate else { return 0 }
        let attrs = try? FileManager.default.attributesOfItem(atPath: Self.historyURL.path)
        return (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    func recordExternalDownload(filename: String, destinationURL: URL, bytes: Int64, sourceURL: String = "") {
        let item = DownloadItem(
            id: UUID(),
            filename: filename,
            sourceURL: sourceURL,
            destinationPath: destinationURL.path,
            mimeType: nil,
            receivedBytes: bytes,
            totalBytes: bytes,
            status: .completed,
            startedAt: Date(),
            finishedAt: Date(),
            errorMessage: nil
        )
        items.insert(item, at: 0)
        trimHistoryIfNeeded()
        scheduleSave()
        notifyChange()
    }

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    func payloadDictionary(checkFileExists: Bool = false) -> [String: Any] {
        [
            "items": items.map { $0.toPayloadDictionary(checkFileExists: checkFileExists) },
            "activeCount": activeCount,
            "hasFinished": hasFinishedItems,
            "downloadDirectory": downloadDirectory.path,
            "askBeforeDownload": askBeforeDownload,
            "isPrivate": isPrivate,
        ]
    }

    func shutdown() {
        for id in Array(activeDownloads.keys) {
            activeDownloads[id]?.cancel { _ in }
        }
        progressObservations.values.forEach { $0.invalidate() }
        progressObservations.removeAll()
        activeDownloads.removeAll()
        downloadToID.removeAll()
        if !isPrivate {
            saveHistory(sync: true)
        }
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        decisionHandler: @escaping @MainActor @Sendable (WKDownload.RedirectPolicy) -> Void
    ) {
        guard let url = request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "file" {
            decisionHandler(.cancel)
            return
        }
        let validation = KestrelCoreBridge.validateURL(url.absoluteString, profile: "human")
        guard validation.allowed else {
            store?.recordEvent(
                actor: "download",
                action: "redirect_blocked",
                target: url.absoluteString,
                status: "blocked",
                detail: validation.reason ?? "Unsafe download redirect",
                tokens: 0,
                owasp: validation.owasp_id
            )
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
    ) {
        let objKey = ObjectIdentifier(download)
        let id = downloadToID[objKey] ?? {
            attach(download, suggestedSourceURL: response.url?.absoluteString)
            return downloadToID[objKey]!
        }()

        if response.url?.scheme?.lowercased() == "file" {
            finishItem(id: id, status: .failed, errorMessage: "Blocked file:// download")
            completionHandler(nil)
            return
        }

        let safeSuggested = Self.sanitizeFilename(suggestedFilename)
        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : -1
        let defaultDir = downloadDirectory

        if let idx = items.firstIndex(where: { $0.id == id }) {
            if let respURL = response.url?.absoluteString {
                items[idx].sourceURL = Self.sanitizeSourceURL(respURL)
            }
            items[idx].mimeType = response.mimeType
            items[idx].totalBytes = expected
            items[idx].filename = safeSuggested
        }

        let finalizeDestination: @MainActor @Sendable (URL?) -> Void = { [weak self] chosenURL in
            guard let self else {
                completionHandler(nil)
                return
            }
            guard let dest = chosenURL else {
                self.finishItem(id: id, status: .cancelled, errorMessage: "Save cancelled")
                completionHandler(nil)
                return
            }
            try? FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if let idx = self.items.firstIndex(where: { $0.id == id }) {
                self.items[idx].filename = dest.lastPathComponent
                self.items[idx].destinationPath = dest.path
            }
            if !self.isPrivate {
                self.store?.recordEvent(
                    actor: "download",
                    action: "start",
                    target: dest.lastPathComponent,
                    status: "ok",
                    detail: "Saving to \(dest.deletingLastPathComponent().path)",
                    tokens: 0,
                    owasp: nil
                )
            }
            self.scheduleSave()
            self.notifyChange()
            completionHandler(dest)
        }

        if askBeforeDownload, let presentSavePanel {
            try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
            presentSavePanel(safeSuggested, defaultDir, finalizeDestination)
        } else {
            try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
            let dest = Self.uniqueDestinationURL(directory: defaultDir, suggestedFilename: safeSuggested)
            finalizeDestination(dest)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        let objKey = ObjectIdentifier(download)
        guard let id = downloadToID[objKey] else { return }
        if let idx = items.firstIndex(where: { $0.id == id }) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: items[idx].destinationPath),
               let size = (attrs[.size] as? NSNumber)?.int64Value, size >= 0 {
                items[idx].receivedBytes = max(items[idx].receivedBytes, size)
                if items[idx].totalBytes <= 0 { items[idx].totalBytes = size }
            } else if items[idx].totalBytes > 0 {
                items[idx].receivedBytes = max(items[idx].receivedBytes, items[idx].totalBytes)
            }
        }
        finishItem(id: id, status: .completed, errorMessage: nil)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let objKey = ObjectIdentifier(download)
        guard let id = downloadToID[objKey] else { return }
        if let resumeData { resumeDataByID[id] = resumeData }
        let wasCancelled = cancellingIDs.contains(id) || (error as NSError).code == NSURLErrorCancelled
        finishItem(
            id: id,
            status: wasCancelled ? .cancelled : .failed,
            errorMessage: wasCancelled ? "Cancelled" : error.localizedDescription
        )
    }

    private func finishItem(id: UUID, status: DownloadStatus, errorMessage: String?) {
        cancellingIDs.remove(id)
        if let dl = activeDownloads.removeValue(forKey: id) {
            downloadToID.removeValue(forKey: ObjectIdentifier(dl))
        }
        progressObservations.removeValue(forKey: id)?.invalidate()

        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = status
            items[idx].finishedAt = Date()
            items[idx].errorMessage = errorMessage
            let target = items[idx].filename
            let detail = status == .completed
                ? "Saved \(items[idx].formattedSize) to \(items[idx].destinationURL.deletingLastPathComponent().lastPathComponent)"
                : (errorMessage ?? status.rawValue)
            if !isPrivate {
                store?.recordEvent(
                    actor: "download",
                    action: status.rawValue,
                    target: target,
                    status: status == .completed ? "ok" : (status == .cancelled ? "warn" : "blocked"),
                    detail: detail,
                    tokens: 0,
                    owasp: nil
                )
            }
        }
        scheduleSave()
        notifyChange()
    }

    private func trimHistoryIfNeeded() {
        guard items.count > Self.maxHistoryItems else { return }
        let active = items.filter { $0.status == .inProgress }
        let rest = items.filter { $0.status != .inProgress }.prefix(max(0, Self.maxHistoryItems - active.count))
        items = active + rest
    }

    private func notifyChange() {
        store?.markDirty(.downloads)
        onChange?()
    }

    private func scheduleSave() {
        guard !isPrivate else { return }
        pendingSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.saveHistory() }
        }
        pendingSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func saveHistory(sync: Bool = false) {
        guard !isPrivate else { return }
        pendingSaveWork?.cancel()
        pendingSaveWork = nil
        let snapshot = Array(items.prefix(Self.maxHistoryItems))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try? encoder.encode(snapshot)
        let url = Self.historyURL
        let block: @Sendable () -> Void = {
            if let data {
                try? data.write(to: url, options: .atomic)
                chmod(url.path, 0o600)
            }
        }
        if sync {
            saveQueue.sync(execute: block)
        } else {
            saveQueue.async(execute: block)
        }
    }

    private static func loadHistory() -> [DownloadItem] {
        guard let data = try? Data(contentsOf: historyURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let loaded = try? decoder.decode([DownloadItem].self, from: data) else { return [] }
        return loaded.map { item in
            guard item.status == .inProgress else { return item }
            var interrupted = item
            interrupted.status = .cancelled
            interrupted.finishedAt = Date()
            interrupted.errorMessage = "Interrupted when Kestrel closed"
            return interrupted
        }
    }
}
