import Foundation
import Testing
@testable import KestrelApp

@Suite("Data Retention & Storage Cleanup")
struct DataRetentionTests {
    @Test func policyDefaultsAreSafeAndClampingHonorsMDM() {
        let def = DataRetentionPolicy()
        #expect(def.autoCleanEnabled == true)
        #expect(def.cacheRetentionDays == 7)
        #expect(def.downloadHistoryDays == 14)
        #expect(def.auditRetentionDays == 14)
        #expect(def.idleSiteDataDays == 0) // Never auto-logout by default
        #expect(def.clearLogsOnQuit == false)

        let wild = DataRetentionPolicy(
            autoCleanEnabled: true,
            cacheRetentionDays: 999,
            downloadHistoryDays: -5,
            auditRetentionDays: 500,
            auditMaxBytes: 100,
            idleSiteDataDays: 999,
            clearLogsOnQuit: true
        )
        let clamped = wild.clamped(mdmMaxCacheDays: 10)
        #expect(clamped.cacheRetentionDays == 10)
        #expect(clamped.downloadHistoryDays == 0)
        #expect(clamped.auditRetentionDays == 365)
        #expect(clamped.auditMaxBytes == 1_048_576)
        #expect(clamped.idleSiteDataDays == 365)

        let offWithMDM = DataRetentionPolicy(cacheRetentionDays: 0).clamped(mdmMaxCacheDays: 7)
        #expect(offWithMDM.cacheRetentionDays == 7)
    }

    @Test func clearTimeRangeCutoffsAreOrdered() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(ClearTimeRange.lastHour.cutoffDate(now: now) > ClearTimeRange.last24Hours.cutoffDate(now: now))
        #expect(ClearTimeRange.last24Hours.cutoffDate(now: now) > ClearTimeRange.last7Days.cutoffDate(now: now))
        #expect(ClearTimeRange.last7Days.cutoffDate(now: now) > ClearTimeRange.allTime.cutoffDate(now: now))
        #expect(ClearTimeRange.allTime.cutoffDate(now: now) == .distantPast)
    }

    @Test func staleRuleListIdentifiersTargetsOnlyOldShieldHashes() {
        let ids = [
            "kestrel-shield-abc123-slot-0",
            "kestrel-shield-abc123-slot-1",
            "kestrel-shield-old999-slot-0",
            "kestrel-shield-old999-slot-2",
            "other-extension-rule",
        ]
        let stale = DataMaintenanceService.staleRuleListIdentifiers(all: ids, keepingHash: "abc123")
        #expect(stale == ["kestrel-shield-old999-slot-0", "kestrel-shield-old999-slot-2"])
    }

    @Test func hostProtectionAndDomainVisitLookupMatchSubdomains() {
        let protected: Set<String> = ["mail.google.com", "github.com"]
        #expect(DataMaintenanceService.isHostProtected("google.com", protectedHosts: protected))
        #expect(DataMaintenanceService.isHostProtected("mail.google.com", protectedHosts: protected))
        #expect(DataMaintenanceService.isHostProtected("github.com", protectedHosts: protected))
        #expect(!DataMaintenanceService.isHostProtected("example.com", protectedHosts: protected))

        let index: [String: TimeInterval] = [
            "docs.example.com": 200,
            "example.com": 100,
            "other.org": 500,
        ]
        #expect(DataMaintenanceService.latestVisitTimestamp(forDomain: "example.com", in: index) == 200)
        #expect(DataMaintenanceService.latestVisitTimestamp(forDomain: "missing.test", in: index) == nil)
    }

    @Test func trimOriginAccessRetainsNewestEntriesOnly() {
        var index: [String: TimeInterval] = [:]
        for i in 1...10 {
            index["site-\(i).example"] = TimeInterval(i * 100)
        }
        let trimmed = DataMaintenanceService.trimOriginAccess(index, maxEntries: 3)
        #expect(trimmed.count == 3)
        #expect(trimmed["site-10.example"] == 1000)
        #expect(trimmed["site-9.example"] == 900)
        #expect(trimmed["site-8.example"] == 800)
        #expect(trimmed["site-1.example"] == nil)
    }

    @Test @MainActor func storeClearLogsAndClosedTabsEmptiesBuffers() {
        let store = BrowserStore(isPrivate: true)
        store.recordNetworkEvent(url: "https://example.com", method: "GET", status: "200", source: "fetch", detail: "")
        store.recordConsoleEvent(level: "log", message: "hello", source: "test")
        store.recordShieldBlock(url: "https://ads.example/a.js", rule: "||ads.example^", layer: "rust", latencyUs: 2.1)
        store.openTab(urlString: "https://example.com")
        if let activeID = store.activeTabID {
            store.closeTab(id: activeID)
        }
        #expect(store.totalRuntimeLogCount > 0)
        #expect(!store.recentlyClosed.isEmpty)

        store.clearRuntimeLogs()
        store.clearRecentlyClosed()
        #expect(store.totalRuntimeLogCount == 0)
        #expect(store.recentlyClosed.isEmpty)
    }

    @Test @MainActor func privateStoreSkipsAutoRetentionAndOriginTracking() async {
        let store = BrowserStore(isPrivate: true)
        store.dataMaintenance.updatePolicy(DataRetentionPolicy(idleSiteDataDays: 7))
        store.dataMaintenance.recordOriginVisit(urlString: "https://private.example")
        let res = await store.dataMaintenance.runAutoRetentionIfDue(force: true)
        #expect(res.clearedCachesStores == 0)
        #expect(res.clearedDownloads == 0)
        #expect(res.prunedAuditEntries == 0)
        #expect(res.expiredSiteRecords == 0)
    }

    @Test @MainActor func downloadManagerPruneAndClearRespectActiveAndCutoffs() {
        let dm = DownloadManager(isPrivate: true)
        dm.recordExternalDownload(filename: "file-a.zip", destinationURL: URL(fileURLWithPath: "/tmp/file-a.zip"), bytes: 100)
        let cutoff = Date().addingTimeInterval(60)
        // file-a.zip finished "now", which is strictly before cutoff (+60s).
        let pruned = dm.pruneFinished(olderThan: cutoff)
        #expect(pruned == 1)
        #expect(dm.items.isEmpty)

        dm.recordExternalDownload(filename: "file-b.zip", destinationURL: URL(fileURLWithPath: "/tmp/file-b.zip"), bytes: 200)
        // Finished "now", which is after (-60s), so manual clearFinished(since: -60s) removes it.
        let cleared = dm.clearFinished(since: Date().addingTimeInterval(-60))
        #expect(cleared == 1)
        #expect(dm.items.isEmpty)
    }

    @Test func friendlyTitlesMapDataAliases() {
        #expect(BrowserStore.friendlyDashboardTitle(for: "kestrel://start#data") == "Data & Privacy")
        #expect(BrowserStore.friendlyDashboardTitle(for: "kestrel://start#privacy") == "Data & Privacy")
        #expect(BrowserStore.friendlyDashboardTitle(for: "kestrel://start#storage") == "Data & Privacy")
    }

    @Test func rustStorageStatsBridgeDecodesCleanly() {
        let stats = KestrelCoreBridge.storageStats()
        #expect(!stats.audit_path.isEmpty)
    }
}
