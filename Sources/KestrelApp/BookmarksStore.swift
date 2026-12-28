import Foundation

struct BookmarkItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var url: String
    var folder: String
    var createdAt: Date
}

@MainActor
final class BookmarksStore {
    nonisolated static let maxItems = 2_000
    let isPrivate: Bool
    private let storageURL: URL
    private(set) var items: [BookmarkItem] = []
    private let ioQueue = DispatchQueue(label: "dev.kestrel.bookmarks", qos: .utility)

    init(isPrivate: Bool, storageURL: URL? = nil) {
        self.isPrivate = isPrivate
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let dir = KestrelPaths.appSupportDirectory
            if !isPrivate {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            self.storageURL = dir.appendingPathComponent("bookmarks.json")
        }
        if !isPrivate {
            self.items = Self.load(from: self.storageURL)
        }
    }

    nonisolated static func normalizeURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("/"), s.filter({ $0 == "/" }).count == 3 {
            s.removeLast()
        }
        return s
    }

    nonisolated static func validateHTTPURL(_ raw: String) -> (normalized: String, host: String)? {
        let norm = normalizeURL(raw)
        guard !norm.isEmpty,
              let parsed = URL(string: norm),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty else { return nil }
        return (norm, host)
    }

    func isBookmarked(url: String) -> Bool {
        let norm = Self.normalizeURL(url).lowercased()
        guard !norm.isEmpty else { return false }
        return items.contains { Self.normalizeURL($0.url).lowercased() == norm }
    }

    func bookmark(forURL url: String) -> BookmarkItem? {
        let norm = Self.normalizeURL(url).lowercased()
        guard !norm.isEmpty else { return nil }
        return items.first { Self.normalizeURL($0.url).lowercased() == norm }
    }

    var folders: [String] {
        let unique = Set(items.map(\.folder))
        if unique.isEmpty { return ["Bookmarks"] }
        return unique.sorted()
    }

    @discardableResult
    func add(title: String, url: String, folder: String = "Bookmarks") -> BookmarkItem? {
        guard let validated = Self.validateHTTPURL(url) else { return nil }
        let normKey = validated.normalized.lowercased()
        if let existing = items.first(where: { Self.normalizeURL($0.url).lowercased() == normKey }) {
            return existing
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = BookmarkItem(
            id: UUID(),
            title: cleanTitle.isEmpty ? validated.host : String(cleanTitle.prefix(160)),
            url: validated.normalized,
            folder: cleanFolder.isEmpty ? "Bookmarks" : String(cleanFolder.prefix(64)),
            createdAt: Date()
        )
        items.insert(item, at: 0)
        if items.count > Self.maxItems { items = Array(items.prefix(Self.maxItems)) }
        persist()
        return item
    }

    @discardableResult
    func addBatch(_ entries: [(title: String, url: String, folder: String)]) -> Int {
        guard !entries.isEmpty else { return 0 }
        var seen = Set(items.map { Self.normalizeURL($0.url).lowercased() })
        var added: [BookmarkItem] = []
        let now = Date()
        for entry in entries {
            guard let validated = Self.validateHTTPURL(entry.url) else { continue }
            let key = validated.normalized.lowercased()
            guard seen.insert(key).inserted else { continue }
            let cleanTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanFolder = entry.folder.trimmingCharacters(in: .whitespacesAndNewlines)
            added.append(BookmarkItem(
                id: UUID(),
                title: cleanTitle.isEmpty ? validated.host : String(cleanTitle.prefix(160)),
                url: validated.normalized,
                folder: cleanFolder.isEmpty ? "Bookmarks" : String(cleanFolder.prefix(64)),
                createdAt: now
            ))
        }
        guard !added.isEmpty else { return 0 }
        items = Array((added + items).prefix(Self.maxItems))
        persist()
        return added.count
    }

    @discardableResult
    func remove(id: UUID) -> Bool {
        let before = items.count
        items.removeAll { $0.id == id }
        guard items.count != before else { return false }
        persist()
        return true
    }

    @discardableResult
    func remove(url: String) -> Bool {
        let norm = Self.normalizeURL(url).lowercased()
        let before = items.count
        items.removeAll { Self.normalizeURL($0.url).lowercased() == norm }
        guard items.count != before else { return false }
        persist()
        return true
    }

    func update(id: UUID, title: String, folder: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        items[idx].title = cleanTitle.isEmpty ? items[idx].title : String(cleanTitle.prefix(160))
        items[idx].folder = cleanFolder.isEmpty ? "Bookmarks" : String(cleanFolder.prefix(64))
        persist()
    }

    func search(query: String, limit: Int = 8) -> [BookmarkItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(items.prefix(limit)) }
        return Array(items.filter {
            $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) || $0.folder.lowercased().contains(q)
        }.prefix(limit))
    }

    func exportNetscapeHTML() -> String {
        func esc(_ s: String, collapseNewlines: Bool = false) -> String {
            var out = s
            if collapseNewlines {
                out = out.replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
            }
            return out.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        var lines = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Kestrel Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>"
        ]
        let grouped = Dictionary(grouping: items, by: \.folder)
        for folder in grouped.keys.sorted() {
            lines.append("    <DT><H3>\(esc(folder, collapseNewlines: true))</H3>")
            lines.append("    <DL><p>")
            for bm in grouped[folder] ?? [] {
                let ts = Int(bm.createdAt.timeIntervalSince1970)
                lines.append("        <DT><A HREF=\"\(esc(bm.url))\" ADD_DATE=\"\(ts)\">\(esc(bm.title, collapseNewlines: true))</A>")
            }
            lines.append("    </DL><p>")
        }
        lines.append("</DL><p>")
        return lines.joined(separator: "\n")
    }

    nonisolated static let maxImportBytes = 10 * 1024 * 1024

    /// Parses a Netscape bookmark HTML export safely without executing HTML or invoking a WebView.
    /// Accepts only http:// and https:// URLs validated by `validateHTTPURL`.
    nonisolated static func parseNetscapeHTML(_ html: String) -> [(title: String, url: String, folder: String)] {
        guard !html.isEmpty, html.utf8.count <= maxImportBytes else { return [] }

        func unescapeHTML(_ raw: String) -> String {
            var s = raw
            s = s.replacingOccurrences(of: "&quot;", with: "\"")
            s = s.replacingOccurrences(of: "&#39;", with: "'")
            s = s.replacingOccurrences(of: "&apos;", with: "'")
            s = s.replacingOccurrences(of: "&lt;", with: "<")
            s = s.replacingOccurrences(of: "&gt;", with: ">")
            s = s.replacingOccurrences(of: "&amp;", with: "&")
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let tagPattern = #"(?is)<H3\b[^>]*>(.*?)</H3>|<A\b[^>]*\bHREF\s*=\s*["']([^"']+)["'][^>]*>(.*?)</A>|(</DL>)"#
        guard let regex = try? NSRegularExpression(pattern: tagPattern) else { return [] }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))

        var folderStack: [String] = ["Bookmarks"]
        var results: [(title: String, url: String, folder: String)] = []
        var seen: Set<String> = []

        for m in matches {
            if results.count >= maxItems { break }
            if m.range(at: 1).location != NSNotFound {
                let rawFolder = ns.substring(with: m.range(at: 1))
                let stripped = rawFolder.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                let clean = unescapeHTML(stripped)
                if !clean.isEmpty {
                    folderStack.append(String(clean.prefix(64)))
                }
            } else if m.range(at: 2).location != NSNotFound, m.range(at: 3).location != NSNotFound {
                let rawURL = unescapeHTML(ns.substring(with: m.range(at: 2)))
                guard let validated = validateHTTPURL(rawURL) else { continue }
                let key = validated.normalized.lowercased()
                guard seen.insert(key).inserted else { continue }
                let rawTitle = ns.substring(with: m.range(at: 3))
                let strippedTitle = rawTitle.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                let cleanTitle = unescapeHTML(strippedTitle)
                let folder = folderStack.last ?? "Bookmarks"
                results.append((
                    title: cleanTitle.isEmpty ? validated.host : String(cleanTitle.prefix(160)),
                    url: validated.normalized,
                    folder: folder
                ))
            } else if m.range(at: 4).location != NSNotFound {
                if folderStack.count > 1 {
                    folderStack.removeLast()
                }
            }
        }
        return results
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

    func payloadList() -> [[String: Any]] {
        items.map {
            [
                "id": $0.id.uuidString,
                "title": $0.title,
                "url": $0.url,
                "folder": $0.folder,
                "createdAt": KestrelCoreBridge.isoTimestamp($0.createdAt)
            ]
        }
    }

    func flush() {
        ioQueue.sync {}
    }

    private func persist() {
        guard !isPrivate else { return }
        let snapshot = items
        let url = storageURL
        let data = try? Self.isoEncoder.encode(snapshot)
        ioQueue.async {
            if let data {
                try? data.write(to: url, options: .atomic)
                chmod(url.path, 0o600)
            }
        }
    }

    private static func load(from url: URL) -> [BookmarkItem] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard let decoded = try? isoDecoder.decode([BookmarkItem].self, from: data) else { return [] }
        let valid = decoded.filter { validateHTTPURL($0.url) != nil }
        return Array(valid.prefix(maxItems))
    }
}
