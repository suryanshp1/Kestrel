import Foundation

struct ReadingListItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var url: String
    var excerpt: String
    var isRead: Bool
    var addedAt: Date
}

/// Persistent local Reading List mirroring `BookmarksStore` (`maxItems = 500`, zero network, private-mode no-op).
@MainActor
final class ReadingListStore {
    nonisolated static let maxItems = 500
    let isPrivate: Bool
    private let storageURL: URL
    private(set) var allItems: [ReadingListItem] = []
    private let ioQueue = DispatchQueue(label: "dev.kestrel.reading-list", qos: .utility)

    init(isPrivate: Bool, storageURL: URL? = nil) {
        self.isPrivate = isPrivate
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let dir = KestrelPaths.appSupportDirectory
            if !isPrivate {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            self.storageURL = dir.appendingPathComponent("reading_list.json")
        }
        if !isPrivate {
            self.allItems = Self.load(from: self.storageURL)
        }
    }

    func items(unreadOnly: Bool) -> [ReadingListItem] {
        unreadOnly ? allItems.filter { !$0.isRead } : allItems
    }

    var unreadCount: Int {
        allItems.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
    }

    @discardableResult
    func add(title: String, url: String, excerpt: String = "") -> ReadingListItem? {
        guard let validated = BookmarksStore.validateHTTPURL(url) else { return nil }
        let normKey = validated.normalized.lowercased()
        if let existing = allItems.first(where: { BookmarksStore.normalizeURL($0.url).lowercased() == normKey }) {
            return existing
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExcerpt = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = ReadingListItem(
            id: UUID(),
            title: cleanTitle.isEmpty ? validated.host : String(cleanTitle.prefix(160)),
            url: validated.normalized,
            excerpt: String(cleanExcerpt.prefix(280)),
            isRead: false,
            addedAt: Date()
        )
        allItems.insert(item, at: 0)
        if allItems.count > Self.maxItems {
            allItems = Array(allItems.prefix(Self.maxItems))
        }
        persist()
        return item
    }

    func toggleRead(id: UUID) {
        guard let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
        allItems[idx].isRead.toggle()
        persist()
    }

    func remove(id: UUID) {
        let prev = allItems.count
        allItems.removeAll { $0.id == id }
        if allItems.count != prev {
            persist()
        }
    }

    func flush() {
        persist(sync: true)
    }

    private static let sharedEncoder = JSONEncoder()
    private static let sharedDecoder = JSONDecoder()

    private func persist(sync: Bool = false) {
        guard !isPrivate else { return }
        guard let data = try? Self.sharedEncoder.encode(allItems) else { return }
        let dest = storageURL
        let work: @Sendable () -> Void = {
            try? data.write(to: dest, options: .atomic)
            _ = chmod(dest.path, 0o600)
        }
        if sync {
            ioQueue.sync(execute: work)
        } else {
            ioQueue.async(execute: work)
        }
    }

    private static func load(from url: URL) -> [ReadingListItem] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? sharedDecoder.decode([ReadingListItem].self, from: data) else {
            return []
        }
        return Array(decoded.prefix(maxItems))
    }
}
