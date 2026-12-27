import Foundation
import WebKit

struct AuditPruneDTO: Codable, Sendable {
    let pruned_entries: Int
    let kept_entries: Int
    let reclaimed_bytes: UInt64
    let prior_head_hash: String
    let new_head_hash: String
}

struct RustStorageStatsDTO: Codable, Sendable {
    let audit_bytes: UInt64
    let filter_cache_bytes: UInt64
    let custom_rules_bytes: UInt64
    let audit_path: String
}

struct FilterClearDTO: Codable, Sendable {
    let removed_files: Int
    let reclaimed_bytes: UInt64
}

struct DataRetentionPolicy: Codable, Equatable, Sendable {
    var autoCleanEnabled: Bool = true
    var cacheRetentionDays: Int = 7          // 0 = Off; safe to auto-sweep without logging out
    var downloadHistoryDays: Int = 14        // 0 = Off; metadata only (never deletes files)
    var auditRetentionDays: Int = 14         // 0 = Off; byte cap still enforced
    var auditMaxBytes: UInt64 = 10 * 1024 * 1024
    var idleSiteDataDays: Int = 0            // 0 = Off by default (never unexpectedly log users out)
    var clearLogsOnQuit: Bool = false
    var historyRetentionDays: Int = 90       // 0 = Off; bounds persisted history age

    func clamped(mdmMaxCacheDays: Int? = nil) -> DataRetentionPolicy {
        var copy = self
        var cacheMax = 90
        if let mdmMax = mdmMaxCacheDays {
            cacheMax = min(cacheMax, max(1, mdmMax))
            if copy.cacheRetentionDays == 0 || copy.cacheRetentionDays > cacheMax {
                copy.cacheRetentionDays = cacheMax
            }
        }
        copy.cacheRetentionDays = max(0, min(cacheMax, copy.cacheRetentionDays))
        copy.downloadHistoryDays = max(0, min(365, copy.downloadHistoryDays))
        copy.auditRetentionDays = max(0, min(365, copy.auditRetentionDays))
        copy.auditMaxBytes = max(1_048_576, min(100 * 1024 * 1024, copy.auditMaxBytes))
        copy.idleSiteDataDays = max(0, min(365, copy.idleSiteDataDays))
        copy.historyRetentionDays = max(0, min(365, copy.historyRetentionDays))
        return copy
    }

    func toPayloadDictionary() -> [String: Any] {
        [
            "autoCleanEnabled": autoCleanEnabled,
            "cacheRetentionDays": cacheRetentionDays,
            "downloadHistoryDays": downloadHistoryDays,
            "auditRetentionDays": auditRetentionDays,
            "auditMaxBytes": auditMaxBytes,
            "idleSiteDataDays": idleSiteDataDays,
            "clearLogsOnQuit": clearLogsOnQuit,
            "historyRetentionDays": historyRetentionDays,
        ]
    }
}

extension DataRetentionPolicy {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = DataRetentionPolicy()
        self.autoCleanEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoCleanEnabled) ?? def.autoCleanEnabled
        self.cacheRetentionDays = try c.decodeIfPresent(Int.self, forKey: .cacheRetentionDays) ?? def.cacheRetentionDays
        self.downloadHistoryDays = try c.decodeIfPresent(Int.self, forKey: .downloadHistoryDays) ?? def.downloadHistoryDays
        self.auditRetentionDays = try c.decodeIfPresent(Int.self, forKey: .auditRetentionDays) ?? def.auditRetentionDays
        self.auditMaxBytes = try c.decodeIfPresent(UInt64.self, forKey: .auditMaxBytes) ?? def.auditMaxBytes
        self.idleSiteDataDays = try c.decodeIfPresent(Int.self, forKey: .idleSiteDataDays) ?? def.idleSiteDataDays
        self.clearLogsOnQuit = try c.decodeIfPresent(Bool.self, forKey: .clearLogsOnQuit) ?? def.clearLogsOnQuit
        self.historyRetentionDays = try c.decodeIfPresent(Int.self, forKey: .historyRetentionDays) ?? def.historyRetentionDays
    }
}

enum ClearTimeRange: String, Codable, CaseIterable, Sendable {
    case lastHour
    case last24Hours
    case last7Days
    case allTime

    func cutoffDate(now: Date = Date()) -> Date {
        switch self {
        case .lastHour: return now.addingTimeInterval(-3600)
        case .last24Hours: return now.addingTimeInterval(-86_400)
        case .last7Days: return now.addingTimeInterval(-7 * 86_400)
        case .allTime: return .distantPast
        }
    }

    var displayName: String {
        switch self {
        case .lastHour: return "last hour"
        case .last24Hours: return "last 24 hours"
        case .last7Days: return "last 7 days"
        case .allTime: return "all time"
        }
    }
}

struct ClearDataRequest: Codable, Sendable {
    var range: ClearTimeRange = .allTime
    var allProfiles: Bool = false
    var caches: Bool = true
    var runtimeLogsAndClosedTabs: Bool = true
    var downloadHistory: Bool = false
    var siteDataAndCookies: Bool = false
    var auditLog: Bool = false
    var downloadedFilters: Bool = false
    var history: Bool = false
}

extension ClearDataRequest {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = ClearDataRequest()
        self.range = try c.decodeIfPresent(ClearTimeRange.self, forKey: .range) ?? def.range
        self.allProfiles = try c.decodeIfPresent(Bool.self, forKey: .allProfiles) ?? def.allProfiles
        self.caches = try c.decodeIfPresent(Bool.self, forKey: .caches) ?? def.caches
        self.runtimeLogsAndClosedTabs = try c.decodeIfPresent(Bool.self, forKey: .runtimeLogsAndClosedTabs) ?? def.runtimeLogsAndClosedTabs
        self.downloadHistory = try c.decodeIfPresent(Bool.self, forKey: .downloadHistory) ?? def.downloadHistory
        self.siteDataAndCookies = try c.decodeIfPresent(Bool.self, forKey: .siteDataAndCookies) ?? def.siteDataAndCookies
        self.auditLog = try c.decodeIfPresent(Bool.self, forKey: .auditLog) ?? def.auditLog
        self.downloadedFilters = try c.decodeIfPresent(Bool.self, forKey: .downloadedFilters) ?? def.downloadedFilters
        self.history = try c.decodeIfPresent(Bool.self, forKey: .history) ?? def.history
    }
}

struct StorageUsageSnapshot: Sendable {
    var webCacheBytes: UInt64 = 0
    var downloadsMetaBytes: UInt64 = 0
    var downloadsCount: Int = 0
    var historyCount: Int = 0
    var auditBytes: UInt64 = 0
    var filterCacheBytes: UInt64 = 0
    var customRulesBytes: UInt64 = 0
    var staleRuleListCount: Int = 0
    var recentlyClosedCount: Int = 0
    var runtimeLogCount: Int = 0
    var originIndexCount: Int = 0
    var lastCacheSweepAt: Date? = nil
    var lastAutoCleanAt: Date? = nil

    func toPayloadDictionary(policy: DataRetentionPolicy, disableAuditClear: Bool, isPrivate: Bool) -> [String: Any] {
        let totalBytes = webCacheBytes + downloadsMetaBytes + auditBytes + filterCacheBytes
        return [
            "webCacheBytes": webCacheBytes,
            "downloadsMetaBytes": downloadsMetaBytes,
            "downloadsCount": downloadsCount,
            "historyCount": historyCount,
            "auditBytes": auditBytes,
            "filterCacheBytes": filterCacheBytes,
            "customRulesBytes": customRulesBytes,
            "totalReclaimableBytes": totalBytes,
            "staleRuleListCount": staleRuleListCount,
            "recentlyClosedCount": recentlyClosedCount,
            "runtimeLogCount": runtimeLogCount,
            "originIndexCount": originIndexCount,
            "lastCacheSweepAt": lastCacheSweepAt.map { KestrelCoreBridge.isoTimestamp($0) } as Any,
            "lastAutoCleanAt": lastAutoCleanAt.map { KestrelCoreBridge.isoTimestamp($0) } as Any,
            "policy": policy.toPayloadDictionary(),
            "disableAuditClear": disableAuditClear,
            "isPrivate": isPrivate,
        ]
    }
}

struct DataClearResult: Sendable {
    var clearedCachesStores: Int = 0
    var clearedSiteDataStores: Int = 0
    var expiredSiteRecords: Int = 0
    var clearedDownloads: Int = 0
    var clearedHistory: Int = 0
    var prunedAuditEntries: Int = 0
    var removedFilterFiles: Int = 0
    var removedStaleRuleLists: Int = 0
    var clearedRuntimeLogs: Bool = false
    var reclaimedBytes: UInt64 = 0
    var auditBlockedByMDM: Bool = false

    func formattedSummary(prefix: String = "Cleaned") -> String {
        var parts: [String] = []
        if clearedCachesStores > 0 { parts.append("caches (\(clearedCachesStores) profile\(clearedCachesStores == 1 ? "" : "s"))") }
        if clearedSiteDataStores > 0 { parts.append("cookies & site data") }
        if expiredSiteRecords > 0 { parts.append("\(expiredSiteRecords) idle site\(expiredSiteRecords == 1 ? "" : "s")") }
        if clearedRuntimeLogs { parts.append("closed tabs & logs") }
        if clearedHistory > 0 { parts.append("\(clearedHistory) history entr\(clearedHistory == 1 ? "y" : "ies")") }
        if clearedDownloads > 0 { parts.append("\(clearedDownloads) download entr\(clearedDownloads == 1 ? "y" : "ies")") }
        if prunedAuditEntries > 0 { parts.append("\(prunedAuditEntries) audit entr\(prunedAuditEntries == 1 ? "y" : "ies")") }
        if removedFilterFiles > 0 { parts.append("\(removedFilterFiles) filter cache\(removedFilterFiles == 1 ? "" : "s")") }
        if removedStaleRuleLists > 0 { parts.append("\(removedStaleRuleLists) stale rule slot\(removedStaleRuleLists == 1 ? "" : "s")") }
        if auditBlockedByMDM { parts.append("audit log locked by MDM") }
        guard !parts.isEmpty else { return "Everything is already clean." }
        let bytesText = reclaimedBytes > 0 ? " (~\(DataMaintenanceService.formatBytes(reclaimedBytes)) freed)" : ""
        return "\(prefix): " + parts.joined(separator: ", ") + bytesText + "."
    }
}

/// Lightweight, zero-dependency retention & cleanup coordinator.
/// - Safe caches, download metadata, stale WebKit rule bytecode, and hash-chained audit logs
///   stay bounded automatically on a coalesced 24h schedule (zero polling daemons).
/// - Cookies and site storage are NEVER wiped automatically unless the user opts in via `idleSiteDataDays`.
@MainActor
final class DataMaintenanceService {
    nonisolated static let maxOriginIndexEntries = 2_000
    static let safeCacheDataTypes: Set<String> = [
        WKWebsiteDataTypeDiskCache,
        WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeFetchCache,
        WKWebsiteDataTypeOfflineWebApplicationCache,
    ]
    static let siteStorageDataTypes: Set<String> = [
        WKWebsiteDataTypeCookies,
        WKWebsiteDataTypeLocalStorage,
        WKWebsiteDataTypeSessionStorage,
        WKWebsiteDataTypeIndexedDBDatabases,
        WKWebsiteDataTypeWebSQLDatabases,
        WKWebsiteDataTypeServiceWorkerRegistrations,
    ]

    private struct PersistedRetentionFile: Codable {
        var policy: DataRetentionPolicy
        var lastCacheSweepAt: TimeInterval?
        var lastAutoCleanAt: TimeInterval?
    }

    let isPrivate: Bool
    weak var store: BrowserStore?
    private(set) var policy: DataRetentionPolicy
    private(set) var lastCacheSweepAt: Date?
    private(set) var lastAutoCleanAt: Date?
    private var originAccess: [String: TimeInterval] = [:]
    private var originIndexDirty = false

    private var startupTask: Task<Void, Never>?
    private var maintenanceTimer: Timer?
    private var pendingOriginSave: DispatchWorkItem?
    private let ioQueue = DispatchQueue(label: "dev.kestrel.data-maintenance", qos: .utility)

    private static var supportDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kestrel")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var retentionURL: URL { supportDir.appendingPathComponent("retention.json") }
    private static var originAccessURL: URL { supportDir.appendingPathComponent("origin_access.json") }

    init(isPrivate: Bool, mdm: MDMPolicy) {
        self.isPrivate = isPrivate
        if !isPrivate, let loaded = Self.loadRetentionFile() {
            self.policy = loaded.policy.clamped(mdmMaxCacheDays: mdm.maxCacheRetentionDays)
            self.lastCacheSweepAt = loaded.lastCacheSweepAt.map { Date(timeIntervalSince1970: $0) }
            self.lastAutoCleanAt = loaded.lastAutoCleanAt.map { Date(timeIntervalSince1970: $0) }
        } else {
            self.policy = DataRetentionPolicy().clamped(mdmMaxCacheDays: mdm.maxCacheRetentionDays)
        }
        if !isPrivate && self.policy.idleSiteDataDays > 0 {
            self.originAccess = Self.loadOriginAccess()
        }
    }

    // MARK: - Policy & Scheduling

    func updatePolicy(_ next: DataRetentionPolicy) {
        let clamped = next.clamped(mdmMaxCacheDays: store?.mdm.maxCacheRetentionDays)
        let enabledOriginTracking = clamped.idleSiteDataDays > 0 && policy.idleSiteDataDays == 0
        policy = clamped
        if enabledOriginTracking && !isPrivate && originAccess.isEmpty {
            originAccess = Self.loadOriginAccess()
        } else if clamped.idleSiteDataDays == 0 {
            originAccess.removeAll()
            originIndexDirty = false
        }
        saveRetentionFile()
        store?.markDirty(.data)
    }

    func startScheduler() {
        guard !isPrivate else { return }
        stopScheduler()
        // Defer first sweep by 5s so cold launch stays instantaneous.
        startupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            _ = await self.runAutoRetentionIfDue(force: false)
        }
        // Coalesced daily sweep (App Nap friendly).
        let timer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = await self?.runAutoRetentionIfDue(force: false)
            }
        }
        timer.tolerance = 3_600
        maintenanceTimer = timer
    }

    func stopScheduler() {
        startupTask?.cancel()
        startupTask = nil
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
        if !isPrivate && originIndexDirty {
            saveOriginAccess(sync: true)
        }
    }

    func runQuitCleanupIfNeeded() {
        guard !isPrivate else { return }
        if policy.clearLogsOnQuit {
            store?.clearRuntimeLogs()
            store?.clearRecentlyClosed()
        }
        stopScheduler()
    }

    // MARK: - Opt-in Origin Access Tracking (only active when idleSiteDataDays > 0)

    func recordOriginVisit(urlString: String, now: Date = Date()) {
        guard !isPrivate, policy.idleSiteDataDays > 0 else { return }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else { return }
        originAccess[host] = now.timeIntervalSince1970
        if originAccess.count > Self.maxOriginIndexEntries {
            originAccess = Self.trimOriginAccess(originAccess, maxEntries: Self.maxOriginIndexEntries)
        }
        originIndexDirty = true
        scheduleOriginAccessSave()
    }

    // MARK: - Measurements

    func measureUsage() async -> StorageUsageSnapshot {
        let storeRef = store
        let downloadsBytes = storeRef?.downloadManager.historyFileBytes ?? 0
        let downloadsCount = storeRef?.downloadManager.items.count ?? 0
        let historyCount = storeRef?.historyStore.items.count ?? 0
        let closedCount = storeRef?.recentlyClosed.count ?? 0
        let logCount = storeRef?.totalRuntimeLogCount ?? 0
        let currentHash = storeRef?.latestShieldStats.rules_hash
        let originCount = originAccess.count
        let lastSweep = lastCacheSweepAt
        let lastAuto = lastAutoCleanAt

        let diskStats = await Task.detached(priority: .utility) { () -> (RustStorageStatsDTO, UInt64) in
            let rust = KestrelCoreBridge.storageStats()
            let cacheBytes = Self.appCacheDirectoryBytes()
            return (rust, cacheBytes)
        }.value

        let staleCount = await Self.countStaleRuleLists(keepingHash: currentHash)

        return StorageUsageSnapshot(
            webCacheBytes: diskStats.1,
            downloadsMetaBytes: downloadsBytes,
            downloadsCount: downloadsCount,
            historyCount: historyCount,
            auditBytes: diskStats.0.audit_bytes,
            filterCacheBytes: diskStats.0.filter_cache_bytes,
            customRulesBytes: diskStats.0.custom_rules_bytes,
            staleRuleListCount: staleCount,
            recentlyClosedCount: closedCount,
            runtimeLogCount: logCount,
            originIndexCount: originCount,
            lastCacheSweepAt: lastSweep,
            lastAutoCleanAt: lastAuto
        )
    }

    // MARK: - Manual Clear

    func clear(request: ClearDataRequest) async -> DataClearResult {
        var result = DataClearResult()
        guard let store else { return result }

        let targetStores: [WKWebsiteDataStore]
        if request.allProfiles {
            targetStores = store.allPersistentDataStores()
        } else {
            targetStores = [store.dataStore(for: store.activeSpace)]
        }

        let cutoff = request.range.cutoffDate()

        var webTypes: Set<String> = []
        if request.caches { webTypes.formUnion(Self.safeCacheDataTypes) }
        if request.siteDataAndCookies { webTypes.formUnion(Self.siteStorageDataTypes) }

        if !webTypes.isEmpty {
            for ds in targetStores {
                await Self.removeWebsiteData(from: ds, types: webTypes, modifiedSince: cutoff)
            }
            if request.caches {
                result.clearedCachesStores = targetStores.count
                URLCache.shared.removeAllCachedResponses()
                store.faviconService.clearCache()
                let sweptCacheBytes = await Task.detached(priority: .utility) {
                    Self.sweepAppCacheDirectory()
                }.value
                result.reclaimedBytes += sweptCacheBytes
                if request.range == .allTime {
                    lastCacheSweepAt = Date()
                    saveRetentionFile()
                }
                result.removedStaleRuleLists = await Self.gcStaleContentRuleLists(
                    keepingHash: store.latestShieldStats.rules_hash
                )
            }
            if request.siteDataAndCookies {
                result.clearedSiteDataStores = targetStores.count
                if request.allProfiles && request.range == .allTime {
                    originAccess.removeAll()
                    saveOriginAccess(sync: false)
                }
            }
        }

        if request.runtimeLogsAndClosedTabs {
            store.clearRuntimeLogs()
            store.clearRecentlyClosed()
            result.clearedRuntimeLogs = true
        }

        if request.downloadHistory {
            let sinceDate: Date? = request.range == .allTime ? nil : cutoff
            result.clearedDownloads = store.downloadManager.clearFinished(since: sinceDate)
        }

        if request.history {
            let sinceDate: Date? = request.range == .allTime ? nil : cutoff
            result.clearedHistory = store.historyStore.clear(since: sinceDate)
            if result.clearedHistory > 0 {
                store.markDirty(.history)
            }
        }

        if request.downloadedFilters {
            let cleared = await Task.detached(priority: .utility) {
                KestrelCoreBridge.filtersClearDownloaded()
            }.value
            result.removedFilterFiles = cleared.removed_files
            result.reclaimedBytes += cleared.reclaimed_bytes
            store.compileContentRuleLists()
        }

        if request.auditLog {
            if store.mdm.disableAuditClear {
                result.auditBlockedByMDM = true
            } else {
                let cleared = await Task.detached(priority: .utility) {
                    KestrelCoreBridge.auditClear()
                }.value
                result.prunedAuditEntries = cleared.pruned_entries
                result.reclaimedBytes += cleared.reclaimed_bytes
            }
        }

        if !request.auditLog && !isPrivate {
            store.recordEvent(
                actor: "retention",
                action: "clear_data",
                target: request.allProfiles ? "all_profiles" : store.activeSpace.name,
                status: "ok",
                detail: result.formattedSummary(prefix: "Manual (\(request.range.displayName))"),
                tokens: 0,
                owasp: nil
            )
        }
        store.markDirty(.data)
        return result
    }

    // MARK: - Automatic Retention

    func runAutoRetentionIfDue(force: Bool = false, now: Date = Date()) async -> DataClearResult {
        var result = DataClearResult()
        guard !isPrivate, let store else { return result }
        guard force || policy.autoCleanEnabled else { return result }

        // 1. Safe cache sweep once cacheRetentionDays elapses.
        if policy.cacheRetentionDays > 0 {
            let interval = TimeInterval(policy.cacheRetentionDays) * 86_400
            let isDue = force || lastCacheSweepAt.map { now.timeIntervalSince($0) >= interval } ?? true
            if isDue {
                let stores = store.allPersistentDataStores()
                for ds in stores {
                    await Self.removeWebsiteData(from: ds, types: Self.safeCacheDataTypes, modifiedSince: .distantPast)
                }
                URLCache.shared.removeAllCachedResponses()
                store.faviconService.clearCache()
                result.reclaimedBytes += await Task.detached(priority: .utility) {
                    Self.sweepAppCacheDirectory()
                }.value
                result.clearedCachesStores = stores.count
                lastCacheSweepAt = now
            }
        }

        // 2. Always GC stale WebKit compiled rule slots left behind by prior filter updates.
        result.removedStaleRuleLists = await Self.gcStaleContentRuleLists(
            keepingHash: store.latestShieldStats.rules_hash
        )

        // 3. Download history TTL (metadata only; never deletes files on disk or active downloads).
        if policy.downloadHistoryDays > 0 {
            let cutoff = now.addingTimeInterval(-TimeInterval(policy.downloadHistoryDays) * 86_400)
            result.clearedDownloads = store.downloadManager.pruneFinished(olderThan: cutoff)
        }

        // 3b. Browsing history retention TTL.
        if policy.historyRetentionDays > 0 {
            let cutoff = now.addingTimeInterval(-TimeInterval(policy.historyRetentionDays) * 86_400)
            result.clearedHistory = store.historyStore.prune(olderThan: cutoff)
            if result.clearedHistory > 0 {
                store.markDirty(.history)
            }
        }

        // 4. Hash-chained audit log retention + hard byte cap (re-anchored to GENESIS).
        if policy.auditRetentionDays > 0 || policy.auditMaxBytes > 0 {
            let days = UInt32(max(0, policy.auditRetentionDays))
            let maxBytes = policy.auditMaxBytes
            let pruned = await Task.detached(priority: .utility) {
                KestrelCoreBridge.auditPrune(maxAgeDays: days, maxBytes: maxBytes)
            }.value
            result.prunedAuditEntries = pruned.pruned_entries
            result.reclaimedBytes += pruned.reclaimed_bytes
        }

        // 5. Opt-in idle site cookies/storage expiry (OFF by default).
        if policy.idleSiteDataDays > 0 {
            let cutoff = now.addingTimeInterval(-TimeInterval(policy.idleSiteDataDays) * 86_400)
            let protected = protectedHosts(for: store)
            let expired = await expireIdleSiteData(
                stores: store.allPersistentDataStores(),
                cutoff: cutoff,
                protectedHosts: protected,
                now: now
            )
            result.expiredSiteRecords = expired
        }

        lastAutoCleanAt = now
        saveRetentionFile()

        if result.clearedCachesStores > 0 || result.clearedDownloads > 0 || result.clearedHistory > 0
            || result.prunedAuditEntries > 0 || result.removedStaleRuleLists > 0 || result.expiredSiteRecords > 0 {
            store.recordEvent(
                actor: "retention",
                action: "auto_clean",
                target: "browser",
                status: "ok",
                detail: result.formattedSummary(prefix: "Auto-clean"),
                tokens: 0,
                owasp: nil
            )
        }
        store.markDirty(.data)
        return result
    }

    private func protectedHosts(for store: BrowserStore) -> Set<String> {
        var hosts: Set<String> = []
        for tab in store.tabs where tab.isPinned || tab.id == store.activeTabID {
            if let h = URL(string: tab.urlString)?.host?.lowercased(), !h.isEmpty {
                hosts.insert(h)
            }
        }
        return hosts
    }

    private func expireIdleSiteData(
        stores: [WKWebsiteDataStore],
        cutoff: Date,
        protectedHosts: Set<String>,
        now: Date
    ) async -> Int {
        var totalRemoved = 0
        var dirty = false
        for ds in stores {
            let records = await Self.fetchWebsiteRecords(from: ds, types: Self.siteStorageDataTypes)
            var stale: [WKWebsiteDataRecord] = []
            for rec in records {
                let name = rec.displayName.lowercased()
                if Self.isHostProtected(name, protectedHosts: protectedHosts) { continue }
                if let last = Self.latestVisitTimestamp(forDomain: name, in: originAccess) {
                    if last < cutoff.timeIntervalSince1970 {
                        stale.append(rec)
                    }
                } else {
                    // First sighting migration: stamp as now so existing logins are never wiped blindly.
                    originAccess[name] = now.timeIntervalSince1970
                    dirty = true
                }
            }
            if !stale.isEmpty {
                await Self.removeWebsiteRecords(from: ds, types: Self.siteStorageDataTypes, records: stale)
                for rec in stale {
                    let dom = rec.displayName.lowercased()
                    originAccess = originAccess.filter { $0.key != dom && !$0.key.hasSuffix("." + dom) }
                }
                dirty = true
                totalRemoved += stale.count
            }
        }
        if dirty {
            if originAccess.count > Self.maxOriginIndexEntries {
                originAccess = Self.trimOriginAccess(originAccess, maxEntries: Self.maxOriginIndexEntries)
            }
            saveOriginAccess(sync: false)
        }
        return totalRemoved
    }

    // MARK: - Stale WKContentRuleListStore Garbage Collection

    nonisolated static func staleRuleListIdentifiers(all: [String], keepingHash: String?) -> [String] {
        let prefix = "kestrel-shield-"
        let keepPrefix = keepingHash.map { "\(prefix)\($0)-slot-" }
        return all.filter { id in
            guard id.hasPrefix(prefix) else { return false }
            if let keepPrefix {
                return !id.hasPrefix(keepPrefix)
            }
            return false
        }
    }

    static func countStaleRuleLists(keepingHash: String?) async -> Int {
        guard let keepingHash, !keepingHash.isEmpty,
              let ruleStore = WKContentRuleListStore.default() else { return 0 }
        return await withCheckedContinuation { cont in
            ruleStore.getAvailableContentRuleListIdentifiers { ids in
                let stale = Self.staleRuleListIdentifiers(all: ids ?? [], keepingHash: keepingHash)
                cont.resume(returning: stale.count)
            }
        }
    }

    @discardableResult
    static func gcStaleContentRuleLists(keepingHash: String?) async -> Int {
        guard let keepingHash, !keepingHash.isEmpty,
              let ruleStore = WKContentRuleListStore.default() else { return 0 }
        let ids: [String] = await withCheckedContinuation { cont in
            ruleStore.getAvailableContentRuleListIdentifiers { found in
                cont.resume(returning: found ?? [])
            }
        }
        let stale = staleRuleListIdentifiers(all: ids, keepingHash: keepingHash)
        for id in stale {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                ruleStore.removeContentRuleList(forIdentifier: id) { _ in
                    cont.resume()
                }
            }
        }
        return stale.count
    }

    // MARK: - Pure Testable Helpers

    nonisolated static func isHostProtected(_ domain: String, protectedHosts: Set<String>) -> Bool {
        let d = domain.lowercased()
        return protectedHosts.contains { host in
            host == d || host.hasSuffix("." + d)
        }
    }

    nonisolated static func latestVisitTimestamp(forDomain domain: String, in index: [String: TimeInterval]) -> TimeInterval? {
        let d = domain.lowercased()
        var latest: TimeInterval?
        for (host, ts) in index where host == d || host.hasSuffix("." + d) {
            if let cur = latest {
                if ts > cur { latest = ts }
            } else {
                latest = ts
            }
        }
        return latest
    }

    nonisolated static func trimOriginAccess(
        _ index: [String: TimeInterval],
        maxEntries: Int = maxOriginIndexEntries
    ) -> [String: TimeInterval] {
        guard index.count > maxEntries else { return index }
        let kept = index.sorted { $0.value > $1.value }.prefix(maxEntries)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    nonisolated static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    // MARK: - WebKit Async Wrappers

    private static func removeWebsiteData(from store: WKWebsiteDataStore, types: Set<String>, modifiedSince: Date) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.removeData(ofTypes: types, modifiedSince: modifiedSince) {
                cont.resume()
            }
        }
    }

    private static func fetchWebsiteRecords(from store: WKWebsiteDataStore, types: Set<String>) async -> [WKWebsiteDataRecord] {
        await withCheckedContinuation { cont in
            store.fetchDataRecords(ofTypes: types) { records in
                cont.resume(returning: records)
            }
        }
    }

    private static func removeWebsiteRecords(from store: WKWebsiteDataStore, types: Set<String>, records: [WKWebsiteDataRecord]) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.removeData(ofTypes: types, for: records) {
                cont.resume()
            }
        }
    }

    // MARK: - Disk Helpers (called off @MainActor)

    nonisolated private static func appCacheDirectoryURL() -> URL? {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches.appendingPathComponent(bundleID, isDirectory: true)
    }

    nonisolated private static func appCacheDirectoryBytes() -> UInt64 {
        guard let dir = appCacheDirectoryURL(),
              let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += UInt64(max(0, vals.totalFileAllocatedSize ?? vals.fileSize ?? 0))
        }
        return total
    }

    nonisolated private static func sweepAppCacheDirectory() -> UInt64 {
        guard let dir = appCacheDirectoryURL(),
              let children = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]
              ) else {
            return 0
        }
        var freed: UInt64 = 0
        for child in children {
            let size = (try? child.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]))
                .map { UInt64(max(0, $0.totalFileAllocatedSize ?? $0.fileSize ?? 0)) } ?? 0
            if (try? FileManager.default.removeItem(at: child)) != nil {
                freed += size
            }
        }
        return freed
    }

    // MARK: - Persistence

    private static let sharedEncoder = JSONEncoder()
    private static let sharedDecoder = JSONDecoder()

    private func saveRetentionFile() {
        guard !isPrivate else { return }
        let file = PersistedRetentionFile(
            policy: policy,
            lastCacheSweepAt: lastCacheSweepAt?.timeIntervalSince1970,
            lastAutoCleanAt: lastAutoCleanAt?.timeIntervalSince1970
        )
        let data = try? Self.sharedEncoder.encode(file)
        let url = Self.retentionURL
        ioQueue.async {
            if let data {
                try? data.write(to: url, options: .atomic)
                chmod(url.path, 0o600)
            }
        }
    }

    private static func loadRetentionFile() -> PersistedRetentionFile? {
        guard let data = try? Data(contentsOf: retentionURL) else { return nil }
        return try? Self.sharedDecoder.decode(PersistedRetentionFile.self, from: data)
    }

    private func scheduleOriginAccessSave() {
        guard !isPrivate else { return }
        pendingOriginSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in self?.saveOriginAccess(sync: false) }
        }
        pendingOriginSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private func saveOriginAccess(sync: Bool) {
        guard !isPrivate else { return }
        pendingOriginSave?.cancel()
        pendingOriginSave = nil
        originIndexDirty = false
        let snapshot = originAccess
        let url = Self.originAccessURL
        let block: @Sendable () -> Void = {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
                chmod(url.path, 0o600)
            }
        }
        if sync {
            ioQueue.sync(execute: block)
        } else {
            ioQueue.async(execute: block)
        }
    }

    private static func loadOriginAccess() -> [String: TimeInterval] {
        guard let data = try? Data(contentsOf: originAccessURL),
              let dict = try? Self.sharedDecoder.decode([String: TimeInterval].self, from: data) else {
            return [:]
        }
        return trimOriginAccess(dict)
    }
}
