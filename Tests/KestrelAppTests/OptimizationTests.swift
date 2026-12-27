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
        let store = BrowserStore(isPrivate: true)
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

    @Test func devToolsEvalScriptReusesSharedJSONLiteral() {
        let js = DevToolsScripts.evalConsoleExpressionJS("1 + \"a\\nb\"")
        #expect(js.contains(#"1 + \"a\\nb\""#))
    }
}
