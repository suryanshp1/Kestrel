import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

enum EvidenceRecorderError: Error, LocalizedError, Equatable, Sendable {
    case emptyFrames
    case destinationCreationFailed
    case finalizationFailed
    case notRecording
    case invalidRecordingID
    case unsupportedFormat(String)

    var errorDescription: String? {
        switch self {
        case .emptyFrames:
            return "Cannot encode GIF with zero frames"
        case .destinationCreationFailed:
            return "Failed to create GIF image destination"
        case .finalizationFailed:
            return "Failed to finalize animated GIF"
        case .notRecording:
            return "No active evidence recording"
        case .invalidRecordingID:
            return "Recording ID not found"
        case .unsupportedFormat(let fmt):
            return "Unsupported recording format '\(fmt)'; only 'gif' is supported"
        }
    }
}

struct RecordingSummary: Sendable {
    let recordingID: String
    let path: String
    let frameCount: Int
    let durationMs: Int
    let bytes: Int
    let fps: Double
    let format: String

    var dictionary: [String: Any] {
        [
            "ok": true,
            "recording_id": recordingID,
            "path": path,
            "frame_count": frameCount,
            "frameCount": frameCount,
            "duration_ms": durationMs,
            "durationMs": durationMs,
            "bytes": bytes,
            "fps": fps,
            "format": format,
        ]
    }
}

struct ScreencastFrameMetadata: Sendable {
    let offsetTop: Double
    let pageScaleFactor: Double
    let deviceWidth: Double
    let deviceHeight: Double
    let scrollOffsetX: Double
    let scrollOffsetY: Double
    let timestamp: Double

    var dictionary: [String: Any] {
        [
            "offsetTop": offsetTop,
            "pageScaleFactor": pageScaleFactor,
            "deviceWidth": deviceWidth,
            "deviceHeight": deviceHeight,
            "scrollOffsetX": scrollOffsetX,
            "scrollOffsetY": scrollOffsetY,
            "timestamp": timestamp,
        ]
    }
}

struct ScreencastFrame: Sendable {
    let sessionId: Int
    let data: String
    let metadata: ScreencastFrameMetadata

    var dictionary: [String: Any] {
        [
            "sessionId": sessionId,
            "data": data,
            "metadata": metadata.dictionary,
        ]
    }
}

/// Zero-dependency animated GIF evidence recorder and bounded CDP screencast ring buffer.
/// Backed solely by Apple's built-in `ImageIO` + `UniformTypeIdentifiers` (0 KB added footprint).
@MainActor
final class EvidenceRecorder {
    nonisolated static let maxFrames = 120
    nonisolated static let maxFPS = 10.0
    nonisolated static let minFPS = 0.5
    nonisolated static let defaultFPS = 2.0
    nonisolated static let maxDurationSeconds = 60.0
    nonisolated static let defaultMaxWidth = 960
    nonisolated static let minWidth = 160
    nonisolated static let maxWidthCap = 1920
    nonisolated static let maxScreencastRing = 16
    private static let maxCompletedSummaries = 8

    private final class RecordingSession {
        let id: String
        let tabID: UUID
        let fps: Double
        let maxWidth: Int
        let format: String
        let startedAt: Date
        let outputURL: URL
        var frames: [CGImage] = []
        var task: Task<Void, Never>?

        init(id: String, tabID: UUID, fps: Double, maxWidth: Int, format: String, outputURL: URL) {
            self.id = id
            self.tabID = tabID
            self.fps = fps
            self.maxWidth = maxWidth
            self.format = format
            self.startedAt = Date()
            self.outputURL = outputURL
        }
    }

    private final class ScreencastSession {
        let tabID: UUID
        let format: String
        let quality: Double
        let maxWidth: Int
        let maxHeight: Int
        var nextSessionID: Int = 1
        var frames: [ScreencastFrame] = []
        var task: Task<Void, Never>?

        init(tabID: UUID, format: String, quality: Double, maxWidth: Int, maxHeight: Int) {
            self.tabID = tabID
            self.format = format
            self.quality = quality
            self.maxWidth = maxWidth
            self.maxHeight = maxHeight
        }
    }

    private var activeSession: RecordingSession?
    private var finalizingTasks: [String: Task<RecordingSummary, Error>] = [:]
    private var completedSummaries: [String: RecordingSummary] = [:]
    private var completedOrder: [String] = []
    private var screencastSession: ScreencastSession?

    var isRecording: Bool { activeSession != nil }
    var activeRecordingID: String? { activeSession?.id }
    var activeRecordingTabID: UUID? { activeSession?.tabID }
    var isScreencasting: Bool { screencastSession != nil }
    var activeScreencastTabID: UUID? { screencastSession?.tabID }

    // MARK: - Clamping & Image Helpers

    nonisolated static func clampFPS(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite else { return defaultFPS }
        return max(minFPS, min(maxFPS, raw))
    }

    nonisolated static func clampMaxWidth(_ raw: Int?) -> Int {
        guard let raw, raw > 0 else { return defaultMaxWidth }
        return max(minWidth, min(maxWidthCap, raw))
    }

    nonisolated static func downscaleIfNeeded(_ image: CGImage, maxWidth: Int, maxHeight: Int? = nil) -> CGImage {
        let limitW = max(1, maxWidth)
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return image }
        var scale = 1.0
        if w > limitW {
            scale = min(scale, Double(limitW) / Double(w))
        }
        if let maxHeight, maxHeight > 0, h > maxHeight {
            scale = min(scale, Double(maxHeight) / Double(h))
        }
        guard scale < 1.0 else { return image }
        let targetW = min(limitW, max(1, Int((Double(w) * scale).rounded())))
        let rawH = max(1, Int((Double(h) * scale).rounded()))
        let targetH = (maxHeight.map { $0 > 0 ? min($0, rawH) : rawH }) ?? rawH
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: targetW,
                  height: targetH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    nonisolated static func encodeGIF(frames: [CGImage], fps: Double, outputURL: URL) throws -> Int {
        guard !frames.isEmpty else {
            throw EvidenceRecorderError.emptyFrames
        }
        let safeFPS = clampFPS(fps)
        let delay = max(0.01, 1.0 / safeFPS)

        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            buffer,
            UTType.gif.identifier as CFString,
            frames.count,
            nil
        ) else {
            throw EvidenceRecorderError.destinationCreationFailed
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProperties as CFDictionary)

        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay,
                kCGImagePropertyGIFUnclampedDelayTime: delay,
            ]
        ]
        for frame in frames {
            CGImageDestinationAddImage(dest, frame, frameProperties as CFDictionary)
        }

        guard CGImageDestinationFinalize(dest) else {
            throw EvidenceRecorderError.finalizationFailed
        }

        var data = buffer as Data
        // Apple ImageIO emits GIF89a extension blocks (GCE 0x21 0xF9 / NETSCAPE2.0)
        // while sometimes stamping the header as "GIF87a". Promote byte 4 to '9' so
        // strict GIF89a parsers and validators accept the animated stream.
        if data.count >= 6,
           data.starts(with: Data("GIF87a".utf8)),
           (data.range(of: Data([0x21, 0xF9, 0x04])) != nil || data.range(of: Data("NETSCAPE2.0".utf8)) != nil) {
            data[4] = 0x39 // '9'
        }

        let tmpURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(outputURL.lastPathComponent).\(UUID().uuidString).tmp")
        let tmpPath = tmpURL.path
        let fd = Darwin.open(tmpPath, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var writeErr: Int32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeErr = n < 0 ? errno : EIO
                    break
                }
            }
        }
        let closeRC = Darwin.close(fd)
        if writeErr != 0 {
            Darwin.unlink(tmpPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeErr))
        }
        if closeRC != 0 {
            let err = errno
            Darwin.unlink(tmpPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        if Darwin.rename(tmpPath, outputURL.path) != 0 {
            let err = errno
            Darwin.unlink(tmpPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return data.count
    }

    // MARK: - GIF Recording Lifecycle

    func start(
        tabID: UUID,
        webView: WKWebView,
        fps: Double = defaultFPS,
        maxWidth: Int = defaultMaxWidth,
        format: String = "gif"
    ) -> String {
        // Cancel any previous active recording to keep memory bounded to at most maxFrames.
        if let prev = activeSession {
            prev.task?.cancel()
            prev.task = nil
            prev.frames.removeAll()
            activeSession = nil
        }

        let safeFPS = Self.clampFPS(fps)
        let safeWidth = Self.clampMaxWidth(maxWidth)
        let recID = "rec-\(UUID().uuidString)"
        let outURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kestrel-evidence-\(recID).gif")
        let session = RecordingSession(
            id: recID,
            tabID: tabID,
            fps: safeFPS,
            maxWidth: safeWidth,
            format: format.lowercased(),
            outputURL: outURL
        )
        activeSession = session

        let intervalNs = UInt64((1.0 / safeFPS) * 1_000_000_000)
        session.task = Task { @MainActor [weak self, weak webView, weak session] in
            let deadline = Date().addingTimeInterval(Self.maxDurationSeconds)
            while !Task.isCancelled {
                guard let self, let session, self.activeSession === session, let webView else { break }
                if session.frames.count >= Self.maxFrames || Date() >= deadline {
                    break
                }
                if let cg = await self.snapshotCGImage(from: webView, maxWidth: session.maxWidth, maxHeight: nil) {
                    guard !Task.isCancelled, self.activeSession === session else { break }
                    session.frames.append(cg)
                }
                if session.frames.count >= Self.maxFrames || Date() >= deadline {
                    break
                }
                try? await Task.sleep(nanoseconds: intervalNs)
            }

            // Auto-finalize when hitting maxFrames or maxDurationSeconds (not on explicit cancel/stop).
            guard !Task.isCancelled, let self, let session, self.activeSession === session else { return }
            let frames = session.frames
            session.frames.removeAll()
            let durationMs = max(0, Int(Date().timeIntervalSince(session.startedAt) * 1000.0))
            let idVal = session.id
            if !frames.isEmpty {
                let outURL = session.outputURL
                let fpsVal = session.fps
                let formatVal = session.format
                let encodeTask = Task.detached(priority: .userInitiated) { () -> RecordingSummary in
                    let bytes = try Self.encodeGIF(frames: frames, fps: fpsVal, outputURL: outURL)
                    return RecordingSummary(
                        recordingID: idVal,
                        path: outURL.path,
                        frameCount: frames.count,
                        durationMs: durationMs,
                        bytes: bytes,
                        fps: fpsVal,
                        format: formatVal
                    )
                }
                self.finalizingTasks[idVal] = encodeTask
                self.activeSession = nil
                session.task = nil
                if let summary = try? await encodeTask.value {
                    self.recordCompleted(summary)
                }
                self.finalizingTasks.removeValue(forKey: idVal)
            } else {
                self.activeSession = nil
                session.task = nil
            }
        }

        return recID
    }

    func stop(recordingID: String? = nil) throws -> RecordingSummary {
        let trimmedID = recordingID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = trimmedID, !id.isEmpty, let cached = completedSummaries[id] {
            return cached
        }
        guard let session = activeSession else {
            if let id = trimmedID, !id.isEmpty {
                throw EvidenceRecorderError.invalidRecordingID
            }
            throw EvidenceRecorderError.notRecording
        }
        if let id = trimmedID, !id.isEmpty, session.id != id {
            throw EvidenceRecorderError.invalidRecordingID
        }
        session.task?.cancel()
        session.task = nil
        activeSession = nil

        let frames = session.frames
        session.frames.removeAll()
        let durationMs = max(0, Int(Date().timeIntervalSince(session.startedAt) * 1000.0))
        let bytes = try Self.encodeGIF(frames: frames, fps: session.fps, outputURL: session.outputURL)
        let summary = RecordingSummary(
            recordingID: session.id,
            path: session.outputURL.path,
            frameCount: frames.count,
            durationMs: durationMs,
            bytes: bytes,
            fps: session.fps,
            format: session.format
        )
        recordCompleted(summary)
        return summary
    }

    func stopAsync(recordingID: String? = nil) async throws -> RecordingSummary {
        let rawTrimmed = recordingID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitID = (rawTrimmed?.isEmpty == false) ? rawTrimmed : nil
        if let id = explicitID, let cached = completedSummaries[id] {
            return cached
        }
        if let id = explicitID, let inflight = finalizingTasks[id] {
            let summary = try await inflight.value
            recordCompleted(summary)
            finalizingTasks.removeValue(forKey: id)
            return summary
        }
        if explicitID == nil, activeSession == nil, let (id, inflight) = finalizingTasks.first {
            let summary = try await inflight.value
            recordCompleted(summary)
            finalizingTasks.removeValue(forKey: id)
            return summary
        }
        guard let session = activeSession else {
            if explicitID != nil {
                throw EvidenceRecorderError.invalidRecordingID
            }
            throw EvidenceRecorderError.notRecording
        }
        if let id = explicitID, session.id != id {
            throw EvidenceRecorderError.invalidRecordingID
        }
        session.task?.cancel()
        session.task = nil
        activeSession = nil

        let frames = session.frames
        session.frames.removeAll()
        let durationMs = max(0, Int(Date().timeIntervalSince(session.startedAt) * 1000.0))
        let outURL = session.outputURL
        let fpsVal = session.fps
        let formatVal = session.format
        let idVal = session.id

        let encodeTask = Task.detached(priority: .userInitiated) { () -> RecordingSummary in
            let bytes = try Self.encodeGIF(frames: frames, fps: fpsVal, outputURL: outURL)
            return RecordingSummary(
                recordingID: idVal,
                path: outURL.path,
                frameCount: frames.count,
                durationMs: durationMs,
                bytes: bytes,
                fps: fpsVal,
                format: formatVal
            )
        }
        finalizingTasks[idVal] = encodeTask
        defer { finalizingTasks.removeValue(forKey: idVal) }

        let summary = try await encodeTask.value
        recordCompleted(summary)
        return summary
    }

    // MARK: - CDP Screencast Ring Buffer

    func startScreencast(
        tabID: UUID,
        webView: WKWebView,
        format: String = "jpeg",
        quality: Double = 70.0,
        maxWidth: Int = defaultMaxWidth,
        maxHeight: Int = defaultMaxWidth
    ) {
        stopScreencast(tabID: nil)
        let normFmt = (format.lowercased() == "png") ? "png" : "jpeg"
        let safeQ = quality.isFinite ? max(10.0, min(100.0, quality)) : 70.0
        let safeW = Self.clampMaxWidth(maxWidth)
        let safeH = Self.clampMaxWidth(maxHeight)
        let session = ScreencastSession(
            tabID: tabID,
            format: normFmt,
            quality: safeQ,
            maxWidth: safeW,
            maxHeight: safeH
        )
        screencastSession = session

        let intervalNs: UInt64 = 500_000_000 // 2 FPS bounded screencast capture
        session.task = Task { @MainActor [weak self, weak webView, weak session] in
            while !Task.isCancelled {
                guard let self, let session, self.screencastSession === session, let webView else { break }
                if let frame = await self.captureScreencastFrame(from: webView, session: session) {
                    guard !Task.isCancelled, self.screencastSession === session else { break }
                    if session.frames.count >= Self.maxScreencastRing {
                        session.frames.removeFirst(session.frames.count - Self.maxScreencastRing + 1)
                    }
                    session.frames.append(frame)
                }
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    func stopScreencast(tabID: UUID? = nil) {
        guard let session = screencastSession else { return }
        if let tabID, session.tabID != tabID { return }
        session.task?.cancel()
        session.task = nil
        session.frames.removeAll()
        screencastSession = nil
    }

    func pollScreencastFrames(tabID: UUID? = nil, ackSessionID: Int? = nil) -> [ScreencastFrame] {
        guard let session = screencastSession else { return [] }
        if let tabID, session.tabID != tabID { return [] }
        if let ack = ackSessionID {
            session.frames.removeAll { $0.sessionId <= ack }
        }
        let drained = session.frames
        session.frames.removeAll()
        return drained
    }

    // MARK: - Cancellation

    func cancelForTab(tabID: UUID) {
        if let session = activeSession, session.tabID == tabID {
            session.task?.cancel()
            session.task = nil
            session.frames.removeAll()
            activeSession = nil
        }
        stopScreencast(tabID: tabID)
    }

    func cancelAll() {
        if let session = activeSession {
            session.task?.cancel()
            session.task = nil
            session.frames.removeAll()
            activeSession = nil
        }
        stopScreencast(tabID: nil)
    }

    // MARK: - Private Helpers

    private func recordCompleted(_ summary: RecordingSummary) {
        completedSummaries[summary.recordingID] = summary
        completedOrder.removeAll { $0 == summary.recordingID }
        completedOrder.append(summary.recordingID)
        while completedOrder.count > Self.maxCompletedSummaries {
            let oldest = completedOrder.removeFirst()
            completedSummaries.removeValue(forKey: oldest)
        }
    }

    private func snapshotCGImage(from webView: WKWebView, maxWidth: Int, maxHeight: Int?) async -> CGImage? {
        let cfg = WKSnapshotConfiguration()
        cfg.afterScreenUpdates = false
        let image: NSImage? = await withCheckedContinuation { cont in
            webView.takeSnapshot(with: cfg) { img, _ in
                cont.resume(returning: img)
            }
        }
        guard let image else { return nil }
        let cg: CGImage?
        if let direct = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cg = direct
        } else if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            cg = rep.cgImage
        } else {
            cg = nil
        }
        guard let cg else { return nil }
        return Self.downscaleIfNeeded(cg, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    private func captureScreencastFrame(from webView: WKWebView, session: ScreencastSession) async -> ScreencastFrame? {
        let targetMaxW = min(session.maxWidth, max(Self.minWidth, Int(webView.bounds.width)))
        guard let cg = await snapshotCGImage(from: webView, maxWidth: targetMaxW, maxHeight: session.maxHeight) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        let data: Data?
        if session.format == "png" {
            data = rep.representation(using: .png, properties: [:])
        } else {
            let factor = max(0.1, min(1.0, session.quality / 100.0))
            data = rep.representation(using: .jpeg, properties: [.compressionFactor: factor])
        }
        guard let data else { return nil }
        let sid = session.nextSessionID
        session.nextSessionID += 1
        let meta = ScreencastFrameMetadata(
            offsetTop: 0,
            pageScaleFactor: max(1.0, Double(webView.window?.backingScaleFactor ?? 1.0)),
            deviceWidth: max(0.0, Double(webView.bounds.width)),
            deviceHeight: max(0.0, Double(webView.bounds.height)),
            scrollOffsetX: 0,
            scrollOffsetY: 0,
            timestamp: Date().timeIntervalSince1970
        )
        return ScreencastFrame(sessionId: sid, data: data.base64EncodedString(), metadata: meta)
    }
}
