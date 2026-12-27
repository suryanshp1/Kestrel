import Foundation

/// Enterprise MDM managed preference reader (PRD FR-13).
/// Supports Jamf/Kandji `.plist` profiles under `dev.kestrel.browser`.
struct MDMPolicy: Sendable {
    let disableAgentMode: Bool
    let forceDLP: Bool
    let allowedDomains: [String]
    let minPolicy: AgentPolicy?
    let hibernationMinutes: Int
    let disableAuditClear: Bool
    let maxCacheRetentionDays: Int?

    static func current() -> MDMPolicy {
        let defaults = UserDefaults.standard
        let disableAgent = defaults.bool(forKey: "KestrelDisableAgentMode")
        let forceDLP = defaults.bool(forKey: "KestrelForceDLP")
        let allowed = defaults.stringArray(forKey: "KestrelAllowedDomains") ?? []
        let minPolRaw = defaults.string(forKey: "KestrelMinPolicy")
        let minPol = minPolRaw.flatMap(AgentPolicy.init(rawValue:))
        let hibMin = defaults.object(forKey: "KestrelHibernationMinutes") as? Int ?? 15
        let disableAuditClear = defaults.bool(forKey: "KestrelDisableAuditClear")
        let maxCacheDays = (defaults.object(forKey: "KestrelMaxCacheRetentionDays") as? Int).map { max(1, $0) }
        return MDMPolicy(
            disableAgentMode: disableAgent,
            forceDLP: forceDLP,
            allowedDomains: allowed,
            minPolicy: minPol,
            hibernationMinutes: max(1, hibMin),
            disableAuditClear: disableAuditClear,
            maxCacheRetentionDays: maxCacheDays
        )
    }

    var isManaged: Bool {
        disableAgentMode || forceDLP || !allowedDomains.isEmpty || minPolicy != nil || disableAuditClear || maxCacheRetentionDays != nil
    }
}
