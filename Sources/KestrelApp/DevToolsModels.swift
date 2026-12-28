import Foundation

enum DevToolsTab: Int, CaseIterable, Sendable {
    case elements = 0
    case console = 1
    case network = 2
    case page = 3

    var title: String {
        switch self {
        case .elements: return "Elements"
        case .console: return "Console"
        case .network: return "Network"
        case .page: return "Page"
        }
    }
}

struct DevToolsBoxMetrics: Codable, Equatable, Sendable {
    let width: Double
    let height: Double
    let marginTop: Double
    let marginRight: Double
    let marginBottom: Double
    let marginLeft: Double
    let borderTop: Double
    let borderRight: Double
    let borderBottom: Double
    let borderLeft: Double
    let paddingTop: Double
    let paddingRight: Double
    let paddingBottom: Double
    let paddingLeft: Double

    static let zero = DevToolsBoxMetrics(
        width: 0, height: 0,
        marginTop: 0, marginRight: 0, marginBottom: 0, marginLeft: 0,
        borderTop: 0, borderRight: 0, borderBottom: 0, borderLeft: 0,
        paddingTop: 0, paddingRight: 0, paddingBottom: 0, paddingLeft: 0
    )
}

struct DevToolsAttribute: Codable, Equatable, Sendable {
    let name: String
    let value: String
}

struct DevToolsNodeSummary: Codable, Equatable, Sendable {
    let nodeId: Int
    let tag: String
    let id: String
    let classes: [String]
    let textPreview: String
    let childCount: Int
    let depth: Int
    let selector: String
    let isSelected: Bool
}

struct DevToolsStyleEntry: Codable, Equatable, Sendable {
    let property: String
    let value: String
}

struct DevToolsInspectedElement: Codable, Equatable, Sendable {
    let found: Bool
    let nodeId: Int?
    let tag: String
    let id: String
    let classes: [String]
    let selector: String
    let outerHTMLPreview: String
    let textPreview: String
    let role: String
    let accessibleName: String
    let kestrelRef: String
    let attributes: [DevToolsAttribute]
    let box: DevToolsBoxMetrics
    let styles: [DevToolsStyleEntry]
    let tree: [DevToolsNodeSummary]
    let breadcrumbs: [String]
}

struct DevToolsResourceEntry: Codable, Equatable, Sendable {
    let url: String
    let name: String
    let type: String
    let method: String
    let status: String
    let startTimeMs: Double
    let durationMs: Double
    let transferBytes: Int64
    let decodedBytes: Int64
    let blocked: Bool
    let rule: String
}

struct DevToolsStorageItem: Codable, Equatable, Sendable {
    let key: String
    let length: Int
    let preview: String
}

struct DevToolsPageSnapshot: Codable, Equatable, Sendable {
    let url: String
    let title: String
    let viewportWidth: Int
    let viewportHeight: Int
    let devicePixelRatio: Double
    let domNodes: Int
    let scriptCount: Int
    let styleCount: Int
    let imageCount: Int
    let loadTimeMs: Double
    let readyState: String
    let localStorage: [DevToolsStorageItem]
    let sessionStorage: [DevToolsStorageItem]
    let cookieNames: [String]
}

enum DevToolsPageSection: Int, CaseIterable, Sendable {
    case overview = 0
    case headers = 1
    case cookies = 2

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .headers: return "Headers"
        case .cookies: return "Cookies"
        }
    }
}

struct DevToolsResponseHeaders: Equatable, Sendable {
    let url: String
    let statusCode: Int
    let headers: [DevToolsAttribute]
}

struct DevToolsCookieEntry: Equatable, Sendable {
    let name: String
    let value: String
    let domain: String
    let path: String
    let isSecure: Bool
    let isHTTPOnly: Bool
    let isSessionOnly: Bool
    let sameSite: String
    let expiresAt: Date?

    var flagsSummary: String {
        var flags: [String] = []
        if isSecure { flags.append("Secure") }
        if isHTTPOnly { flags.append("HttpOnly") }
        if !sameSite.isEmpty { flags.append("SameSite=\(sameSite)") }
        if isSessionOnly { flags.append("Session") }
        return flags.isEmpty ? "—" : flags.joined(separator: " · ")
    }
}

enum DevToolsNetworkFilter: Int, CaseIterable, Sendable {
    case all = 0
    case blocked = 1
    case fetchXHR = 2
    case code = 3
    case media = 4

    var label: String {
        switch self {
        case .all: return "All"
        case .blocked: return "Blocked"
        case .fetchXHR: return "Fetch/XHR"
        case .code: return "JS/CSS"
        case .media: return "Media"
        }
    }

    func matches(_ entry: DevToolsResourceEntry) -> Bool {
        let t = entry.type.lowercased()
        switch self {
        case .all:
            return true
        case .blocked:
            return entry.blocked
        case .fetchXHR:
            return t == "fetch" || t == "xmlhttprequest" || t == "xhr" || t == "beacon"
        case .code:
            return t == "script" || t == "link" || t == "css" || t == "stylesheet" || t == "document" || t == "navigation"
        case .media:
            return t == "img" || t == "image" || t == "font" || t == "video" || t == "audio" || t == "media"
        }
    }
}

enum DevToolsFormat {
    nonisolated static func bytes(_ count: Int64) -> String {
        guard count > 0 else { return "—" }
        if count < 1024 { return "\(count) B" }
        let kb = Double(count) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.2f MB", kb / 1024.0)
    }

    nonisolated static func duration(_ ms: Double) -> String {
        guard ms > 0 else { return "—" }
        if ms < 1.0 { return String(format: "%.2f ms", ms) }
        if ms < 1000.0 { return String(format: "%.0f ms", ms) }
        return String(format: "%.2f s", ms / 1000.0)
    }

    nonisolated static func boxValue(_ val: Double) -> String {
        let rounded = val.rounded()
        if rounded == 0 { return "–" }
        if abs(val - rounded) < 0.05 { return String(Int(rounded)) }
        return String(format: "%.1f", val)
    }

    nonisolated static func displayResourceName(from urlString: String) -> String {
        guard let u = URL(string: urlString) else {
            return String(urlString.suffix(48))
        }
        let last = u.lastPathComponent
        if !last.isEmpty && last != "/" {
            return last
        }
        return u.host ?? urlString
    }

    /// Safe cURL stub that intentionally omits cookies, Authorization headers, and request bodies.
    nonisolated static func safeCurlStub(url: String, method: String) -> String {
        let m = method.isEmpty ? "GET" : method.uppercased()
        let escapedURL = url.replacingOccurrences(of: "'", with: "'\\''")
        return "curl -i -X \(m) '\(escapedURL)'"
    }

    /// Strips query/fragment/credentials for matching Resource Timing URLs with status-only network events.
    private nonisolated static func normalizedMatchKey(for rawURL: String) -> String {
        guard var comps = URLComponents(string: rawURL) else {
            return rawURL.components(separatedBy: "?").first ?? rawURL
        }
        comps.user = nil
        comps.password = nil
        comps.query = nil
        comps.fragment = nil
        return comps.string ?? rawURL
    }

    /// Merges zero-overhead Resource Timing entries with Kestrel's shield-blocked & fetch/XHR status events.
    /// When WebKit omits `PerformanceResourceTiming.responseStatus` ("—"), enriches matching entries
    /// with the real HTTP status captured by Kestrel's status-only `fetch`/`XHR` hook.
    nonisolated static func mergeNetworkEntries(
        resources: [DevToolsResourceEntry],
        shieldBlocks: [ShieldBlockEntry],
        liveEvents: [NetworkLogEntry]
    ) -> [DevToolsResourceEntry] {
        var liveByURL: [String: [NetworkLogEntry]] = [:]
        for ev in liveEvents where ev.status != "blocked" {
            let key = normalizedMatchKey(for: ev.url)
            liveByURL[key, default: []].append(ev)
        }

        var consumedLiveIDs = Set<UUID>()
        var merged: [DevToolsResourceEntry] = resources.map { res in
            guard !res.blocked else { return res }
            let key = normalizedMatchKey(for: res.url)
            if (res.status == "—" || res.status.isEmpty),
               let candidates = liveByURL[key],
               let match = candidates.first(where: { !consumedLiveIDs.contains($0.id) }) {
                consumedLiveIDs.insert(match.id)
                return DevToolsResourceEntry(
                    url: res.url,
                    name: res.name,
                    type: res.type,
                    method: match.method,
                    status: match.status,
                    startTimeMs: res.startTimeMs,
                    durationMs: res.durationMs,
                    transferBytes: res.transferBytes,
                    decodedBytes: res.decodedBytes,
                    blocked: false,
                    rule: res.rule
                )
            }
            return res
        }

        var seenBlocked = Set<String>()
        for block in shieldBlocks {
            let key = "\(block.url)|\(block.rule)"
            guard seenBlocked.insert(key).inserted else { continue }
            merged.append(DevToolsResourceEntry(
                url: block.url,
                name: displayResourceName(from: block.url),
                type: block.layer,
                method: "GET",
                status: "blocked",
                startTimeMs: 0,
                durationMs: block.latencyUs / 1000.0,
                transferBytes: 0,
                decodedBytes: 0,
                blocked: true,
                rule: block.rule
            ))
        }

        let existingKeys = Set(merged.map { "\(normalizedMatchKey(for: $0.url))|\($0.method)|\($0.status)" })
        for ev in liveEvents where ev.status != "blocked" && !consumedLiveIDs.contains(ev.id) {
            let key = "\(normalizedMatchKey(for: ev.url))|\(ev.method)|\(ev.status)"
            if !existingKeys.contains(key) {
                merged.append(DevToolsResourceEntry(
                    url: ev.url,
                    name: displayResourceName(from: ev.url),
                    type: ev.source,
                    method: ev.method,
                    status: ev.status,
                    startTimeMs: 0,
                    durationMs: 0,
                    transferBytes: 0,
                    decodedBytes: 0,
                    blocked: false,
                    rule: ev.detail
                ))
            }
        }
        return merged
    }

    static func isSensitiveHeader(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "set-cookie"
            || lower == "cookie"
            || lower == "authorization"
            || lower == "proxy-authorization"
            || lower == "x-api-key"
            || lower == "x-auth-token"
    }

    static func maskSecret(_ value: String, revealed: Bool) -> String {
        if revealed { return value }
        return value.isEmpty ? "" : "••••••••"
    }

    static func cookieMatchesHost(cookieDomain: String, pageHost: String) -> Bool {
        let cleanCookie = cookieDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanHost = pageHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanCookie.isEmpty, !cleanHost.isEmpty else { return false }
        let normalized = cleanCookie.hasPrefix(".") ? String(cleanCookie.dropFirst()) : cleanCookie
        return cleanHost == normalized || cleanHost.hasSuffix(".\(normalized)")
    }
}
