import AppKit
import Network
import WebKit

/// Central @MainActor state store managing Spaces, cached persistent WKWebsiteDataStore instances,
/// configurable tab hibernation, 1/2/4-pane split state, per-site shield toggles, imported bookmarks,
/// debounced state persistence, background audit logging, and MDM policy enforcement.
@MainActor
final class BrowserStore {
    let isPrivate: Bool
    let isSecondaryWindow: Bool
    var spaces: [SpaceModel]
    var tabs: [BrowserTabModel] = []
    var activeSpaceID: UUID
    var activeTabID: UUID? {
        didSet {
            guard oldValue != activeTabID else { return }
            // Idle time is measured from when a tab stops being viewed, not from its last navigation;
            // otherwise a page read for 20 minutes is hibernated seconds after the user switches away.
            stampActivity(oldValue)
            stampActivity(activeTabID)
        }
    }
    var splitLayout: SplitLayout = .single
    var splitTabIDs: [UUID] = []
    var recentlyClosed: [BrowserTabModel] = []
    var agentEvents: [AgentEventRecord] { agentEventRing.newestFirst() }
    var networkLog: [NetworkLogEntry] { networkRing.newestFirst() }
    var networkSeq: UInt64 { networkRing.latestSeq }
    var consoleLog: [ConsoleLogEntry] { consoleRing.newestFirst() }
    var consoleSeq: UInt64 { consoleRing.latestSeq }
    var shieldBlockLog: [ShieldBlockEntry] { shieldBlockRing.newestFirst() }
    var workerRuns: [WorkerRunRecord] { workerRunRing.newestFirst() }

    private var agentEventRing = RingBuffer<AgentEventRecord>(capacity: 120)
    private var networkRing = RingBuffer<NetworkLogEntry>(capacity: 200)
    private var consoleRing = RingBuffer<ConsoleLogEntry>(capacity: 200)
    private var shieldBlockRing = RingBuffer<ShieldBlockEntry>(capacity: 200)
    private var workerRunRing = RingBuffer<WorkerRunRecord>(capacity: 50)

    var activeHandoff: HandoffState?
    var currentRunAccess = RunDataAccessSummary()
    nonisolated static let minSiteZoom: Double = 0.5
    nonisolated static let maxSiteZoom: Double = 3.0
    nonisolated static let maxSiteZoomHosts: Int = 500
    nonisolated static let maxSitePermissionHosts: Int = 500

    var disabledShieldHosts: Set<String> = []
    private(set) var siteZoomLevels: [String: Double] = [:]
    private var siteZoomOrder: [String] = []
    private(set) var sitePermissions: [String: [SitePermissionKind: SitePermissionDecision]] = [:]
    private var sitePermissionOrder: [String] = []
    private(set) var siteCustomizations: [String: SiteCustomization] = [:]
    private var siteCustomizationOrder: [String] = []
    var collapsedParentTabIDs: Set<UUID> = []
    var lowPowerModeEnabled: Bool = UserDefaults.standard.bool(forKey: "kestrel.lowPowerMode")
    var externalLinksOpenInPeek: Bool = UserDefaults.standard.bool(forKey: "kestrel.externalLinksOpenInPeek")
    private(set) var searchEngine: SearchEngineConfig = SearchEngineConfig()
    var importedBookmarks: [ImportBookmarkDTO] = []
    var hibernationMinutes: Int
    var hasCompletedOnboarding: Bool
    var themeAccentHex: String
    var themeAppearance: ThemeAppearance
    let downloadManager: DownloadManager
    let dataMaintenance: DataMaintenanceService
    let faviconService: FaviconService
    let bookmarksStore: BookmarksStore
    let historyStore: HistoryStore
    let readingListStore: ReadingListStore
    var mdm: MDMPolicy
    var onChange: (() -> Void)?
    var onDirty: ((StoreDirtyFlags) -> Void)?
    var onCloseTab: ((UUID) -> Void)?
    var onHibernateTab: ((UUID) -> Void)?
    /// Async veto consulted before hibernating a tab (visible split pane, media playback,
    /// camera/mic capture, running agent task). Returning `true` keeps the tab alive.
    var hibernationVeto: (@MainActor (UUID) async -> Bool)?
    private(set) var latestShieldStats: ShieldStatsDTO = ShieldStatsDTO(
        raw_rule_count: 0, compiled_rule_count: 0, skipped_rule_count: 0,
        slot_count: 1, rules_hash: nil, max_capacity: 750_000, blocked_requests: 0,
        total_checks: 0, avg_lookup_us: 0, backend: "adblock-rust 0.13"
    )
    private var pendingDirty: StoreDirtyFlags = []
    private var lastStatsFetch: Date = .distantPast
    private static let stateEncoder = JSONEncoder()
    private static let stateDecoder = JSONDecoder()

    /// Mandatory ADR-01 cache: instantiating WKWebsiteDataStore(forIdentifier:) twice silently
    /// creates separate stores and forfeits WebKit process sharing.
    private var dataStoreCache: [UUID: WKWebsiteDataStore] = [:]
    private var ephemeralStoreCache: [UUID: WKWebsiteDataStore] = [:]
    private var ephemeralProxyConfiguredIDs: Set<UUID> = []
    private var cdpContextStores: [String: WKWebsiteDataStore] = [:]
    let forceEphemeralStores: Bool
    private(set) var compiledRuleLists: [WKContentRuleList] = []
    private(set) var compiledRuleListsVersion: Int = 0
    private var proxyPort: UInt16?
    private var proxyToken: String?
    var isProxyActive: Bool { proxyPort != nil }
    private var hibernationTimer: Timer?
    private var pendingSaveWork: DispatchWorkItem?
    private let auditQueue = DispatchQueue(label: "dev.kestrel.audit-writer", qos: .utility)
    private let saveQueue = DispatchQueue(label: "dev.kestrel.state-writer", qos: .utility)

    private struct PersistedTab: Codable {
        let id: UUID
        let spaceID: UUID
        let title: String
        let urlString: String
        let isPinned: Bool
        let parentTabID: UUID?
        let scrollY: Double
    }
    private struct PersistedState: Codable {
        let schemaVersion: Int?
        let spaces: [SpaceModel]
        let tabs: [PersistedTab]
        let activeSpaceID: UUID
        let activeTabID: UUID?
        let disabledShieldHosts: [String]
        let hibernationMinutes: Int
        let hasCompletedOnboarding: Bool?
        let themeAccentHex: String?
        let themeAppearance: String?
        let siteZoomLevels: [String: Double]?
        let sitePermissions: [String: [String: String]]?
        let siteCustomizations: [String: SiteCustomization]?
        let searchEngine: SearchEngineConfig?
    }
    private static var stateURL: URL {
        let dir = KestrelPaths.appSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.json")
    }

    init(
        isPrivate: Bool = false,
        isSecondaryWindow: Bool = false,
        sharedRuleLists: [WKContentRuleList] = [],
        sharedShieldStats: ShieldStatsDTO? = nil,
        sharedDownloadManager: DownloadManager? = nil,
        sharedBookmarksStore: BookmarksStore? = nil,
        sharedHistoryStore: HistoryStore? = nil,
        sharedReadingListStore: ReadingListStore? = nil,
        sharedFaviconService: FaviconService? = nil,
        compileRuleListsOnInit: Bool = true,
        forceEphemeralStores: Bool = false
    ) {
        self.isPrivate = isPrivate
        self.isSecondaryWindow = isSecondaryWindow
        self.forceEphemeralStores = forceEphemeralStores || (ProcessInfo.processInfo.environment["KESTREL_EPHEMERAL_STORES"] == "1")
        let mdmPolicy = MDMPolicy.current()
        self.mdm = mdmPolicy
        self.hibernationMinutes = mdmPolicy.hibernationMinutes
        self.hasCompletedOnboarding = isPrivate || isSecondaryWindow
        self.themeAccentHex = KestrelTheme.currentAccentHex
        self.themeAppearance = KestrelTheme.currentAppearance
        self.downloadManager = sharedDownloadManager ?? DownloadManager(isPrivate: isPrivate)
        self.dataMaintenance = DataMaintenanceService(isPrivate: isPrivate || isSecondaryWindow, mdm: mdmPolicy)
        self.faviconService = sharedFaviconService ?? FaviconService(isPrivate: isPrivate)
        self.bookmarksStore = sharedBookmarksStore ?? BookmarksStore(isPrivate: isPrivate)
        self.historyStore = sharedHistoryStore ?? HistoryStore(isPrivate: isPrivate)
        self.readingListStore = sharedReadingListStore ?? ReadingListStore(isPrivate: isPrivate)

        if isPrivate {
            let privateID = UUID()
            let privateSpace = SpaceModel(
                id: privateID,
                name: "Private",
                dataStoreID: nil,
                policy: .readonly,
                isEphemeral: true,
                shieldEnabled: true
            )
            self.spaces = [privateSpace]
            self.activeSpaceID = privateID
            self.downloadManager.store = self
            self.dataMaintenance.store = self
            self.compiledRuleLists = sharedRuleLists
            if !sharedRuleLists.isEmpty {
                self.compiledRuleListsVersion = 1
            }
            if let sharedShieldStats {
                self.latestShieldStats = sharedShieldStats
            }
            let home = makeTab(spaceID: privateID, title: "Private Tab", url: "kestrel://start", pinned: false)
            self.tabs = [home]
            self.activeTabID = home.id
            if compileRuleListsOnInit && sharedRuleLists.isEmpty {
                compileContentRuleLists()
            }
            refreshShieldStats(force: true)
            return
        }

        let personalID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let workID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let sandboxID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

        let defaultPol: AgentPolicy = mdmPolicy.minPolicy ?? .readonly
        let personal = SpaceModel(id: personalID, name: "Personal", dataStoreID: personalID, policy: defaultPol, isEphemeral: false, shieldEnabled: true)
        let work = SpaceModel(id: workID, name: "Work", dataStoreID: workID, policy: mdmPolicy.minPolicy == .lockdown ? .lockdown : .trusted, isEphemeral: false, shieldEnabled: true)
        let sandbox = SpaceModel(id: sandboxID, name: "Agent Sandbox", dataStoreID: nil, policy: .lockdown, isEphemeral: true, shieldEnabled: true)

        self.spaces = [personal, work, sandbox]
        self.activeSpaceID = personalID
        self.downloadManager.store = self
        self.dataMaintenance.store = self

        if let saved = Self.loadState() {
            if !saved.spaces.isEmpty {
                self.spaces = saved.spaces.map { sp in
                    var clamped = sp
                    clamped.policy = Self.enforceMinPolicy(sp.policy, minPolicy: mdmPolicy.minPolicy)
                    return clamped
                }
            }
            self.activeSpaceID = self.spaces.contains(where: { $0.id == saved.activeSpaceID }) ? saved.activeSpaceID : self.spaces[0].id
            self.disabledShieldHosts = Set(saved.disabledShieldHosts)
            if let savedZooms = saved.siteZoomLevels {
                let sanitized = Self.sanitizeZoomLevels(savedZooms)
                self.siteZoomLevels = sanitized
                self.siteZoomOrder = sanitized.keys.sorted()
            }
            if let savedPerms = saved.sitePermissions {
                let sanitized = Self.sanitizeSitePermissions(savedPerms)
                self.sitePermissions = sanitized
                self.sitePermissionOrder = sanitized.keys.sorted()
            }
            if let savedCustom = saved.siteCustomizations {
                let filtered = savedCustom.filter { !$0.value.isDefault }
                self.siteCustomizations = filtered
                self.siteCustomizationOrder = filtered.keys.sorted()
            }
            if let savedEngine = saved.searchEngine {
                self.searchEngine = savedEngine.sanitized()
            }
            self.hibernationMinutes = max(1, saved.hibernationMinutes)
            self.hasCompletedOnboarding = saved.hasCompletedOnboarding ?? false
            if let savedHex = saved.themeAccentHex, KestrelTheme.normalizeHex(savedHex) != nil {
                self.themeAccentHex = savedHex
                KestrelTheme.apply(accentHex: savedHex, persist: true, postNotification: false)
            }
            if let savedAppRaw = saved.themeAppearance, let savedApp = ThemeAppearance(rawValue: savedAppRaw) {
                self.themeAppearance = savedApp
                KestrelTheme.apply(appearance: savedApp, persist: true, postNotification: false)
            }
            self.tabs = saved.tabs.map { pt in
                BrowserTabModel(
                    id: pt.id, spaceID: pt.spaceID, title: pt.title, urlString: pt.urlString,
                    isPinned: pt.isPinned, isHibernated: false, isLockdown: false, isAgentOwned: false,
                    parentTabID: pt.parentTabID, lastActiveAt: Date(), blockedCount: 0,
                    scrollY: pt.scrollY, webMCPTools: []
                )
            }
            if let savedActive = saved.activeTabID, self.tabs.contains(where: { $0.id == savedActive }) {
                self.activeTabID = savedActive
            } else {
                self.activeTabID = self.tabs.first(where: { $0.spaceID == self.activeSpaceID })?.id ?? self.tabs.first?.id
            }
        }

        if self.tabs.isEmpty || isSecondaryWindow {
            if isSecondaryWindow {
                let fresh = makeTab(spaceID: self.activeSpaceID, title: "New Tab", url: "kestrel://start", pinned: false)
                self.tabs = [fresh]
                self.activeTabID = fresh.id
            } else {
                let home = makeTab(spaceID: personalID, title: "New Tab", url: "kestrel://start", pinned: false)
                let docs = makeTab(spaceID: workID, title: "New Tab", url: "kestrel://start", pinned: false)
                self.tabs = [home, docs]
                self.activeTabID = home.id
            }
        }

        if !isSecondaryWindow, let proxy = KestrelCoreBridge.startProxy(allowlist: mdmPolicy.allowedDomains, profile: "lockdown") {
            self.proxyPort = proxy.port
            self.proxyToken = proxy.token
            recordEvent(actor: "system", action: "proxy_start", target: "127.0.0.1:\(proxy.port)", status: "ok", detail: "Authenticated loopback DLP proxy active for Agent Sandbox", tokens: 0, owasp: "ASI07")
        }

        if mdmPolicy.isManaged && !isSecondaryWindow {
            recordEvent(actor: "mdm", action: "policy_loaded", target: "dev.kestrel.browser", status: "ok", detail: "Managed MDM policy active (disableAgents=\(mdmPolicy.disableAgentMode))", tokens: 0, owasp: "ASI03")
        }

        if isSecondaryWindow && !sharedRuleLists.isEmpty {
            self.compiledRuleLists = sharedRuleLists
            self.compiledRuleListsVersion = 1
            if let sharedShieldStats {
                self.latestShieldStats = sharedShieldStats
            }
        } else if compileRuleListsOnInit {
            compileContentRuleLists()
        }
        startHibernationLoop()
        if !isSecondaryWindow {
            dataMaintenance.startScheduler()
        }
        refreshShieldStats(force: true)
    }

    func shutdown() {
        hibernationTimer?.invalidate()
        hibernationTimer = nil
        if isSecondaryWindow {
            return
        }
        downloadManager.shutdown()
        if isPrivate {
            dataMaintenance.stopScheduler()
            clearEphemeralData()
            return
        }
        dataMaintenance.runQuitCleanupIfNeeded()
        bookmarksStore.flush()
        historyStore.flush()
        readingListStore.flush()
        saveState(sync: true)
    }

    var totalRuntimeLogCount: Int {
        agentEventRing.count + networkRing.count + consoleRing.count + shieldBlockRing.count + workerRunRing.count
    }

    func clearRuntimeLogs() {
        agentEventRing.clear()
        networkRing.clear()
        consoleRing.clear()
        shieldBlockRing.clear()
        workerRunRing.clear()
        currentRunAccess = RunDataAccessSummary()
        markDirty([.logs, .agents, .shield, .data])
    }

    func clearRecentlyClosed() {
        recentlyClosed.removeAll()
        markDirty([.tabs, .data])
    }

    func allPersistentDataStores() -> [WKWebsiteDataStore] {
        guard !isPrivate else { return Array(ephemeralStoreCache.values) }
        var seen: Set<UUID> = []
        var stores: [WKWebsiteDataStore] = []
        for sp in spaces where !sp.isEphemeral {
            guard let sid = sp.dataStoreID, !seen.contains(sid) else { continue }
            seen.insert(sid)
            stores.append(dataStore(for: sp))
        }
        return stores
    }

    func clearEphemeralData() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        for store in ephemeralStoreCache.values {
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {}
        }
        ephemeralStoreCache.removeAll()
        ephemeralProxyConfiguredIDs.removeAll()
        for store in cdpContextStores.values {
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {}
        }
        cdpContextStores.removeAll()
    }

    func refreshShieldStats(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastStatsFetch) < 0.5 { return }
        lastStatsFetch = now
        latestShieldStats = KestrelCoreBridge.shieldStats()
    }

    func markDirty(_ flags: StoreDirtyFlags) {
        let wasEmpty = pendingDirty.isEmpty
        pendingDirty.formUnion(flags)
        guard wasEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let flushed = self.pendingDirty
            self.pendingDirty = []
            if flushed.contains(.shield) {
                self.refreshShieldStats(force: false)
            }
            if let onDirty = self.onDirty {
                onDirty(flushed)
            } else {
                self.onChange?()
            }
        }
    }

    private func notifyChange() {
        markDirty(.all)
    }

    func scheduleSave() {
        guard !isPrivate && !isSecondaryWindow else { return }
        pendingSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.saveState() }
        }
        pendingSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func saveState(sync: Bool = false) {
        guard !isPrivate && !isSecondaryWindow else { return }
        pendingSaveWork?.cancel()
        pendingSaveWork = nil
        let persistedTabs = tabs.filter { !$0.isAgentOwned }.map {
            PersistedTab(id: $0.id, spaceID: $0.spaceID, title: $0.title, urlString: $0.urlString, isPinned: $0.isPinned, parentTabID: $0.parentTabID, scrollY: $0.scrollY)
        }
        let validActiveID: UUID?
        if let activeTabID, persistedTabs.contains(where: { $0.id == activeTabID }) {
            validActiveID = activeTabID
        } else {
            validActiveID = persistedTabs.first(where: { $0.spaceID == activeSpaceID })?.id ?? persistedTabs.first?.id
        }
        let encodedPerms: [String: [String: String]] = sitePermissions.reduce(into: [:]) { acc, pair in
            guard !pair.value.isEmpty else { return }
            acc[pair.key] = pair.value.reduce(into: [:]) { inner, entry in
                inner[entry.key.rawValue] = entry.value.rawValue
            }
        }
        let persisted = PersistedState(
            schemaVersion: 1,
            spaces: spaces,
            tabs: persistedTabs,
            activeSpaceID: activeSpaceID,
            activeTabID: validActiveID,
            disabledShieldHosts: Array(disabledShieldHosts),
            hibernationMinutes: hibernationMinutes,
            hasCompletedOnboarding: hasCompletedOnboarding,
            themeAccentHex: themeAccentHex,
            themeAppearance: themeAppearance.rawValue,
            siteZoomLevels: siteZoomLevels.isEmpty ? nil : siteZoomLevels,
            sitePermissions: encodedPerms.isEmpty ? nil : encodedPerms,
            siteCustomizations: siteCustomizations.isEmpty ? nil : siteCustomizations,
            searchEngine: searchEngine
        )
        let targetURL = Self.stateURL
        let encodedData = try? Self.stateEncoder.encode(persisted)
        let writeBlock: @Sendable () -> Void = {
            if let data = encodedData {
                try? data.write(to: targetURL, options: .atomic)
                chmod(targetURL.path, 0o600)
            }
        }
        if sync {
            saveQueue.sync(execute: writeBlock)
        } else {
            saveQueue.async(execute: writeBlock)
        }
    }

    private static func loadState() -> PersistedState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? stateDecoder.decode(PersistedState.self, from: data)
    }

    func setHibernationMinutes(_ minutes: Int) {
        hibernationMinutes = max(1, min(240, minutes))
        scheduleSave()
    }

    @discardableResult
    func setSearchEngine(_ config: SearchEngineConfig) -> Bool {
        if config.preset == .custom {
            guard let valid = SearchEngineConfig.validateCustomTemplate(config.customTemplate) else {
                return false
            }
            searchEngine = SearchEngineConfig(preset: .custom, customTemplate: valid)
        } else {
            let validCustom = SearchEngineConfig.validateCustomTemplate(config.customTemplate) ?? ""
            searchEngine = SearchEngineConfig(preset: config.preset, customTemplate: validCustom)
        }
        scheduleSave()
        recordEvent(
            actor: "user",
            action: "search_engine_change",
            target: searchEngine.activeDisplayName,
            status: "ok",
            detail: "Default search engine set to \(searchEngine.activeDisplayName)",
            tokens: 0,
            owasp: nil
        )
        markDirty(.data)
        return true
    }

    nonisolated static func clampedZoom(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(maxSiteZoom, max(minSiteZoom, value))
    }

    nonisolated private static func normalizeZoomHost(_ host: String?) -> String? {
        guard let trimmed = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    nonisolated static func sanitizeZoomLevels(_ raw: [String: Double]) -> [String: Double] {
        var out: [String: Double] = [:]
        for key in raw.keys.sorted() {
            guard let normKey = normalizeZoomHost(key), let val = raw[key] else { continue }
            let clamped = clampedZoom(val)
            guard abs(clamped - 1.0) >= 0.01 else { continue }
            out[normKey] = clamped
            if out.count >= maxSiteZoomHosts { break }
        }
        return out
    }

    func zoomLevel(forHost host: String?) -> Double {
        guard let key = Self.normalizeZoomHost(host),
              let stored = siteZoomLevels[key] else { return 1.0 }
        return Self.clampedZoom(stored)
    }

    func setZoomLevel(_ zoom: Double, forHost host: String?) {
        guard let key = Self.normalizeZoomHost(host) else { return }
        let clamped = Self.clampedZoom(zoom)
        if abs(clamped - 1.0) < 0.01 {
            guard siteZoomLevels.removeValue(forKey: key) != nil else { return }
            siteZoomOrder.removeAll { $0 == key }
        } else {
            siteZoomOrder.removeAll { $0 == key }
            siteZoomLevels[key] = clamped
            siteZoomOrder.append(key)
            while siteZoomLevels.count > Self.maxSiteZoomHosts, let oldest = siteZoomOrder.first {
                siteZoomOrder.removeFirst()
                siteZoomLevels.removeValue(forKey: oldest)
            }
            if siteZoomLevels.count > Self.maxSiteZoomHosts {
                let excess = siteZoomLevels.count - Self.maxSiteZoomHosts
                for k in siteZoomLevels.keys.sorted().prefix(excess) {
                    siteZoomLevels.removeValue(forKey: k)
                }
            }
        }
        scheduleSave()
    }

    nonisolated static func normalizePermissionOrigin(protocol proto: String?, host: String?, port: Int?) -> String? {
        guard let rawProto = proto?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              rawProto == "http" || rawProto == "https",
              let rawHost = normalizeZoomHost(host) else {
            return nil
        }
        let formattedHost = (rawHost.contains(":") && !rawHost.hasPrefix("[")) ? "[\(rawHost)]" : rawHost
        let defaultPort = (rawProto == "https") ? 443 : 80
        if let port, port > 0, port != defaultPort {
            return "\(rawProto)://\(formattedHost):\(port)"
        }
        return "\(rawProto)://\(formattedHost)"
    }

    nonisolated static func normalizePermissionOrigin(urlString: String?) -> String? {
        guard let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw) else {
            return nil
        }
        return normalizePermissionOrigin(protocol: url.scheme, host: url.host, port: url.port)
    }

    nonisolated static func normalizePermissionKey(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if trimmed.contains("://") {
            return normalizePermissionOrigin(urlString: trimmed)
        }
        return normalizeZoomHost(trimmed)
    }

    nonisolated static func sanitizeSitePermissions(_ raw: [String: [String: String]]) -> [String: [SitePermissionKind: SitePermissionDecision]] {
        var out: [String: [SitePermissionKind: SitePermissionDecision]] = [:]
        for key in raw.keys.sorted() {
            guard let normKey = normalizePermissionKey(key), let entries = raw[key] else { continue }
            var parsed: [SitePermissionKind: SitePermissionDecision] = [:]
            for (kRaw, vRaw) in entries {
                guard let kind = SitePermissionKind(rawValue: kRaw),
                      let decision = SitePermissionDecision(rawValue: vRaw) else { continue }
                parsed[kind] = decision
            }
            guard !parsed.isEmpty else { continue }
            out[normKey] = parsed
            if out.count >= maxSitePermissionHosts { break }
        }
        return out
    }

    func sitePermission(forOrigin origin: String?, kind: SitePermissionKind) -> SitePermissionDecision? {
        guard let key = Self.normalizePermissionOrigin(urlString: origin) else { return nil }
        return sitePermissions[key]?[kind]
    }

    func sitePermissions(forOrigin origin: String?) -> [SitePermissionKind: SitePermissionDecision] {
        guard let key = Self.normalizePermissionOrigin(urlString: origin) else { return [:] }
        return sitePermissions[key] ?? [:]
    }

    func setSitePermission(_ decision: SitePermissionDecision, forOrigin origin: String?, kind: SitePermissionKind) {
        guard let key = Self.normalizePermissionOrigin(urlString: origin) else { return }
        storeSitePermission(decision, key: key, kind: kind)
    }

    func resetSitePermissions(forOrigin origin: String?) {
        guard let key = Self.normalizePermissionOrigin(urlString: origin) else { return }
        var removed = sitePermissions.removeValue(forKey: key) != nil
        sitePermissionOrder.removeAll { $0 == key }
        if let legacyHost = URL(string: key)?.host.flatMap({ Self.normalizeZoomHost($0) }) {
            if sitePermissions.removeValue(forKey: legacyHost) != nil {
                sitePermissionOrder.removeAll { $0 == legacyHost }
                removed = true
            }
        }
        if removed { scheduleSave() }
    }

    func sitePermission(forHost host: String?, kind: SitePermissionKind) -> SitePermissionDecision? {
        guard let key = Self.normalizePermissionKey(host) else { return nil }
        return sitePermissions[key]?[kind]
    }

    func sitePermissions(forHost host: String?) -> [SitePermissionKind: SitePermissionDecision] {
        guard let key = Self.normalizePermissionKey(host) else { return [:] }
        return sitePermissions[key] ?? [:]
    }

    func setSitePermission(_ decision: SitePermissionDecision, forHost host: String?, kind: SitePermissionKind) {
        guard let key = Self.normalizePermissionKey(host) else { return }
        storeSitePermission(decision, key: key, kind: kind)
    }

    private func storeSitePermission(_ decision: SitePermissionDecision, key: String, kind: SitePermissionKind) {
        var map = sitePermissions[key] ?? [:]
        map[kind] = decision
        sitePermissions[key] = map
        sitePermissionOrder.removeAll { $0 == key }
        sitePermissionOrder.append(key)
        while sitePermissions.count > Self.maxSitePermissionHosts, let oldest = sitePermissionOrder.first {
            sitePermissionOrder.removeFirst()
            sitePermissions.removeValue(forKey: oldest)
        }
        scheduleSave()
    }

    func resetSitePermissions(forHost host: String?) {
        guard let key = Self.normalizePermissionKey(host) else { return }
        guard sitePermissions.removeValue(forKey: key) != nil else { return }
        sitePermissionOrder.removeAll { $0 == key }
        scheduleSave()
    }

    func siteCustomization(forHost host: String?) -> SiteCustomization {
        guard let key = Self.normalizeZoomHost(host) else { return SiteCustomization() }
        return siteCustomizations[key] ?? SiteCustomization()
    }

    func setSiteCustomization(_ customization: SiteCustomization, forHost host: String?) {
        guard let key = Self.normalizeZoomHost(host) else { return }
        if customization.isDefault {
            siteCustomizations.removeValue(forKey: key)
            siteCustomizationOrder.removeAll { $0 == key }
        } else {
            siteCustomizations[key] = customization
            siteCustomizationOrder.removeAll { $0 == key }
            siteCustomizationOrder.append(key)
            while siteCustomizations.count > Self.maxSitePermissionHosts, let oldest = siteCustomizationOrder.first {
                siteCustomizationOrder.removeFirst()
                siteCustomizations.removeValue(forKey: oldest)
            }
        }
        scheduleSave()
        onChange?()
    }

    func setLowPowerMode(_ enabled: Bool) {
        lowPowerModeEnabled = enabled
        if !isPrivate {
            UserDefaults.standard.set(enabled, forKey: "kestrel.lowPowerMode")
        }
        onChange?()
    }

    func setExternalLinksOpenInPeek(_ enabled: Bool) {
        externalLinksOpenInPeek = enabled
        if !isPrivate {
            UserDefaults.standard.set(enabled, forKey: "kestrel.externalLinksOpenInPeek")
        }
        onChange?()
    }

    func toggleCollapseTabTree(id: UUID) {
        if collapsedParentTabIDs.contains(id) {
            collapsedParentTabIDs.remove(id)
        } else {
            collapsedParentTabIDs.insert(id)
        }
        onChange?()
    }

    func moveTab(id: UUID, toSpace targetSpaceID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }),
              spaces.contains(where: { $0.id == targetSpaceID }),
              tabs[idx].spaceID != targetSpaceID else { return }
        tabs[idx].spaceID = targetSpaceID
        if let pid = tabs[idx].parentTabID,
           tabs.first(where: { $0.id == pid })?.spaceID != targetSpaceID {
            tabs[idx].parentTabID = nil
        }
        collapsedParentTabIDs.remove(id)
        if activeTabID == id {
            activeSpaceID = targetSpaceID
        }
        scheduleSave()
        onChange?()
    }

    func setTheme(accentHex: String? = nil, appearance: ThemeAppearance? = nil) {
        if let accentHex, let norm = KestrelTheme.normalizeHex(accentHex) {
            themeAccentHex = norm
        }
        if let appearance {
            themeAppearance = appearance
        }
        KestrelTheme.apply(accentHex: accentHex, appearance: appearance, persist: !isPrivate)
        scheduleSave()
        markDirty(.theme)
    }

    func togglePin(tabID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].isPinned.toggle()
        scheduleSave(); onChange?()
    }

    func closeChildTabs(of parentID: UUID) {
        let descendants = TreeTabOrganizer.descendantIDs(of: parentID, in: tabs)
        for id in descendants {
            guard let tab = tabs.first(where: { $0.id == id }), !tab.isPinned else { continue }
            closeTab(id: id)
        }
        collapsedParentTabIDs.remove(parentID)
    }

    @discardableResult
    func duplicateTab(id: UUID) -> BrowserTabModel? {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let source = tabs[idx]
        let copy = BrowserTabModel(
            id: UUID(),
            spaceID: source.spaceID,
            title: source.title,
            urlString: source.urlString,
            isPinned: false,
            isHibernated: false,
            isLockdown: source.isLockdown,
            isAgentOwned: false,
            parentTabID: source.parentTabID,
            lastActiveAt: Date(),
            blockedCount: 0,
            scrollY: 0,
            webMCPTools: []
        )
        tabs.insert(copy, at: idx + 1)
        if source.spaceID == activeSpaceID {
            activeTabID = copy.id
        }
        scheduleSave()
        onChange?()
        return copy
    }

    func closeOtherTabs(keeping id: UUID) {
        guard let kept = tabs.first(where: { $0.id == id }) else { return }
        let toClose = tabs.filter { $0.spaceID == kept.spaceID && $0.id != id && !$0.isPinned }.map(\.id)
        guard !toClose.isEmpty else { return }
        if let current = activeTabID, toClose.contains(current) {
            activeTabID = id
        }
        for tabID in toClose { closeTab(id: tabID) }
    }

    func closeTabsBelow(id: UUID) {
        guard let target = tabs.first(where: { $0.id == id }) else { return }
        let spaceTabs = tabs.filter { $0.spaceID == target.spaceID }
        guard let pos = spaceTabs.firstIndex(where: { $0.id == id }) else { return }
        let toClose = spaceTabs[(pos + 1)...].filter { !$0.isPinned }.map(\.id)
        guard !toClose.isEmpty else { return }
        if let current = activeTabID, toClose.contains(current) {
            activeTabID = id
        }
        for tabID in toClose { closeTab(id: tabID) }
    }

    func hibernateTab(id: UUID, scrollY: Double = 0) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].scrollY = scrollY
        tabs[idx].isHibernated = true
        onHibernateTab?(id)
        scheduleSave(); onChange?()
    }

    func selectTabAtIndex(_ oneBased: Int) {
        let list = tabsInActiveSpace
        let idx = oneBased - 1
        guard idx >= 0 && idx < list.count else { return }
        activeTabID = list[idx].id
        scheduleSave(); onChange?()
    }

    func moveTab(id: UUID, toIndexInActiveSpace destinationIndex: Int) {
        let spaceIndices = tabs.indices.filter { tabs[$0].spaceID == activeSpaceID }
        guard spaceIndices.count > 1 else { return }
        var spaceTabs = spaceIndices.map { tabs[$0] }
        guard let sourceIdx = spaceTabs.firstIndex(where: { $0.id == id }) else { return }
        let clamped = max(0, min(spaceTabs.count - 1, destinationIndex))
        guard clamped != sourceIdx else { return }
        let moved = spaceTabs.remove(at: sourceIdx)
        spaceTabs.insert(moved, at: clamped)
        for (slot, globalIdx) in spaceIndices.enumerated() {
            tabs[globalIdx] = spaceTabs[slot]
        }
        scheduleSave()
        markDirty(.tabs)
    }

    func cycleTab(delta: Int) {
        let list = tabsInActiveSpace
        guard list.count > 1 else { return }
        guard let currentID = activeTabID,
              let idx = list.firstIndex(where: { $0.id == currentID }) else {
            activeTabID = list[0].id
            scheduleSave()
            markDirty(.tabs)
            return
        }
        let step = delta % list.count
        let nextIdx = (idx + step + list.count) % list.count
        guard list[nextIdx].id != currentID else { return }
        activeTabID = list[nextIdx].id
        scheduleSave()
        markDirty(.tabs)
    }

    var shouldShowOnboardingOnLaunch: Bool {
        !isPrivate && !hasCompletedOnboarding
    }

    func markOnboardingCompleted() {
        guard !isPrivate else { return }
        guard !hasCompletedOnboarding else { return }
        hasCompletedOnboarding = true
        scheduleSave()
        recordEvent(
            actor: "system",
            action: "onboarding_completed",
            target: "GuidedTourSheet",
            status: "ok",
            detail: "Completed or skipped initial guided tour",
            tokens: 0,
            owasp: nil
        )
    }

    /// Ensures the active space has a clean, empty usable New Tab (`kestrel://start`) selected.
    /// Reuses an existing `kestrel://start` tab in the active space rather than duplicating tabs.
    @discardableResult
    func ensureEmptyActiveTab() -> BrowserTabModel {
        if let existing = tabsInActiveSpace.first(where: { $0.urlString == "kestrel://start" }) {
            if activeTabID != existing.id {
                activeTabID = existing.id
                scheduleSave()
                onChange?()
            }
            return existing
        }
        return openTab(urlString: "kestrel://start", spaceID: activeSpaceID)
    }

    var activeSpace: SpaceModel {
        spaces.first(where: { $0.id == activeSpaceID }) ?? spaces[0]
    }

    var activeTab: BrowserTabModel? {
        tabs.first(where: { $0.id == activeTabID })
    }

    var tabsInActiveSpace: [BrowserTabModel] {
        tabs.filter { $0.spaceID == activeSpaceID }
    }

    var pinnedEssentials: [BrowserTabModel] {
        tabsInActiveSpace.filter { $0.isPinned }
    }

    func isShieldEnabled(for host: String?) -> Bool {
        guard activeSpace.shieldEnabled else { return false }
        guard let h = host?.lowercased(), !h.isEmpty else { return true }
        return !disabledShieldHosts.contains(h)
    }

    func toggleShieldForHost(_ host: String) -> Bool {
        let h = host.lowercased()
        let enabled: Bool
        if disabledShieldHosts.contains(h) {
            disabledShieldHosts.remove(h)
            recordEvent(actor: "shield", action: "site_enable", target: h, status: "ok", detail: "Shield re-enabled for \(h)", tokens: 0, owasp: nil)
            enabled = true
        } else {
            disabledShieldHosts.insert(h)
            recordEvent(actor: "shield", action: "site_pause", target: h, status: "warn", detail: "Shield paused for \(h)", tokens: 0, owasp: nil)
            enabled = false
        }
        scheduleSave()
        onChange?()
        return enabled
    }

    nonisolated static func enforceMinPolicy(_ requested: AgentPolicy, minPolicy: AgentPolicy?) -> AgentPolicy {
        guard let minPolicy else { return requested }
        let rank: (AgentPolicy) -> Int = {
            switch $0 {
            case .trusted: return 0
            case .readonly: return 1
            case .lockdown: return 2
            }
        }
        return rank(requested) < rank(minPolicy) ? minPolicy : requested
    }

    nonisolated static func resolveEnvTemplate(_ template: String, env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        // Single-pass substitution prevents infinite loops on recursive env values (e.g. A="${A}").
        var out = ""
        var cursor = template.startIndex
        while let start = template[cursor...].range(of: "${") {
            out.append(contentsOf: template[cursor..<start.lowerBound])
            guard let end = template[start.upperBound...].range(of: "}") else { return nil }
            let key = String(template[start.upperBound..<end.lowerBound])
            guard !key.isEmpty, let val = env[key], !val.isEmpty else { return nil }
            out.append(val)
            cursor = end.upperBound
        }
        out.append(contentsOf: template[cursor...])
        return out
    }

    func createSpace(
        name: String,
        ephemeral: Bool = false,
        policy: AgentPolicy? = nil,
        proxyTemplate: String? = nil,
        userAgentOverride: String? = nil,
        timezone: String? = nil,
        allowPrivateNetwork: Bool = false
    ) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let sid = UUID()
        let basePolicy = policy ?? (ephemeral ? .lockdown : .readonly)
        let effectivePolicy = Self.enforceMinPolicy(basePolicy, minPolicy: mdm.minPolicy)
        let space = SpaceModel(
            id: sid, name: clean, dataStoreID: ephemeral ? nil : sid,
            policy: effectivePolicy,
            isEphemeral: ephemeral, shieldEnabled: true,
            proxyTemplate: proxyTemplate, userAgentOverride: userAgentOverride,
            timezone: timezone, allowPrivateNetwork: allowPrivateNetwork
        )
        spaces.append(space)
        switchSpace(id: sid)
    }

    func updateSpaceIdentity(
        id: UUID,
        name: String,
        policy: AgentPolicy,
        proxyTemplate: String?,
        userAgentOverride: String?,
        timezone: String?,
        allowPrivateNetwork: Bool
    ) {
        guard let idx = spaces.firstIndex(where: { $0.id == id }) else { return }
        let validatedTZ = SpaceTimezonePolicy.validatedIdentifier(timezone)
        spaces[idx].name = name
        spaces[idx].policy = Self.enforceMinPolicy(policy, minPolicy: mdm.minPolicy)
        spaces[idx].proxyTemplate = proxyTemplate
        spaces[idx].userAgentOverride = userAgentOverride
        spaces[idx].timezone = validatedTZ
        spaces[idx].allowPrivateNetwork = allowPrivateNetwork
        applyProxyConfiguration(for: spaces[idx])
        scheduleSave()
        recordEvent(actor: "identity", action: "update_space", target: name, status: "ok", detail: "Updated Identity settings", tokens: 0, owasp: nil)
        onChange?()
    }

    func enableShieldForHost(_ host: String) {
        let h = host.lowercased()
        guard disabledShieldHosts.remove(h) != nil else { return }
        recordEvent(actor: "shield", action: "site_enable", target: h, status: "ok", detail: "Shield re-enabled for \(h)", tokens: 0, owasp: nil)
        scheduleSave()
        onChange?()
    }

    func recordNetworkEvent(url: String, method: String, status: String, source: String, detail: String, tabID: UUID? = nil) {
        let entry = NetworkLogEntry(id: UUID(), timestamp: Date(), url: url, method: method, status: status, source: source, detail: detail, tabID: tabID)
        networkRing.append(entry)
        markDirty(.logs)
    }

    func networkDelta(sinceSeq: UInt64) -> [NetworkLogEntry] {
        networkRing.delta(sinceSeq: sinceSeq)
    }

    func recordConsoleEvent(level: String, message: String, source: String, tabID: UUID? = nil) {
        consoleRing.append(ConsoleLogEntry(id: UUID(), timestamp: Date(), level: level, message: message, source: source, tabID: tabID))
        markDirty(.logs)
    }

    func consoleDelta(sinceSeq: UInt64) -> [ConsoleLogEntry] {
        consoleRing.delta(sinceSeq: sinceSeq)
    }

    func clearConsoleLogs(for tabID: UUID? = nil) {
        if let tabID {
            consoleRing.removeAll { $0.tabID == tabID }
        } else {
            consoleRing.clear()
        }
        markDirty(.logs)
    }

    func recordShieldBlock(url: String, rule: String, layer: String, latencyUs: Double) {
        shieldBlockRing.append(ShieldBlockEntry(id: UUID(), timestamp: Date(), url: url, rule: rule, layer: layer, latencyUs: latencyUs))
        networkRing.append(NetworkLogEntry(id: UUID(), timestamp: Date(), url: url, method: "GET", status: "blocked", source: layer, detail: rule))
        markDirty([.shield, .logs])
    }

    func recordWorkerRun(urlCount: Int, zeroPaintOk: Int, visualPromoted: Int, blockedCount: Int, totalTokens: Int, wallTimeMs: Int) {
        workerRunRing.append(WorkerRunRecord(id: UUID(), timestamp: Date(), urlCount: urlCount, zeroPaintOk: zeroPaintOk, visualPromoted: visualPromoted, blockedCount: blockedCount, totalTokens: totalTokens, wallTimeMs: wallTimeMs))
        markDirty([.agents, .logs])
    }

    func resetRunDataAccess() {
        currentRunAccess = RunDataAccessSummary()
        markDirty(.agents)
    }

    func recordDataAccess(origin: String, keychain: Bool = false, cookiesSpace: String? = nil, blocked: Bool = false) {
        if blocked {
            currentRunAccess.blockedActions += 1
        } else {
            if let u = URL(string: origin),
               let scheme = u.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               let host = u.host,
               !host.isEmpty {
                currentRunAccess.originsRead.insert(host.lowercased())
            }
            if keychain { currentRunAccess.keychainUsed = true }
            if let cookiesSpace, !cookiesSpace.isEmpty { currentRunAccess.cookiesSpace = cookiesSpace }
        }
        markDirty(.agents)
    }

    func beginHandoff(tabID: UUID, url: String, reason: String) -> HandoffState {
        let cleanURL = AgentEngine.sanitizeDeltaURL(url)
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeReason = trimmedReason.isEmpty ? "Human action required" : String(trimmedReason.prefix(240))
        let state = HandoffState(id: UUID(), tabID: tabID, url: cleanURL, reason: safeReason, createdAt: Date(), status: .waiting)
        activeHandoff = state
        recordEvent(actor: "hitl", action: "handoff_begin", target: cleanURL, status: "waiting", detail: safeReason, tokens: 0, owasp: "ASI09")
        notifyChange()
        return state
    }

    func resolveHandoff(id: UUID, cancelled: Bool) {
        guard var current = activeHandoff, current.id == id, current.status == .waiting else { return }
        current.status = cancelled ? .cancelled : .resolved
        activeHandoff = current
        recordEvent(
            actor: "hitl", action: cancelled ? "handoff_cancelled" : "handoff_resolved",
            target: current.url, status: cancelled ? "blocked" : "allowed",
            detail: current.reason, tokens: 0, owasp: "ASI09"
        )
        notifyChange()
    }

    private func makeLoopbackProxyConfig() -> ProxyConfiguration? {
        guard let port = proxyPort, let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: nwPort)
        let cfg = ProxyConfiguration(httpCONNECTProxy: endpoint)
        if let token = proxyToken, !token.isEmpty {
            cfg.applyCredential(username: "kestrel", password: token)
        }
        return cfg
    }

    private func makeCustomProxyConfig(for space: SpaceModel) -> ProxyConfiguration? {
        guard let raw = space.proxyTemplate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        switch SpaceProxyParser.parse(raw) {
        case .success(let spec):
            guard let nwPort = NWEndpoint.Port(rawValue: spec.port) else {
                recordEvent(actor: "identity", action: "proxy_invalid", target: space.name, status: "warn", detail: "Invalid proxy port \(spec.port)", tokens: 0, owasp: nil)
                return nil
            }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(spec.host), port: nwPort)
            let cfg: ProxyConfiguration
            switch spec.kind {
            case .http:
                cfg = ProxyConfiguration(httpCONNECTProxy: endpoint)
            case .https:
                cfg = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: NWProtocolTLS.Options())
            case .socks5:
                cfg = ProxyConfiguration(socksv5Proxy: endpoint)
            }
            if let user = spec.username, let pass = spec.password {
                cfg.applyCredential(username: user, password: pass)
            }
            return cfg
        case .failure(let err):
            recordEvent(actor: "identity", action: "proxy_invalid", target: space.name, status: "warn", detail: err.userMessage, tokens: 0, owasp: nil)
            return nil
        }
    }

    private func resolveProxyConfigurations(for space: SpaceModel, isEphemeralStore: Bool) -> [ProxyConfiguration] {
        if mdm.forceDLP, let dlp = makeLoopbackProxyConfig() {
            return [dlp]
        }
        if isEphemeralStore {
            if !isPrivate, let dlp = makeLoopbackProxyConfig() {
                return [dlp]
            }
            if let custom = makeCustomProxyConfig(for: space) {
                return [custom]
            }
            return []
        }
        if let custom = makeCustomProxyConfig(for: space) {
            return [custom]
        }
        return []
    }

    private func applyProxyConfiguration(for space: SpaceModel) {
        if let sid = space.dataStoreID, !space.isEphemeral, !isPrivate, !forceEphemeralStores,
           let ds = dataStoreCache[sid] {
            ds.proxyConfigurations = resolveProxyConfigurations(for: space, isEphemeralStore: false)
        } else if let eph = ephemeralStoreCache[space.id] {
            eph.proxyConfigurations = resolveProxyConfigurations(for: space, isEphemeralStore: true)
            ephemeralProxyConfiguredIDs.insert(space.id)
        }
    }

    func dataStore(for space: SpaceModel) -> WKWebsiteDataStore {
        guard let sid = space.dataStoreID, !space.isEphemeral, !isPrivate, !forceEphemeralStores else {
            // Isolate each ephemeral/private space into its own nonPersistent WKWebsiteDataStore.
            let ephStore: WKWebsiteDataStore
            if let cached = ephemeralStoreCache[space.id] {
                ephStore = cached
            } else {
                let created = WKWebsiteDataStore.nonPersistent()
                ephemeralStoreCache[space.id] = created
                ephStore = created
            }
            if !ephemeralProxyConfiguredIDs.contains(space.id) {
                let configs = resolveProxyConfigurations(for: space, isEphemeralStore: true)
                if !configs.isEmpty {
                    ephStore.proxyConfigurations = configs
                }
                ephemeralProxyConfiguredIDs.insert(space.id)
            }
            return ephStore
        }
        if let cached = dataStoreCache[sid] {
            return cached
        }
        let created = WKWebsiteDataStore(forIdentifier: sid)
        let configs = resolveProxyConfigurations(for: space, isEphemeralStore: false)
        if !configs.isEmpty {
            created.proxyConfigurations = configs
        }
        dataStoreCache[sid] = created
        return created
    }

    func createCDPContext(id: String) -> WKWebsiteDataStore {
        if let existing = cdpContextStores[id] { return existing }
        let ds = WKWebsiteDataStore.nonPersistent()
        if let cfg = makeLoopbackProxyConfig(), !isPrivate || mdm.forceDLP {
            ds.proxyConfigurations = [cfg]
        }
        cdpContextStores[id] = ds
        return ds
    }

    func hasCDPContext(id: String) -> Bool {
        cdpContextStores[id] != nil
    }

    func disposeCDPContext(id: String) {
        purgeRecentlyClosed(browserContextID: id)
        guard let ds = cdpContextStores.removeValue(forKey: id) else { return }
        ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    }

    func purgeRecentlyClosed(browserContextID id: String) {
        recentlyClosed.removeAll { $0.browserContextID == id }
    }

    func dataStore(forContextID id: String?) -> WKWebsiteDataStore {
        if let id, !id.isEmpty, id != "kestrel-default-context" {
            return createCDPContext(id: id)
        }
        return dataStore(for: activeSpace)
    }

    func compileContentRuleLists(completion: (@MainActor () -> Void)? = nil) {
        let stats = KestrelCoreBridge.shieldStats()
        latestShieldStats = stats
        let hash = stats.rules_hash ?? "default"
        let slotCount = min(5, max(1, KestrelCoreBridge.contentRuleSlotCount()))
        guard let ruleStore = WKContentRuleListStore.default() else {
            completion?()
            return
        }
        let group = DispatchGroup()
        var compiledByIndex: [Int: WKContentRuleList] = [:]
        let lock = NSLock()
        var cacheHits = 0

        for idx in 0..<slotCount {
            let identifier = "kestrel-shield-\(hash)-slot-\(idx)"
            group.enter()
            ruleStore.lookUpContentRuleList(forIdentifier: identifier) { cached, _ in
                if let cached {
                    lock.lock()
                    compiledByIndex[idx] = cached
                    cacheHits += 1
                    lock.unlock()
                    group.leave()
                    return
                }
                // Cache miss: fetch single slot JSON directly (no double-encoded JSON array spike).
                let slotJSON = KestrelCoreBridge.contentRuleSlot(at: idx)
                ruleStore.compileContentRuleList(
                    forIdentifier: identifier,
                    encodedContentRuleList: slotJSON
                ) { list, _ in
                    if let list {
                        lock.lock()
                        compiledByIndex[idx] = list
                        lock.unlock()
                    }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            // Release Rust-side JSON copies now that WebKit owns the compiled bytecode cache.
            KestrelCoreBridge.releaseContentRuleSlots()
            let ordered = (0..<slotCount).compactMap { compiledByIndex[$0] }
            self?.compiledRuleLists = ordered
            self?.compiledRuleListsVersion += 1
            self?.refreshShieldStats(force: true)
            let detail = cacheHits == slotCount
                ? "Loaded \(ordered.count) / 5 cached WebKit rule slots (\(hash))"
                : "Compiled \(ordered.count) / 5 WebKit rule slots (\(cacheHits) cached, hash=\(hash))"
            self?.recordEvent(
                actor: "shield", action: "compile_slots", target: "WKContentRuleList",
                status: "ok", detail: detail,
                tokens: 0, owasp: nil
            )
            self?.markDirty([.shield, .agents, .logs])
            Task { @MainActor in
                await DataMaintenanceService.gcStaleContentRuleLists(keepingHash: hash)
            }
            completion?()
        }
    }

    @discardableResult
    func openTab(urlString: String = "kestrel://start", title: String? = nil, spaceID: UUID? = nil, pinned: Bool = false, parentID: UUID? = nil, agentOwned: Bool = false, activate: Bool = true, notify: Bool = true, browserContextID: String? = nil) -> BrowserTabModel {
        let sid = spaceID ?? activeSpaceID
        let tab = makeTab(spaceID: sid, title: title ?? displayTitle(for: urlString), url: urlString, pinned: pinned, parentID: parentID, agentOwned: agentOwned, browserContextID: browserContextID)
        tabs.append(tab)
        if sid == activeSpaceID && activate {
            activeTabID = tab.id
        }
        scheduleSave()
        if notify { onChange?() }
        return tab
    }

    func closeTab(id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: idx)
        if let h = activeHandoff, h.status == .waiting, h.tabID == id {
            resolveHandoff(id: h.id, cancelled: true)
        }
        onCloseTab?(id)
        if removed.browserContextID == nil {
            recentlyClosed.insert(removed, at: 0)
            if recentlyClosed.count > 20 { recentlyClosed.removeLast() }
        }
        splitTabIDs.removeAll { $0 == id }
        if splitLayout == .quad && splitTabIDs.count < 4 {
            splitLayout = splitTabIDs.count >= 2 ? .dual : .single
        } else if splitTabIDs.count < 2 {
            splitLayout = .single
        }
        if activeTabID == id {
            let candidates = tabsInActiveSpace
            activeTabID = candidates.last?.id ?? openTab(urlString: "kestrel://start", spaceID: activeSpaceID).id
        }
        scheduleSave()
        onChange?()
    }

    func reopenLastClosed() {
        guard let last = recentlyClosed.first else { return }
        recentlyClosed.removeFirst()
        var restored = last
        restored.isHibernated = false
        restored.lastActiveAt = Date()
        tabs.append(restored)
        activeSpaceID = restored.spaceID
        activeTabID = restored.id
        scheduleSave()
        onChange?()
    }

    func switchSpace(id: UUID) {
        guard spaces.contains(where: { $0.id == id }) else { return }
        activeSpaceID = id
        splitLayout = .single
        splitTabIDs = []
        if let existing = tabsInActiveSpace.first {
            activeTabID = existing.id
        } else {
            activeTabID = openTab(urlString: "kestrel://start", spaceID: id).id
        }
        scheduleSave()
        onChange?()
    }

    func cycleSpace(delta: Int) {
        guard let idx = spaces.firstIndex(where: { $0.id == activeSpaceID }) else { return }
        let next = (idx + delta + spaces.count) % spaces.count
        switchSpace(id: spaces[next].id)
    }

    func cycleSplitLayout() {
        let next: SplitLayout
        switch splitLayout {
        case .single: next = .dual
        case .dual: next = .quad
        case .quad: next = .single
        }
        splitLayout = next
        guard next != .single else {
            splitTabIDs = []
            onChange?()
            return
        }
        var pool: [UUID] = []
        if let a = activeTabID { pool.append(a) }
        for t in tabsInActiveSpace where !pool.contains(t.id) && pool.count < next.rawValue {
            pool.append(t.id)
        }
        while pool.count < next.rawValue {
            let extra = openTab(urlString: pool.count == 1 ? "kestrel://start#shields" : "kestrel://start#agents")
            pool.append(extra.id)
        }
        splitTabIDs = pool
        onChange?()
    }

    func hibernateIdleTabs(olderThan seconds: TimeInterval? = nil) {
        let candidates = hibernationCandidates(olderThan: seconds)
        guard !candidates.isEmpty else { return }
        guard let veto = hibernationVeto else {
            commitHibernation(candidates, olderThan: seconds)
            return
        }
        Task { @MainActor [weak self] in
            var approved: [UUID] = []
            for id in candidates where !(await veto(id)) {
                approved.append(id)
            }
            self?.commitHibernation(approved, olderThan: seconds)
        }
    }

    /// Tabs eligible for hibernation: not active, not in a visible split pane, not pinned,
    /// not internal dashboards, not already hibernated, and idle for at least `seconds`.
    func hibernationCandidates(olderThan seconds: TimeInterval? = nil, now: Date = Date()) -> [UUID] {
        let effectiveMins = PowerMonitor.effectiveHibernationMinutes(
            baseMinutes: hibernationMinutes,
            state: PowerMonitor.currentState(),
            userForcedLowPower: lowPowerModeEnabled
        )
        let threshold = seconds ?? TimeInterval(effectiveMins * 60)
        let visible = Set(splitLayout == .single ? [] : splitTabIDs)
        return tabs.compactMap { tab in
            if tab.id == activeTabID || visible.contains(tab.id) || tab.isPinned || tab.isHibernated
                || tab.urlString.hasPrefix("kestrel://") {
                return nil
            }
            return now.timeIntervalSince(tab.lastActiveAt) >= threshold ? tab.id : nil
        }
    }

    private func commitHibernation(_ ids: [UUID], olderThan seconds: TimeInterval?) {
        // Re-validate: the user may have switched tabs or closed some while the veto awaited.
        let stillEligible = Set(hibernationCandidates(olderThan: seconds))
        var count = 0
        for id in ids where stillEligible.contains(id) {
            guard let i = tabs.firstIndex(where: { $0.id == id }) else { continue }
            tabs[i].isHibernated = true
            onHibernateTab?(id)
            count += 1
        }
        if count > 0 {
            recordEvent(actor: "system", action: "hibernate_tabs", target: "\(count) tabs", status: "ok", detail: "Released WebContent memory for inactive tabs", tokens: 0, owasp: nil)
            onChange?()
        }
    }

    private func stampActivity(_ id: UUID?) {
        guard let id, let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].lastActiveAt = Date()
    }

    func applyImportedData(_ result: ImportResultDTO) {
        importedBookmarks = result.bookmarks + importedBookmarks
        if importedBookmarks.count > 200 {
            importedBookmarks = Array(importedBookmarks.prefix(200))
        }
        bookmarksStore.addBatch(result.bookmarks.map { ($0.title, $0.url, $0.folder) })
        for spName in result.spaces.prefix(3) where !spaces.contains(where: { $0.name.lowercased() == spName.lowercased() }) {
            let sid = UUID()
            spaces.append(SpaceModel(id: sid, name: spName, dataStoreID: sid, policy: .readonly, isEphemeral: false, shieldEnabled: true))
        }
        scheduleSave()
        recordEvent(actor: "importer", action: "import_offline", target: result.browser_id, status: "ok", detail: result.note, tokens: 0, owasp: nil)
        markDirty([.space, .bookmarks])
    }

    func exportVaultPayloadJSON() -> String {
        let exportedBookmarks: [[String: String]]
        if !bookmarksStore.items.isEmpty {
            exportedBookmarks = bookmarksStore.items.prefix(100).map { ["title": $0.title, "url": $0.url, "folder": $0.folder] }
        } else {
            exportedBookmarks = importedBookmarks.prefix(100).map { ["title": $0.title, "url": $0.url, "folder": $0.folder] }
        }
        let obj: [String: Any] = [
            "spaces": spaces.map { ["name": $0.name, "policy": $0.policy.rawValue, "ephemeral": $0.isEphemeral] },
            "bookmarks": exportedBookmarks,
            "disabledShieldHosts": Array(disabledShieldHosts)
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    func updateTab(id: UUID, url: String? = nil, title: String? = nil, incrementBlocked: Int = 0) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        var dirty: StoreDirtyFlags = []
        if let url, tabs[idx].urlString != url {
            tabs[idx].urlString = url
            dirty.insert(.tabs)
            if !isPrivate {
                dataMaintenance.recordOriginVisit(urlString: url)
            }
        }
        if let title, !title.isEmpty, tabs[idx].title != title {
            tabs[idx].title = title
            dirty.insert(.tabs)
        }
        if incrementBlocked > 0 {
            tabs[idx].blockedCount += incrementBlocked
            dirty.insert(.shield)
        }
        // Only user/navigation updates refresh activity; blocked tracker pings must not keep idle tabs awake.
        if dirty.contains(.tabs) {
            tabs[idx].lastActiveAt = Date()
            tabs[idx].isHibernated = false
            scheduleSave()
        }
        if !dirty.isEmpty {
            markDirty(dirty)
        }
    }

    func setTabLoading(id: UUID, isLoading: Bool) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        guard tabs[idx].isLoading != isLoading else { return }
        tabs[idx].isLoading = isLoading
        markDirty(.tabs)
    }

    func setTabMediaState(id: UUID, isPlaying: Bool? = nil, isMuted: Bool? = nil) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        var changed = false
        if let isPlaying, tabs[idx].isPlayingAudio != isPlaying {
            tabs[idx].isPlayingAudio = isPlaying
            changed = true
        }
        if let isMuted, tabs[idx].isMuted != isMuted {
            tabs[idx].isMuted = isMuted
            changed = true
        }
        if changed {
            markDirty(.tabs)
        }
    }

    @discardableResult
    func toggleTabMute(id: UUID) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return false }
        let next = !tabs[idx].isMuted
        tabs[idx].isMuted = next
        markDirty(.tabs)
        return next
    }

    func updateActiveTab(url: String? = nil, title: String? = nil, incrementBlocked: Int = 0) {
        guard let id = activeTabID else { return }
        updateTab(id: id, url: url, title: title, incrementBlocked: incrementBlocked)
    }

    func toggleLockdownOnActiveTab() {
        guard let id = activeTabID, let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].isLockdown.toggle()
        let state = tabs[idx].isLockdown ? "enabled" : "disabled"
        scheduleSave()
        recordEvent(actor: "user", action: "lockdown_tab", target: tabs[idx].urlString, status: "ok", detail: "JIT-disabled Lockdown \(state)", tokens: 0, owasp: "ASI05")
        onChange?()
    }

    func setActivePolicy(_ policy: AgentPolicy) {
        guard let idx = spaces.firstIndex(where: { $0.id == activeSpaceID }) else { return }
        let effective = Self.enforceMinPolicy(policy, minPolicy: mdm.minPolicy)
        spaces[idx].policy = effective
        scheduleSave()
        recordEvent(actor: "user", action: "policy_change", target: spaces[idx].name, status: "ok", detail: "Policy set to \(effective.displayName)", tokens: 0, owasp: nil)
        onChange?()
    }

    func recordEvent(
        actor: String,
        action: String,
        target: String,
        status: String,
        detail: String,
        tokens: Int,
        owasp: String?,
        originatingPrompt: String? = nil,
        approvedAt: String? = nil
    ) {
        let ev = AgentEventRecord(
            id: UUID(), timestamp: Date(), actor: actor, action: action,
            target: target, status: status, detail: detail, tokensUsed: tokens,
            owaspID: owasp, originatingPrompt: originatingPrompt, approvedAt: approvedAt
        )
        agentEventRing.append(ev)
        let sid = activeSpaceID.uuidString
        let enrichedDetail: String
        if let originatingPrompt, !originatingPrompt.isEmpty {
            enrichedDetail = "\(detail) | prompt=\(String(originatingPrompt.prefix(64)))"
        } else {
            enrichedDetail = detail
        }
        if !isPrivate {
            auditQueue.async {
                KestrelCoreBridge.auditAppend(sessionID: sid, actor: actor, action: action, target: target, status: status, detail: enrichedDetail)
            }
        }
        markDirty([.agents, .logs])
    }

    private func startHibernationLoop() {
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.hibernateIdleTabs()
            }
        }
        // Lets macOS coalesce this wakeup with other timers (App Nap / energy friendly).
        timer.tolerance = 15
        hibernationTimer = timer
    }

    private func makeTab(spaceID: UUID, title: String, url: String, pinned: Bool = false, parentID: UUID? = nil, agentOwned: Bool = false, browserContextID: String? = nil) -> BrowserTabModel {
        BrowserTabModel(
            id: UUID(), spaceID: spaceID, title: title, urlString: url,
            isPinned: pinned, isHibernated: false, isLockdown: false, isAgentOwned: agentOwned,
            parentTabID: parentID, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [],
            browserContextID: browserContextID
        )
    }

    nonisolated static func friendlyDashboardTitle(for urlString: String) -> String {
        if urlString.hasPrefix("kestrel://webmcp-demo") { return "WebMCP Demo" }
        guard urlString.hasPrefix("kestrel://start") else { return "New Tab" }
        let hash = urlString.split(separator: "#", maxSplits: 1).dropFirst().first.map(String.init)?.lowercased() ?? ""
        switch hash {
        case "shields": return "Shields"
        case "downloads": return "Downloads"
        case "bookmarks": return "Bookmarks"
        case "history": return "History"
        case "data", "privacy", "storage": return "Data & Privacy"
        case "profiles", "spaces", "settings": return "Profiles"
        case "extensions": return "Extensions"
        case "import": return "Import"
        case "automation", "agents": return "Automation"
        default: return "New Tab"
        }
    }

    private func displayTitle(for urlString: String) -> String {
        if urlString.hasPrefix("kestrel://") {
            if isPrivate && urlString == "kestrel://start" { return "Private Tab" }
            return Self.friendlyDashboardTitle(for: urlString)
        }
        return URL(string: urlString)?.host ?? (isPrivate ? "Private Tab" : "New Tab")
    }
}
