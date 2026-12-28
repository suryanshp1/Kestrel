import Foundation

/// Centralized application support path helper honoring `KESTREL_DATA_DIR`
/// (when set to an absolute path) so tests and isolated probes never collide
/// with a running user instance's `mcp.sock`, `mcp.token`, or profile data.
enum KestrelPaths {
    nonisolated static func resolveAppSupportDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fallbackHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let raw = environment["KESTREL_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return fallbackHome.appendingPathComponent("Library/Application Support/Kestrel", isDirectory: true)
    }

    nonisolated static var appSupportDirectory: URL {
        resolveAppSupportDirectory()
    }
}

/// Resolves the installed macOS Safari version once so WKWebView sends a standard
/// `Version/<X.Y> Safari/605.1.15` token (fixes Gmail, Google Workspace, WhatsApp Web, etc.)
/// while keeping per-Space `customUserAgent` overrides intact.
enum KestrelUserAgent {
    nonisolated static let fallbackSafariVersion = "18.6"
    private nonisolated static let safariInfoPlistPath = "/Applications/Safari.app/Contents/Info.plist"

    nonisolated static func parseSafariVersion(from plistDict: [String: Any]?) -> String {
        guard let raw = (plistDict?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.count <= 16,
              raw.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              !raw.hasPrefix("."),
              !raw.hasSuffix("."),
              !raw.contains("..") else {
            return fallbackSafariVersion
        }
        return raw
    }

    nonisolated static let safariVersion: String = {
        let dict = NSDictionary(contentsOfFile: safariInfoPlistPath) as? [String: Any]
        return parseSafariVersion(from: dict)
    }()

    nonisolated static let applicationNameForUserAgent: String = "Version/\(safariVersion) Safari/605.1.15"
}

enum AgentPolicy: String, Codable, CaseIterable, Sendable {
    case readonly = "readonly"
    case trusted = "trusted"
    case lockdown = "lockdown"

    var displayName: String {
        switch self {
        case .readonly: return "Read-only"
        case .trusted: return "Trusted"
        case .lockdown: return "Lockdown"
        }
    }
}

enum SplitLayout: Int, Sendable {
    case single = 1
    case dual = 2
    case quad = 4
}

struct SpaceModel: Identifiable, Codable, Sendable {
    let id: UUID
    var name: String
    var dataStoreID: UUID?   // nil => nonPersistent ephemeral Agent Sandbox
    var policy: AgentPolicy
    var isEphemeral: Bool
    var shieldEnabled: Bool
    var proxyTemplate: String? = nil
    var userAgentOverride: String? = nil
    var timezone: String? = nil
    var allowPrivateNetwork: Bool = false
    var badgeEmoji: String? = nil

    init(
        id: UUID,
        name: String,
        dataStoreID: UUID?,
        policy: AgentPolicy,
        isEphemeral: Bool,
        shieldEnabled: Bool,
        proxyTemplate: String? = nil,
        userAgentOverride: String? = nil,
        timezone: String? = nil,
        allowPrivateNetwork: Bool = false,
        badgeEmoji: String? = nil
    ) {
        self.id = id
        self.name = name
        self.dataStoreID = dataStoreID
        self.policy = policy
        self.isEphemeral = isEphemeral
        self.shieldEnabled = shieldEnabled
        self.proxyTemplate = proxyTemplate
        self.userAgentOverride = userAgentOverride
        self.timezone = timezone
        self.allowPrivateNetwork = allowPrivateNetwork
        self.badgeEmoji = badgeEmoji
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        dataStoreID = try c.decodeIfPresent(UUID.self, forKey: .dataStoreID)
        policy = try c.decode(AgentPolicy.self, forKey: .policy)
        isEphemeral = try c.decode(Bool.self, forKey: .isEphemeral)
        shieldEnabled = try c.decode(Bool.self, forKey: .shieldEnabled)
        proxyTemplate = try c.decodeIfPresent(String.self, forKey: .proxyTemplate)
        userAgentOverride = try c.decodeIfPresent(String.self, forKey: .userAgentOverride)
        timezone = try c.decodeIfPresent(String.self, forKey: .timezone)
        allowPrivateNetwork = try c.decodeIfPresent(Bool.self, forKey: .allowPrivateNetwork) ?? false
        badgeEmoji = try c.decodeIfPresent(String.self, forKey: .badgeEmoji)
    }

    var storeBadge: String {
        isEphemeral ? "ephemeral" : (dataStoreID?.uuidString.prefix(8).description ?? "default")
    }

    var identityBadges: [String] {
        var b: [String] = []
        if let p = proxyTemplate, !p.isEmpty { b.append("Proxy") }
        if let u = userAgentOverride, !u.isEmpty { b.append("Custom UA") }
        if let t = SpaceTimezonePolicy.validatedIdentifier(timezone) { b.append(t) }
        if allowPrivateNetwork { b.append("LAN dev") }
        return b
    }
}

enum SpaceProxyError: Error, Equatable, Sendable {
    case invalidSyntax
    case unsupportedScheme(String)
    case missingHost
    case invalidPort
    case missingEnvVar(String)
    case controlCharacters

    var userMessage: String {
        switch self {
        case .invalidSyntax:
            return "Proxy template must be a valid URL (for example http://user:${PROXY_PASS}@host:8080 or socks5://127.0.0.1:1080)."
        case .unsupportedScheme(let scheme):
            return "Unsupported proxy scheme '\(scheme)'. Use http, https, or socks5."
        case .missingHost:
            return "Proxy URL is missing a host."
        case .invalidPort:
            return "Proxy URL must include a valid port (1–65535)."
        case .missingEnvVar(let name):
            return "Environment variable '${\(name)}' is not set."
        case .controlCharacters:
            return "Proxy URL cannot contain control characters."
        }
    }
}

struct SpaceProxySpec: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case http
        case https
        case socks5
    }

    let kind: Kind
    let host: String
    let port: UInt16
    let username: String?
    let password: String?
}

/// Parses per-Space proxy templates with `${ENV_VAR}` interpolation without writing resolved
/// credentials to disk or logs.
enum SpaceProxyParser {
    nonisolated static func interpolateEnv(
        _ template: String,
        env: [String: String]
    ) -> Result<String, SpaceProxyError> {
        var result = ""
        result.reserveCapacity(template.count)
        var idx = template.startIndex
        while idx < template.endIndex {
            if template[idx] == "$",
               template.index(after: idx) < template.endIndex,
               template[template.index(after: idx)] == "{" {
                let nameStart = template.index(idx, offsetBy: 2)
                guard let closeIdx = template[nameStart...].firstIndex(of: "}") else {
                    return .failure(.invalidSyntax)
                }
                let varName = String(template[nameStart..<closeIdx])
                guard !varName.isEmpty,
                      varName.first.map({ $0.isLetter || $0 == "_" }) == true,
                      varName.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
                    return .failure(.invalidSyntax)
                }
                guard let value = env[varName], !value.isEmpty else {
                    return .failure(.missingEnvVar(varName))
                }
                result.append(value)
                idx = template.index(after: closeIdx)
                continue
            }
            result.append(template[idx])
            idx = template.index(after: idx)
        }
        return .success(result)
    }

    nonisolated static func parse(
        _ rawTemplate: String,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<SpaceProxySpec, SpaceProxyError> {
        guard !rawTemplate.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .failure(.controlCharacters)
        }
        let trimmed = rawTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.invalidSyntax) }
        let expanded: String
        switch interpolateEnv(trimmed, env: env) {
        case .success(let val): expanded = val
        case .failure(let err): return .failure(err)
        }
        guard !expanded.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .failure(.controlCharacters)
        }
        guard let components = URLComponents(string: expanded),
              let rawScheme = components.scheme?.lowercased() else {
            return .failure(.invalidSyntax)
        }
        let kind: SpaceProxySpec.Kind
        let defaultPort: Int
        switch rawScheme {
        case "http":
            kind = .http
            defaultPort = 8080
        case "https":
            kind = .https
            defaultPort = 443
        case "socks5", "socks5h":
            kind = .socks5
            defaultPort = 1080
        default:
            return .failure(.unsupportedScheme(rawScheme))
        }
        guard let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return .failure(.missingHost)
        }
        let rawPort = components.port ?? defaultPort
        guard rawPort >= 1 && rawPort <= 65535 else {
            return .failure(.invalidPort)
        }
        let username = components.user.flatMap { $0.isEmpty ? nil : $0 }
        let password = components.password.flatMap { $0.isEmpty ? nil : $0 }
        return .success(SpaceProxySpec(
            kind: kind,
            host: host,
            port: UInt16(rawPort),
            username: username,
            password: password
        ))
    }
}

enum SpaceTimezonePolicy {
    nonisolated static func validatedIdentifier(_ raw: String?) -> String? {
        guard let raw,
              !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        guard let tz = TimeZone(identifier: trimmed) else {
            return nil
        }
        return trimmed.uppercased() == "UTC" ? "UTC" : tz.identifier
    }
}

struct NetworkLogEntry: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let url: String
    let method: String
    let status: String
    let source: String
    let detail: String
    var tabID: UUID? = nil
}

struct ActionVerificationDelta: Sendable {
    let urlBefore: String
    let urlAfter: String
    let urlChanged: Bool
    let networkRequests: [[String: String]]
    let hasServerError: Bool

    var dictionary: [String: Any] {
        [
            "url_before": urlBefore,
            "url_after": urlAfter,
            "url_changed": urlChanged,
            "network_requests": networkRequests,
            "has_server_error": hasServerError,
        ]
    }
}

struct ConsoleLogEntry: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let level: String
    let message: String
    let source: String
    var tabID: UUID? = nil
}

struct ShieldBlockEntry: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let url: String
    let rule: String
    let layer: String
    let latencyUs: Double
}

struct WorkerRunRecord: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let urlCount: Int
    let zeroPaintOk: Int
    let visualPromoted: Int
    let blockedCount: Int
    let totalTokens: Int
    let wallTimeMs: Int
}

struct BrowserTabModel: Identifiable, Sendable {
    let id: UUID
    var spaceID: UUID
    var title: String
    var urlString: String
    var isPinned: Bool
    var isHibernated: Bool
    var isLockdown: Bool
    var isAgentOwned: Bool
    var parentTabID: UUID?
    var lastActiveAt: Date
    var blockedCount: Int
    var scrollY: Double = 0
    var isLoading: Bool = false
    var isPlayingAudio: Bool = false
    var isMuted: Bool = false
    var webMCPTools: [WebMCPTool]
    var browserContextID: String? = nil
}

struct WebMCPTool: Identifiable, Codable, Sendable {
    var id: String { name }
    let name: String
    let description: String
    let origin: String
    var readOnlyHint: Bool = false
    var schemaHash: String = ""
}

struct ApprovalRequest: Identifiable, Sendable {
    let id: UUID
    let action: String
    let targetDomain: String
    let payloadPreview: String
    let dataOrigin: String
    let riskLevel: String
    let completion: @MainActor @Sendable (Bool) -> Void
}

enum HandoffStatus: String, Sendable {
    case waiting
    case resolved
    case cancelled
}

struct HandoffState: Identifiable, Sendable {
    let id: UUID
    let tabID: UUID
    let url: String
    let reason: String
    let createdAt: Date
    var status: HandoffStatus
}

struct AgentEventRecord: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let actor: String
    let action: String
    let target: String
    let status: String
    let detail: String
    let tokensUsed: Int
    let owaspID: String?
    var originatingPrompt: String? = nil
    var approvedAt: String? = nil
}

struct RunDataAccessSummary: Sendable {
    var originsRead: Set<String> = []
    var keychainUsed: Bool = false
    var cookiesSpace: String? = nil
    var blockedActions: Int = 0

    var formattedSummary: String {
        let originLabel = originsRead.count == 1 ? "1 origin" : "\(originsRead.count) origins"
        let kc = keychainUsed ? " · Keychain used" : ""
        let sp = cookiesSpace.flatMap { $0.isEmpty ? nil : " · Space: \($0)" } ?? ""
        let blk = blockedActions > 0 ? " · \(blockedActions) blocked" : ""
        return "Access: \(originLabel)\(sp)\(kc)\(blk)"
    }
}

struct ShieldStatsDTO: Codable, Sendable {
    let raw_rule_count: Int
    let compiled_rule_count: Int
    let skipped_rule_count: Int
    let slot_count: Int
    let rules_hash: String?
    let max_capacity: Int
    let blocked_requests: UInt64
    let total_checks: UInt64
    let avg_lookup_us: Double
    let backend: String
}

struct UrlValidationDTO: Codable, Sendable {
    let allowed: Bool
    let normalized_url: String?
    let host: String?
    let scheme: String?
    let cleaned_tracking_count: Int
    let reason: String?
    let owasp_id: String?
}

struct ShieldCheckDTO: Codable, Sendable {
    let blocked: Bool
    let exception: String?
    let filter: String?
    let redirect: String?
    let latency_us: Double
}

struct CosmeticDTO: Codable, Sendable {
    let css: String
    let scriptlet_js: String
    let hide_selector_count: Int
}

struct HitlSheetDTO: Codable, Sendable {
    let action: String
    let target_domain: String
    let payload_preview: String
    let data_origin: String
    let risk_level: String
}

struct CamelDecisionDTO: Codable, Sendable {
    let allowed: Bool
    let requires_hitl: Bool
    let verdict: String
    let reason: String
    let owasp_id: String?
    let taint_detected: Bool
    let hitl_sheet: HitlSheetDTO?
}

struct DetectedBrowserDTO: Codable, Sendable {
    let id: String
    let name: String
    let profile_path: String
    let detected: Bool
    let estimated_items: Int
    let supports_spaces: Bool
}

struct ImportBookmarkDTO: Codable, Sendable {
    let title: String
    let url: String
    let folder: String
    let pinned: Bool
}

struct ImportResultDTO: Codable, Sendable {
    let browser_id: String
    let offline_verified: Bool
    let spaces: [String]
    let bookmarks: [ImportBookmarkDTO]
    let imported_count: Int
    let note: String
}

struct ExtensionAuditDTO: Codable, Sendable {
    let name: String
    let manifest_version: Int
    let compatible: Bool
    let curated_verified: Bool
    let unsupported_apis: [String]
    let warnings: [String]
    let permissions: [String]
    let recommendation: String
}

struct ProxyStartDTO: Codable, Sendable {
    let running: Bool
    let port: UInt16
    let host: String
    let token: String
    let profile: String
}

struct AuditVerifyDTO: Codable, Sendable {
    let valid: Bool
    let entry_count: Int
    let broken_at_id: String?
    let head_hash: String
}

struct AuditEntryDTO: Codable, Sendable {
    let id: String
    let timestamp: String
    let session_id: String
    let actor: String
    let action: String
    let target: String
    let status: String
    let detail: String
    let prev_hash: String
    let hash: String
}

struct AuditReadDTO: Codable, Sendable {
    let verify: AuditVerifyDTO
    let entries: [AuditEntryDTO]
}

enum DownloadStatus: String, Codable, Sendable {
    case inProgress = "in_progress"
    case completed = "completed"
    case failed = "failed"
    case cancelled = "cancelled"
}

struct DownloadItem: Identifiable, Codable, Sendable {
    let id: UUID
    var filename: String
    var sourceURL: String
    var destinationPath: String
    var mimeType: String?
    var receivedBytes: Int64
    var totalBytes: Int64
    var status: DownloadStatus
    var startedAt: Date
    var finishedAt: Date?
    var errorMessage: String?

    var progressFraction: Double? {
        guard totalBytes > 0 else { return nil }
        return max(0, min(1, Double(receivedBytes) / Double(totalBytes)))
    }

    var destinationURL: URL {
        URL(fileURLWithPath: destinationPath)
    }

    var fileExists: Bool {
        status == .completed && FileManager.default.fileExists(atPath: destinationPath)
    }

    @MainActor private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    @MainActor var formattedSize: String {
        let recv = Self.sizeFormatter.string(fromByteCount: max(0, receivedBytes))
        if status == .completed {
            return totalBytes > 0
                ? Self.sizeFormatter.string(fromByteCount: totalBytes)
                : recv
        }
        if totalBytes > 0 {
            let total = Self.sizeFormatter.string(fromByteCount: totalBytes)
            return "\(recv) / \(total)"
        }
        return recv
    }

    var statusLabel: String {
        switch status {
        case .inProgress:
            if let frac = progressFraction {
                return "\(Int((frac * 100).rounded()))%"
            }
            return "Downloading"
        case .completed: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    @MainActor func toPayloadDictionary(checkFileExists: Bool = true) -> [String: Any] {
        let exists = checkFileExists ? fileExists : (status == .completed)
        var dict: [String: Any] = [
            "id": id.uuidString,
            "filename": filename,
            "sourceURL": sourceURL,
            "destinationPath": destinationPath,
            "receivedBytes": receivedBytes,
            "totalBytes": totalBytes,
            "status": status.rawValue,
            "statusLabel": statusLabel,
            "formattedSize": formattedSize,
            "fileExists": exists,
            "startedAt": KestrelCoreBridge.isoTimestamp(startedAt),
        ]
        if let mimeType { dict["mimeType"] = mimeType }
        if let progressFraction { dict["progress"] = progressFraction }
        if let finishedAt { dict["finishedAt"] = KestrelCoreBridge.isoTimestamp(finishedAt) }
        if let errorMessage { dict["errorMessage"] = errorMessage }
        return dict
    }
}

enum SearchEnginePreset: String, Codable, CaseIterable, Sendable {
    case duckduckgo
    case brave
    case kagi
    case startpage
    case google
    case custom

    var displayName: String {
        switch self {
        case .duckduckgo: return "DuckDuckGo"
        case .brave: return "Brave Search"
        case .kagi: return "Kagi"
        case .startpage: return "Startpage"
        case .google: return "Google"
        case .custom: return "Custom"
        }
    }

    var urlTemplate: String? {
        switch self {
        case .duckduckgo: return "https://duckduckgo.com/?q=%s"
        case .brave: return "https://search.brave.com/search?q=%s"
        case .kagi: return "https://kagi.com/search?q=%s"
        case .startpage: return "https://www.startpage.com/sp/search?query=%s"
        case .google: return "https://www.google.com/search?q=%s"
        case .custom: return nil
        }
    }
}

struct SearchEngineConfig: Codable, Equatable, Sendable {
    var preset: SearchEnginePreset = .duckduckgo
    var customTemplate: String = ""

    init(preset: SearchEnginePreset = .duckduckgo, customTemplate: String = "") {
        self.preset = preset
        self.customTemplate = customTemplate
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawPreset = try c.decodeIfPresent(String.self, forKey: .preset) ?? ""
        self.preset = SearchEnginePreset(rawValue: rawPreset) ?? .duckduckgo
        self.customTemplate = try c.decodeIfPresent(String.self, forKey: .customTemplate) ?? ""
    }

    nonisolated private static let explicitSchemes: [String] = [
        "kestrel://", "about:", "http://", "https://",
        "file://", "javascript:", "data:", "vbscript:"
    ]

    nonisolated static func containsControlCharacters(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    nonisolated static func validateCustomTemplate(_ raw: String) -> String? {
        guard !containsControlCharacters(raw) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace }) else {
            return nil
        }
        guard trimmed.range(of: "https://", options: [.anchored, .caseInsensitive]) != nil else {
            return nil
        }
        let normalized = "https://" + trimmed.dropFirst("https://".count)
        let afterScheme = normalized.dropFirst("https://".count)
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        let remainder = afterScheme[authorityEnd...]
        guard !authority.isEmpty,
              !authority.contains("@"),
              !authority.contains("%s"),
              remainder.contains("%s") else {
            return nil
        }
        // Substitute %s with an ASCII placeholder because URLComponents rejects raw %s as invalid percent-encoding.
        let probe = normalized.replacingOccurrences(of: "%s", with: "kestrelquery")
        guard let comps = URLComponents(string: probe),
              comps.scheme?.lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host,
              !host.isEmpty else {
            return nil
        }
        return normalized
    }

    nonisolated var activeTemplate: String {
        if preset == .custom, let valid = Self.validateCustomTemplate(customTemplate) {
            return valid
        }
        return preset.urlTemplate ?? SearchEnginePreset.duckduckgo.urlTemplate!
    }

    nonisolated var activeDisplayName: String {
        if preset == .custom, Self.validateCustomTemplate(customTemplate) == nil {
            return SearchEnginePreset.duckduckgo.displayName
        }
        return preset.displayName
    }

    nonisolated func sanitized() -> SearchEngineConfig {
        let validCustom = Self.validateCustomTemplate(customTemplate) ?? ""
        if preset == .custom && validCustom.isEmpty {
            return SearchEngineConfig(preset: .duckduckgo, customTemplate: "")
        }
        return SearchEngineConfig(preset: preset, customTemplate: validCustom)
    }

    nonisolated func searchURL(for query: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?/")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        return activeTemplate.replacingOccurrences(of: "%s", with: encoded)
    }

    nonisolated func resolve(input: String) -> String {
        guard !Self.containsControlCharacters(input) else { return input }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let lower = trimmed.lowercased()
        if Self.explicitSchemes.contains(where: { lower.hasPrefix($0) }) {
            return trimmed
        }
        if !trimmed.contains(" ") && (lower == "localhost" || lower.hasPrefix("localhost:") || lower.hasPrefix("localhost/")) {
            return "http://\(trimmed)"
        }
        if !trimmed.contains(" ") && trimmed.contains(".") {
            return trimmed
        }
        return searchURL(for: trimmed)
    }

    func toPayloadDictionary() -> [String: Any] {
        [
            "preset": preset.rawValue,
            "customTemplate": customTemplate,
            "displayName": activeDisplayName,
            "presets": SearchEnginePreset.allCases.map { p -> [String: String] in
                [
                    "id": p.rawValue,
                    "name": p.displayName,
                    "template": p.urlTemplate ?? ""
                ]
            }
        ]
    }
}
