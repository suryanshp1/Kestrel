import Foundation

struct HistoryEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var url: String
    var title: String
    var visitCount: Int
    var lastVisitedAt: Date
}

@MainActor
final class HistoryStore {
    nonisolated static let maxItems = 2_500
    let isPrivate: Bool
    private let storageURL: URL
    private(set) var items: [HistoryEntry] = []
    private let ioQueue = DispatchQueue(label: "dev.kestrel.history", qos: .utility)
    private var pendingSaveWork: DispatchWorkItem?

    init(isPrivate: Bool, storageURL: URL? = nil) {
        self.isPrivate = isPrivate
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Kestrel")
            if !isPrivate {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            self.storageURL = dir.appendingPathComponent("history.json")
        }
        if !isPrivate {
            self.items = Self.load(from: self.storageURL)
        }
    }

    nonisolated static func frecencyScore(entry: HistoryEntry, now: Date = Date()) -> Double {
        let ageHours = max(0.0, now.timeIntervalSince(entry.lastVisitedAt) / 3600.0)
        let recencyWeight = 1.0 / (1.0 + ageHours / 24.0)
        return Double(max(1, entry.visitCount)) * (0.25 + 0.75 * recencyWeight)
    }

    func recordVisit(url: String, title: String?, now: Date = Date()) {
        guard !isPrivate else { return }
        guard let validated = BookmarksStore.validateHTTPURL(url) else { return }
        let key = validated.normalized.lowercased()
        let cleanTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? validated.host : String(cleanTitle.prefix(160))

        if let idx = items.firstIndex(where: { BookmarksStore.normalizeURL($0.url).lowercased() == key }) {
            var existing = items.remove(at: idx)
            existing.url = validated.normalized
            existing.visitCount += 1
            if now >= existing.lastVisitedAt {
                existing.lastVisitedAt = now
            }
            if !cleanTitle.isEmpty {
                existing.title = resolvedTitle
            }
            items.insert(existing, at: 0)
        } else {
            let entry = HistoryEntry(
                id: UUID(),
                url: validated.normalized,
                title: resolvedTitle,
                visitCount: 1,
                lastVisitedAt: now
            )
            items.insert(entry, at: 0)
            if items.count > Self.maxItems {
                items.sort { $0.lastVisitedAt > $1.lastVisitedAt }
                items = Array(items.prefix(Self.maxItems))
            }
        }
        schedulePersist()
    }

    func suggestions(query: String, limit: Int = 6, now: Date = Date()) -> [HistoryEntry] {
        guard !isPrivate, limit > 0 else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches: [HistoryEntry]
        if q.isEmpty {
            matches = items
        } else {
            matches = items.filter {
                $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q)
            }
        }
        let sorted = matches.sorted { a, b in
            let sa = Self.frecencyScore(entry: a, now: now)
            let sb = Self.frecencyScore(entry: b, now: now)
            if sa != sb { return sa > sb }
            return a.lastVisitedAt > b.lastVisitedAt
        }
        return Array(sorted.prefix(limit))
    }

    func recent(limit: Int = 200) -> [HistoryEntry] {
        guard !isPrivate, limit > 0 else { return [] }
        return Array(items.sorted { $0.lastVisitedAt > $1.lastVisitedAt }.prefix(limit))
    }

    @discardableResult
    func remove(id: UUID) -> Bool {
        guard !isPrivate else { return false }
        let before = items.count
        items.removeAll { $0.id == id }
        guard items.count != before else { return false }
        persistNow(sync: false)
        return true
    }

    @discardableResult
    func clear(since cutoff: Date?) -> Int {
        guard !isPrivate else { return 0 }
        let before = items.count
        if let cutoff, cutoff != .distantPast {
            items.removeAll { $0.lastVisitedAt >= cutoff }
        } else {
            items.removeAll()
        }
        let removed = before - items.count
        if removed > 0 {
            persistNow(sync: false)
        }
        return removed
    }

    @discardableResult
    func prune(olderThan cutoff: Date) -> Int {
        guard !isPrivate else { return 0 }
        let before = items.count
        items.removeAll { $0.lastVisitedAt < cutoff }
        let removed = before - items.count
        if removed > 0 {
            persistNow(sync: false)
        }
        return removed
    }

    private static let isoEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let isoDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    func payloadList(limit: Int = 300) -> [[String: Any]] {
        guard !isPrivate else { return [] }
        return recent(limit: limit).map {
            [
                "id": $0.id.uuidString,
                "url": $0.url,
                "title": $0.title,
                "visitCount": $0.visitCount,
                "lastVisitedAt": KestrelCoreBridge.isoTimestamp($0.lastVisitedAt)
            ]
        }
    }

    func flush() {
        guard !isPrivate else { return }
        if pendingSaveWork != nil {
            persistNow(sync: true)
        } else {
            ioQueue.sync {}
        }
    }

    private func schedulePersist() {
        guard !isPrivate else { return }
        pendingSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.persistNow(sync: false)
            }
        }
        pendingSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func persistNow(sync: Bool) {
        guard !isPrivate else { return }
        pendingSaveWork?.cancel()
        pendingSaveWork = nil
        let snapshot = items
        let url = storageURL
        let data = try? Self.isoEncoder.encode(snapshot)
        let writeBlock: @Sendable () -> Void = {
            if let data {
                try? data.write(to: url, options: .atomic)
                chmod(url.path, 0o600)
            }
        }
        if sync {
            ioQueue.sync(execute: writeBlock)
        } else {
            ioQueue.async(execute: writeBlock)
        }
    }

    private static func load(from url: URL) -> [HistoryEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard let decoded = try? isoDecoder.decode([HistoryEntry].self, from: data) else { return [] }
        var byKey: [String: HistoryEntry] = [:]
        for var entry in decoded {
            guard let validated = BookmarksStore.validateHTTPURL(entry.url) else { continue }
            let key = validated.normalized.lowercased()
            entry.url = validated.normalized
            entry.visitCount = max(1, entry.visitCount)
            if var prev = byKey[key] {
                prev.visitCount += entry.visitCount
                if entry.lastVisitedAt > prev.lastVisitedAt {
                    prev.lastVisitedAt = entry.lastVisitedAt
                    if !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        prev.title = entry.title
                    }
                }
                byKey[key] = prev
            } else {
                byKey[key] = entry
            }
        }
        return Array(byKey.values.sorted { $0.lastVisitedAt > $1.lastVisitedAt }.prefix(maxItems))
    }
}
