import Foundation
import Testing
@testable import KestrelApp

@Suite("Kestrel DevTools")
struct DevToolsTests {
    @Test func formattersHandleEdgeCases() {
        #expect(DevToolsFormat.bytes(0) == "—")
        #expect(DevToolsFormat.bytes(512) == "512 B")
        #expect(DevToolsFormat.bytes(2048) == "2.0 KB")
        #expect(DevToolsFormat.bytes(2 * 1024 * 1024) == "2.00 MB")

        #expect(DevToolsFormat.duration(0) == "—")
        #expect(DevToolsFormat.duration(0.45) == "0.45 ms")
        #expect(DevToolsFormat.duration(42.3) == "42 ms")
        #expect(DevToolsFormat.duration(1520) == "1.52 s")

        #expect(DevToolsFormat.boxValue(0) == "–")
        #expect(DevToolsFormat.boxValue(16.0) == "16")
        #expect(DevToolsFormat.boxValue(12.5) == "12.5")
    }

    @Test func safeCurlStubEscapesQuotesAndOmitsSecrets() {
        let curl = DevToolsFormat.safeCurlStub(url: "https://example.com/a'b", method: "post")
        #expect(curl == "curl -i -X POST 'https://example.com/a'\\''b'")
        #expect(!curl.contains("-H"))
        #expect(!curl.contains("Cookie"))
        #expect(!curl.contains("--data"))
    }

    @Test func networkMergeAndFiltersDeduplicateCorrectly() {
        let resources = [
            DevToolsResourceEntry(
                url: "https://example.com/app.js",
                name: "app.js",
                type: "script",
                method: "GET",
                status: "200",
                startTimeMs: 10,
                durationMs: 25,
                transferBytes: 4096,
                decodedBytes: 8192,
                blocked: false,
                rule: ""
            ),
            DevToolsResourceEntry(
                url: "https://example.com/api/data",
                name: "data",
                type: "fetch",
                method: "GET",
                status: "200",
                startTimeMs: 50,
                durationMs: 80,
                transferBytes: 512,
                decodedBytes: 1024,
                blocked: false,
                rule: ""
            )
        ]
        let blocks = [
            ShieldBlockEntry(id: UUID(), timestamp: Date(), url: "https://tracker.example/p.js", rule: "||tracker.example^", layer: "Layer 1", latencyUs: 2.1),
            ShieldBlockEntry(id: UUID(), timestamp: Date(), url: "https://tracker.example/p.js", rule: "||tracker.example^", layer: "Layer 1", latencyUs: 2.1)
        ]
        let live = [
            NetworkLogEntry(id: UUID(), timestamp: Date(), url: "https://example.com/api/data", method: "GET", status: "200", source: "fetch", detail: ""),
            NetworkLogEntry(id: UUID(), timestamp: Date(), url: "https://example.com/api/save", method: "POST", status: "500", source: "fetch", detail: "")
        ]

        let merged = DevToolsFormat.mergeNetworkEntries(resources: resources, shieldBlocks: blocks, liveEvents: live)
        #expect(merged.count == 4)
        #expect(merged.filter { DevToolsNetworkFilter.blocked.matches($0) }.count == 1)
        #expect(merged.filter { DevToolsNetworkFilter.fetchXHR.matches($0) }.count == 2)
        #expect(merged.filter { DevToolsNetworkFilter.code.matches($0) }.count == 1)
    }

    @Test func networkMergeEnrichesMissingWebKitResponseStatus() {
        let resources = [
            DevToolsResourceEntry(
                url: "http://127.0.0.1:18765/api/ok?cachebust=1",
                name: "ok",
                type: "fetch",
                method: "GET",
                status: "—",
                startTimeMs: 12,
                durationMs: 4.5,
                transferBytes: 0,
                decodedBytes: 0,
                blocked: false,
                rule: ""
            ),
            DevToolsResourceEntry(
                url: "http://127.0.0.1:18765/api/not-found",
                name: "not-found",
                type: "fetch",
                method: "GET",
                status: "—",
                startTimeMs: 20,
                durationMs: 3.0,
                transferBytes: 0,
                decodedBytes: 0,
                blocked: false,
                rule: ""
            )
        ]
        let live = [
            NetworkLogEntry(id: UUID(), timestamp: Date(), url: "http://127.0.0.1:18765/api/ok", method: "GET", status: "200", source: "fetch", detail: ""),
            NetworkLogEntry(id: UUID(), timestamp: Date(), url: "http://127.0.0.1:18765/api/not-found", method: "GET", status: "404", source: "fetch", detail: "")
        ]
        let merged = DevToolsFormat.mergeNetworkEntries(resources: resources, shieldBlocks: [], liveEvents: live)
        #expect(merged.count == 2)
        #expect(merged.first(where: { $0.name == "ok" })?.status == "200")
        #expect(merged.first(where: { $0.name == "ok" })?.durationMs == 4.5)
        #expect(merged.first(where: { $0.name == "not-found" })?.status == "404")
    }

    @Test func devToolsScriptsEscapeExpressionsAndUseSafeGuards() {
        let evalJS = DevToolsScripts.evalConsoleExpressionJS("1 + \"two\"\n+ 3")
        #expect(evalJS.contains(#"1 + \"two\"\n+ 3"#))
        #expect(evalJS.contains("[Circular]"))

        let picker = DevToolsScripts.startPickerJS
        #expect(picker.contains("requestAnimationFrame"))
        #expect(picker.contains("pointer-events:none"))
        #expect(picker.contains("devtoolsPickCoords"))
        #expect(picker.contains("Escape"))

        let inspect = DevToolsScripts.inspectJS(x: 42, y: 84, includeAllStyles: false)
        #expect(inspect.contains("elementFromPoint(42, 84)"))
        #expect(inspect.contains("data-kestrel-ref"))
        #expect(inspect.contains("opaqueTextTags"))
        #expect(inspect.contains("containerTags"))

        let page = DevToolsScripts.pageSnapshotJS
        #expect(page.contains("cookieNames"))
        #expect(page.contains("localStorage"))
        #expect(page.contains("sessionStorage"))
    }

    @Test @MainActor func storeScopesAndClearsConsoleLogsByTab() {
        let store = BrowserStore(isPrivate: true)
        let tabA = store.openTab(urlString: "https://example.com", title: "A")
        let tabB = store.openTab(urlString: "https://example.org", title: "B")

        store.recordConsoleEvent(level: "error", message: "boom A", source: "example.com", tabID: tabA.id)
        store.recordConsoleEvent(level: "warn", message: "warn B", source: "example.org", tabID: tabB.id)
        #expect(store.consoleLog.count == 2)

        store.clearConsoleLogs(for: tabA.id)
        #expect(store.consoleLog.count == 1)
        #expect(store.consoleLog.first?.tabID == tabB.id)
        store.shutdown()
    }
}
