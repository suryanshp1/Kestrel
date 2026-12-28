import Foundation
import Testing
@testable import KestrelApp

@Suite("CTO Optimizations & Safety Regressions")
struct OptimizationTests {
    @Test func ringBufferMaintainsOrderCapacityAndDelta() {
        var ring = RingBuffer<Int>(capacity: 4)
        #expect(ring.isEmpty)
        #expect(ring.newestFirst().isEmpty)
        #expect(ring.delta(sinceSeq: 0).isEmpty)

        ring.append(10)
        ring.append(20)
        let mark = ring.latestSeq
        ring.append(30)
        ring.append(40)
        ring.append(50) // evicts 10

        #expect(ring.count == 4)
        #expect(ring.latestSeq == 5)
        #expect(ring.newestFirst() == [50, 40, 30, 20])
        #expect(ring.newestFirst(limit: 2) == [50, 40])
        #expect(ring.delta(sinceSeq: mark) == [30, 40, 50])
        #expect(ring.delta(sinceSeq: 0) == [20, 30, 40, 50])

        ring.removeAll { $0 % 20 == 0 } // drops 20, 40
        #expect(ring.count == 2)
        #expect(ring.newestFirst() == [50, 30])

        ring.clear()
        #expect(ring.isEmpty)
        #expect(ring.count == 0)
    }

    @Test func dirtyFlagsIsolateLogUpdatesFromTabReloads() {
        let logsOnly: StoreDirtyFlags = [.logs]
        #expect(logsOnly.contains(.logs))
        #expect(!logsOnly.contains(.tabs))
        #expect(!logsOnly.contains(.space))

        let combined: StoreDirtyFlags = [.shield, .logs]
        #expect(combined.contains(.shield))
        #expect(combined.contains(.logs))
        #expect(!combined.contains(.agents))
    }

    @Test func replayJSONEscapesSpecialCharactersCleanly() {
        let jsonStr = AgentDrawerView.encodeReplayJSON([
            "actor": "mcp",
            "action": "fill_ref",
            "target": "https://example.com/path?a=\"1\"&b=2",
            "status": "blocked",
            "detail": "line1\nline2\t\"quoted\"\\slash",
        ])
        let data = Data(jsonStr.utf8)
        let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        #expect(parsed != nil)
        #expect(parsed?["detail"] == "line1\nline2\t\"quoted\"\\slash")
        #expect(parsed?["target"] == "https://example.com/path?a=\"1\"&b=2")
    }

    @Test func aiProviderUsesHeaderAuthAndExplicitTimeouts() {
        let secret = "test-secret-key-12345"

        let geminiReq = KestrelAI.buildRequest(for: .geminiBYO, prompt: "hi", apiKey: secret)
        #expect(geminiReq != nil)
        #expect(geminiReq?.url?.query == nil)
        #expect(!(geminiReq?.url?.absoluteString.contains(secret) ?? true))
        #expect(geminiReq?.value(forHTTPHeaderField: "x-goog-api-key") == secret)
        #expect((geminiReq?.timeoutInterval ?? 0) > 0 && (geminiReq?.timeoutInterval ?? 0) <= 30)

        let claudeReq = KestrelAI.buildRequest(for: .anthropicBYO, prompt: "hi", apiKey: secret)
        #expect(claudeReq?.value(forHTTPHeaderField: "x-api-key") == secret)
        #expect((claudeReq?.timeoutInterval ?? 0) <= 30)

        let openaiReq = KestrelAI.buildRequest(for: .openaiBYO, prompt: "hi", apiKey: secret)
        #expect(openaiReq?.value(forHTTPHeaderField: "Authorization") == "Bearer \(secret)")
        #expect((openaiReq?.timeoutInterval ?? 0) <= 30)

        #expect(KestrelAI.buildRequest(for: .geminiBYO, prompt: "hi", apiKey: nil) == nil)
        #expect(KestrelAI.buildRequest(for: .geminiBYO, prompt: "hi", apiKey: "") == nil)
    }

    @Test func bridgeAuditLogPathReturnsValidPathAndProxyHandlesStop() {
        let path = KestrelCoreBridge.auditLogPath()
        #expect(!path.isEmpty)
        if let custom = ProcessInfo.processInfo.environment["KESTREL_AUDIT_PATH"],
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            #expect(path == custom.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            #expect(path.hasSuffix(".jsonl"))
        }

        let proxy = KestrelCoreBridge.startProxy(allowlist: ["example.com"], profile: "lockdown")
        #expect(proxy != nil)
        #expect(proxy?.running == true)
        #expect((proxy?.port ?? 0) > 0)
        KestrelCoreBridge.stopProxy()
    }

    @Test func legacySpaceModelDecodesWithoutIdentityFields() {
        let legacyJSON = #"{"id":"11111111-1111-4111-8111-111111111111","name":"Work","dataStoreID":"11111111-1111-4111-8111-111111111111","policy":"trusted","isEphemeral":false,"shieldEnabled":true}"#
        let decoded = KestrelCoreBridge.decodeJSON(SpaceModel.self, data: Data(legacyJSON.utf8))
        #expect(decoded != nil)
        #expect(decoded?.name == "Work")
        #expect(decoded?.policy == .trusted)
        #expect(decoded?.allowPrivateNetwork == false)
        #expect(decoded?.proxyTemplate == nil)
    }

    @Test @MainActor func storeCoalescesDirtyFlagsOnMainActor() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        var batches: [StoreDirtyFlags] = []
        store.onDirty = { flags in batches.append(flags) }

        store.recordConsoleEvent(level: "warn", message: "one", source: "example.com")
        store.recordNetworkEvent(url: "https://example.com/a", method: "GET", status: "200", source: "fetch", detail: "")
        store.recordShieldBlock(url: "https://doubleclick.net/ad.js", rule: "||doubleclick.net^", layer: "L1", latencyUs: 4.1)

        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(batches.count == 1)
        #expect(batches[0].contains(.logs))
        #expect(batches[0].contains(.shield))
        #expect(!batches[0].contains(.tabs))
        #expect(!batches[0].contains(.space))
        store.shutdown()
    }

    @Test @MainActor func ruleListsVersionInitializesCleanlyAndTabTracksAppliedVersion() {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        #expect(store.compiledRuleListsVersion == 0)
        guard let tab = store.activeTab else {
            Issue.record("expected initial tab")
            store.shutdown()
            return
        }
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        #expect(host.lastAppliedRuleListsVersion == 0)
        host.applyShieldRules(enabled: true, ruleLists: [], version: 3)
        #expect(host.lastAppliedRuleListsVersion == 3)
        #expect(host.lastAppliedShieldEnabled == true)
        host.teardown()
        store.shutdown()
    }

    @Test func devToolsEvalScriptReusesSharedJSONLiteral() {
        let js = DevToolsScripts.evalConsoleExpressionJS("1 + \"a\\nb\"")
        #expect(js.contains(#"1 + \"a\\nb\""#))
    }

    @Test @MainActor func hibernationCandidatesProtectActiveSplitPinnedAndInternalTabs() {
        let store = BrowserStore(isPrivate: true)
        let active = store.openTab(urlString: "https://active.example.com", title: "Active")
        let splitPeer = store.openTab(urlString: "https://split.example.com", title: "Split Peer")
        let pinned = store.openTab(urlString: "https://pinned.example.com", title: "Pinned", pinned: true)
        let internalTab = store.openTab(urlString: "kestrel://start#shields", title: "Shields")
        let idle = store.openTab(urlString: "https://idle.example.com", title: "Idle")

        store.activeTabID = active.id
        store.splitLayout = .dual
        store.splitTabIDs = [active.id, splitPeer.id]

        let old = Date().addingTimeInterval(-3600)
        for i in store.tabs.indices { store.tabs[i].lastActiveAt = old }

        let candidates = store.hibernationCandidates(olderThan: 60)
        #expect(candidates == [idle.id])
        #expect(!candidates.contains(active.id))
        #expect(!candidates.contains(splitPeer.id))
        #expect(!candidates.contains(pinned.id))
        #expect(!candidates.contains(internalTab.id))
        store.shutdown()
    }

    @Test @MainActor func switchingTabsStampsActivityAndVetoBlocksHibernation() async {
        let store = BrowserStore(isPrivate: true)
        let first = store.openTab(urlString: "https://first.example.com", title: "First")
        let second = store.openTab(urlString: "https://second.example.com", title: "Second")
        let third = store.openTab(urlString: "https://third.example.com", title: "Third")

        let stale = Date().addingTimeInterval(-3600)
        for i in store.tabs.indices { store.tabs[i].lastActiveAt = stale }

        // Third tab was active when opened, so switching to `first` stamps `third`.
        // Re-age `third` afterwards to verify the veto protects an actually-stale background tab.
        store.activeTabID = first.id
        store.activeTabID = second.id
        let firstAfterSwitch = store.tabs.first(where: { $0.id == first.id })!.lastActiveAt
        #expect(Date().timeIntervalSince(firstAfterSwitch) < 5)
        if let thirdIdx = store.tabs.firstIndex(where: { $0.id == third.id }) {
            store.tabs[thirdIdx].lastActiveAt = stale
        }

        // Third tab is stale; veto protects it from hibernation.
        var vetoed: [UUID] = []
        var hibernated: [UUID] = []
        store.onHibernateTab = { hibernated.append($0) }
        store.hibernationVeto = { id in
            vetoed.append(id)
            return id == third.id
        }
        store.hibernateIdleTabs(olderThan: 60)
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(vetoed.contains(third.id))
        #expect(!hibernated.contains(third.id))
        #expect(!hibernated.contains(first.id))
        #expect(store.tabs.first(where: { $0.id == third.id })?.isHibernated == false)

        // Without veto, stale tab hibernates cleanly.
        store.hibernationVeto = { _ in false }
        store.hibernateIdleTabs(olderThan: 60)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(hibernated == [third.id])
        #expect(store.tabs.first(where: { $0.id == third.id })?.isHibernated == true)
        store.shutdown()
    }

    @Test @MainActor func blockedCountUpdateDoesNotResetIdleOrTriggerTabReload() async {
        let store = BrowserStore(isPrivate: true)
        let tab = store.openTab(urlString: "https://ads.example.com", title: "Ads")
        let stale = Date().addingTimeInterval(-3600)
        if let idx = store.tabs.firstIndex(where: { $0.id == tab.id }) {
            store.tabs[idx].lastActiveAt = stale
            store.tabs[idx].isHibernated = true
        }
        var firstBatch: StoreDirtyFlags?
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var resumed = false
            store.onDirty = { flags in
                if !resumed {
                    resumed = true
                    firstBatch = flags
                    cont.resume()
                }
            }
            store.updateTab(id: tab.id, incrementBlocked: 3)
        }

        let updated = store.tabs.first(where: { $0.id == tab.id })!
        #expect(updated.blockedCount == 3)
        #expect(updated.isHibernated == true)
        #expect(updated.lastActiveAt == stale)
        #expect(firstBatch == [.shield])
        store.shutdown()
    }
}
