import Foundation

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
        allowPrivateNetwork: Bool = false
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
    }

    var storeBadge: String {
        isEphemeral ? "ephemeral" : (dataStoreID?.uuidString.prefix(8).description ?? "default")
    }

    var identityBadges: [String] {
        var b: [String] = []
        if let p = proxyTemplate, !p.isEmpty { b.append("Proxy") }
        if let u = userAgentOverride, !u.isEmpty { b.append("Custom UA") }
        if let t = timezone, !t.isEmpty { b.append(t) }
        if allowPrivateNetwork { b.append("LAN dev") }
        return b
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
}

struct WebMCPTool: Identifiable, Codable, Sendable {
    var id: String { name }
    let name: String
    let description: String
    let origin: String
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

    var formattedSize: String {
        let recv = ByteCountFormatter.string(fromByteCount: max(0, receivedBytes), countStyle: .file)
        if status == .completed {
            return totalBytes > 0
                ? ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                : recv
        }
        if totalBytes > 0 {
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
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

    func toPayloadDictionary() -> [String: Any] {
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
            "fileExists": fileExists,
            "startedAt": ISO8601DateFormatter().string(from: startedAt),
        ]
        if let mimeType { dict["mimeType"] = mimeType }
        if let progressFraction { dict["progress"] = progressFraction }
        if let finishedAt { dict["finishedAt"] = ISO8601DateFormatter().string(from: finishedAt) }
        if let errorMessage { dict["errorMessage"] = errorMessage }
        return dict
    }
}
