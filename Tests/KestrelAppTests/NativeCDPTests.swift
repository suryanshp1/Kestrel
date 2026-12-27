import Foundation
import Testing
@testable import KestrelApp

private final class ResultBox: @unchecked Sendable {
    var value: [String: Any]?
}

@Suite("Native Kestrel CDP Bridge")
struct NativeCDPTests {
    @Test func cdpToolsHaveExtendedTimeouts() {
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_navigate") >= 15)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_create_target") >= 15)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_screenshot") >= 15)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_print_pdf") >= 15)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_eval") >= 10)
    }

    @Test @MainActor func agentEngineCDPServerStopsCleanlyWhenIdle() {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)
        #expect(!engine.isCDPServerRunning)
        engine.stopCDPServer()
        #expect(!engine.isCDPServerRunning)
    }

    @Test @MainActor func cdpListTargetsReturnsOpenTabsInActiveSpace() async {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)
        _ = store.openTab(urlString: "https://example.com", title: "Example")

        let box = ResultBox()
        let handled = engine.handleCDPCommand(tool: "cdp_list_targets", args: [:], store: store) { res in
            box.value = res
        }
        #expect(handled)
        #expect((box.value?["ok"] as? Bool) == true)
        let targets = box.value?["targets"] as? [[String: Any]] ?? []
        #expect(targets.count >= 1)
        #expect(targets.contains(where: { ($0["url"] as? String) == "https://example.com" }))
    }

    @Test @MainActor func cdpCreateTargetBlocksUnsafeSchemes() {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)
        let box = ResultBox()
        let handled = engine.handleCDPCommand(
            tool: "cdp_create_target",
            args: ["url": "file:///etc/passwd"],
            store: store
        ) { res in
            box.value = res
        }
        #expect(handled)
        #expect((box.value?["ok"] as? Bool) == false)
        #expect((box.value?["blocked"] as? Bool) == true)
    }

    @Test @MainActor func cdpNonCDPPrefixReturnsFalse() {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)
        let handled = engine.handleCDPCommand(tool: "tabs_list", args: [:], store: store) { _ in }
        #expect(!handled)
    }

    @Test @MainActor func cdpCloseTargetAcceptsCamelCaseTargetId() {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)
        let tab = store.openTab(urlString: "https://example.com", title: "CamelCase")

        let box = ResultBox()
        let handled = engine.handleCDPCommand(
            tool: "cdp_close_target",
            args: ["targetId": tab.id.uuidString],
            store: store
        ) { res in
            box.value = res
        }
        #expect(handled)
        #expect((box.value?["ok"] as? Bool) == true)
        #expect(!store.tabs.contains(where: { $0.id == tab.id }))
    }

    @Test @MainActor func approvalSheetSanitizesBidiAndControlChars() {
        let dirty = "example.com\u{202E}moc.live\u{200B}\u{0007}"
        let clean = ApprovalSheetPresenter.sanitizeDisplayText(dirty)
        #expect(!clean.contains("\u{202E}"))
        #expect(!clean.contains("\u{200B}"))
        #expect(!clean.contains("\u{0007}"))
        #expect(clean == "example.commoc.live")
    }
}
