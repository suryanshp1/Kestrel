import Foundation
import ImageIO
import Testing
import WebKit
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

    @Test @MainActor func cdpCreateTargetBlankUsesAboutBlankNotInternalOrigin() {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)
        let box = ResultBox()
        let handled = engine.handleCDPCommand(
            tool: "cdp_create_target",
            args: ["url": "about:blank"],
            store: store
        ) { res in
            box.value = res
        }
        #expect(handled)
        #expect((box.value?["ok"] as? Bool) == true)
        let tidString = box.value?["targetId"] as? String ?? ""
        let tab = store.tabs.first(where: { $0.id.uuidString == tidString })
        #expect(tab != nil)
        #expect(tab?.urlString == "about:blank")
    }

    @Test @MainActor func approvalSheetSanitizesBidiAndControlChars() {
        let dirty = "example.com\u{202E}moc.live\u{200B}\u{0007}"
        let clean = ApprovalSheetPresenter.sanitizeDisplayText(dirty)
        #expect(!clean.contains("\u{202E}"))
        #expect(!clean.contains("\u{200B}"))
        #expect(!clean.contains("\u{0007}"))
        #expect(clean == "example.commoc.live")
    }

    @Test @MainActor func cdpContextsUseDistinctNonPersistentDataStores() {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)

        let c1Box = ResultBox()
        _ = engine.handleCDPCommand(tool: "cdp_create_context", args: ["context_id": "ctx-a"], store: store) { c1Box.value = $0 }
        let c2Box = ResultBox()
        _ = engine.handleCDPCommand(tool: "cdp_create_context", args: ["context_id": "ctx-b"], store: store) { c2Box.value = $0 }

        #expect((c1Box.value?["ok"] as? Bool) == true)
        #expect((c2Box.value?["ok"] as? Bool) == true)

        let dsA = store.dataStore(forContextID: "ctx-a")
        let dsB = store.dataStore(forContextID: "ctx-b")
        #expect(!dsA.isPersistent)
        #expect(!dsB.isPersistent)
        #expect(dsA !== dsB)

        let disposeBox = ResultBox()
        _ = engine.handleCDPCommand(tool: "cdp_dispose_context", args: ["context_id": "ctx-a"], store: store) { disposeBox.value = $0 }
        #expect((disposeBox.value?["ok"] as? Bool) == true)
    }

    @Test @MainActor func ephemeralStoresEnvForcesNonPersistentPersonalSpace() {
        let store = BrowserStore(isPrivate: false, forceEphemeralStores: true)
        let ds = store.dataStore(for: store.activeSpace)
        #expect(!ds.isPersistent)
    }

    @Test @MainActor func cdpCreateTargetAttachesContextAndDisposeClosesTabs() {
        let store = BrowserStore(isPrivate: true)
        let engine = AgentEngine(store: store, startSocket: false)

        let createCtxBox = ResultBox()
        _ = engine.handleCDPCommand(tool: "cdp_create_context", args: ["context_id": "ctx-tabs"], store: store) { createCtxBox.value = $0 }
        #expect((createCtxBox.value?["ok"] as? Bool) == true)

        let createTargetBox = ResultBox()
        _ = engine.handleCDPCommand(
            tool: "cdp_create_target",
            args: ["url": "about:blank", "browser_context_id": "ctx-tabs"],
            store: store
        ) { createTargetBox.value = $0 }
        #expect((createTargetBox.value?["ok"] as? Bool) == true)
        let tid = createTargetBox.value?["targetId"] as? String ?? ""
        let createdTab = store.tabs.first(where: { $0.id.uuidString == tid })
        #expect(createdTab?.browserContextID == "ctx-tabs")

        let disposeBox = ResultBox()
        _ = engine.handleCDPCommand(tool: "cdp_dispose_context", args: ["context_id": "ctx-tabs"], store: store) { disposeBox.value = $0 }
        #expect((disposeBox.value?["ok"] as? Bool) == true)
        #expect(!store.tabs.contains(where: { $0.id.uuidString == tid }))
    }

    @MainActor
    private func awaitCDP(_ engine: AgentEngine, tool: String, args: [String: Any], store: BrowserStore) async -> [String: Any] {
        let box = ResultBox()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            _ = engine.handleCDPCommand(tool: tool, args: args, store: store) { res in
                box.value = res
                cont.resume()
            }
        }
        return box.value ?? [:]
    }

    @Test @MainActor func cdpCookieCommandsRespectContextIsolation() async {
        let store = BrowserStore(isPrivate: false, compileRuleListsOnInit: false, forceEphemeralStores: true)
        let engine = AgentEngine(store: store, startSocket: false)

        let c1 = ResultBox()
        _ = engine.handleCDPCommand(tool: "cdp_create_context", args: ["context_id": "ctx-cookie-a"], store: store) { c1.value = $0 }
        let c2 = ResultBox()
        _ = engine.handleCDPCommand(tool: "cdp_create_context", args: ["context_id": "ctx-cookie-b"], store: store) { c2.value = $0 }

        let setRes = await awaitCDP(
            engine,
            tool: "cdp_cookies_set",
            args: [
                "browser_context_id": "ctx-cookie-a",
                "cookies": [[
                    "name": "iso_test",
                    "value": "only-in-a",
                    "domain": "example.com",
                    "path": "/",
                ]],
            ],
            store: store
        )
        #expect((setRes["ok"] as? Bool) == true)

        let getA = await awaitCDP(engine, tool: "cdp_cookies_get", args: ["browser_context_id": "ctx-cookie-a"], store: store)
        let cookiesA = getA["cookies"] as? [[String: Any]] ?? []
        #expect(cookiesA.contains(where: { ($0["name"] as? String) == "iso_test" }))

        let getB = await awaitCDP(engine, tool: "cdp_cookies_get", args: ["browser_context_id": "ctx-cookie-b"], store: store)
        let cookiesB = getB["cookies"] as? [[String: Any]] ?? []
        #expect(!cookiesB.contains(where: { ($0["name"] as? String) == "iso_test" }))

        let defaultGet = await awaitCDP(engine, tool: "cdp_cookies_get", args: [:], store: store)
        let cookiesDefault = defaultGet["cookies"] as? [[String: Any]] ?? []
        #expect(!cookiesDefault.contains(where: { ($0["name"] as? String) == "iso_test" }))

        let clearRes = await awaitCDP(engine, tool: "cdp_cookies_clear", args: ["browser_context_id": "ctx-cookie-a"], store: store)
        #expect((clearRes["ok"] as? Bool) == true)

        let getAAfterClear = await awaitCDP(engine, tool: "cdp_cookies_get", args: ["browser_context_id": "ctx-cookie-a"], store: store)
        let cookiesAAfter = getAAfterClear["cookies"] as? [[String: Any]] ?? []
        #expect(!cookiesAAfter.contains(where: { ($0["name"] as? String) == "iso_test" }))
    }

    @Test @MainActor func cdpCookiesRejectStaleTargetAndUnknownContext() async {
        let store = BrowserStore(isPrivate: false, compileRuleListsOnInit: false, forceEphemeralStores: true)
        let engine = AgentEngine(store: store, startSocket: false)
        let staleUUID = UUID().uuidString

        for tool in ["cdp_cookies_get", "cdp_cookies_set", "cdp_cookies_clear"] {
            var staleArgs: [String: Any] = ["target_id": staleUUID]
            if tool == "cdp_cookies_set" { staleArgs["cookies"] = [] }
            let staleRes = await awaitCDP(engine, tool: tool, args: staleArgs, store: store)
            #expect((staleRes["ok"] as? Bool) == false)
            #expect((staleRes["error"] as? String) == "Target not found")

            var badUUIDArgs: [String: Any] = ["target_id": "not-a-uuid"]
            if tool == "cdp_cookies_set" { badUUIDArgs["cookies"] = [] }
            let badUUIDRes = await awaitCDP(engine, tool: tool, args: badUUIDArgs, store: store)
            #expect((badUUIDRes["ok"] as? Bool) == false)
            #expect((badUUIDRes["error"] as? String) == "Target not found")

            var unknownCtxArgs: [String: Any] = ["browser_context_id": "ctx-never-created"]
            if tool == "cdp_cookies_set" { unknownCtxArgs["cookies"] = [] }
            let unknownCtxRes = await awaitCDP(engine, tool: tool, args: unknownCtxArgs, store: store)
            #expect((unknownCtxRes["ok"] as? Bool) == false)
            #expect(!store.hasCDPContext(id: "ctx-never-created"))

            var wsCtxArgs: [String: Any] = ["browser_context_id": "   "]
            if tool == "cdp_cookies_set" { wsCtxArgs["cookies"] = [] }
            let wsCtxRes = await awaitCDP(engine, tool: tool, args: wsCtxArgs, store: store)
            #expect((wsCtxRes["ok"] as? Bool) == false)
        }

        let targetRes = await awaitCDP(
            engine,
            tool: "cdp_create_target",
            args: ["url": "about:blank", "browser_context_id": "ctx-never-created"],
            store: store
        )
        #expect((targetRes["ok"] as? Bool) == false)
        #expect(!store.hasCDPContext(id: "ctx-never-created"))
    }

    @Test @MainActor func cdpDisposeContextAndClearEphemeralDoNotResurrectViaRecentlyClosed() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)

        let createCtx = await awaitCDP(engine, tool: "cdp_create_context", args: ["context_id": "ctx-ephem"], store: store)
        #expect((createCtx["ok"] as? Bool) == true)
        #expect(store.hasCDPContext(id: "ctx-ephem"))

        let created = await awaitCDP(
            engine,
            tool: "cdp_create_target",
            args: ["url": "about:blank", "browser_context_id": "ctx-ephem"],
            store: store
        )
        let tid = created["targetId"] as? String ?? ""
        #expect(!tid.isEmpty)

        // Closing an individual CDP context tab must not put it into recentlyClosed.
        if let uuid = UUID(uuidString: tid) {
            store.closeTab(id: uuid)
        }
        #expect(!store.recentlyClosed.contains(where: { $0.browserContextID == "ctx-ephem" }))

        // Re-create a tab and dispose the context; still must not appear in recentlyClosed.
        let created2 = await awaitCDP(
            engine,
            tool: "cdp_create_target",
            args: ["url": "about:blank", "browser_context_id": "ctx-ephem"],
            store: store
        )
        #expect((created2["ok"] as? Bool) == true)
        let dispose = await awaitCDP(engine, tool: "cdp_dispose_context", args: ["context_id": "ctx-ephem"], store: store)
        #expect((dispose["ok"] as? Bool) == true)
        #expect(!store.hasCDPContext(id: "ctx-ephem"))
        #expect(!store.recentlyClosed.contains(where: { $0.browserContextID == "ctx-ephem" }))

        // clearEphemeralData must also wipe remaining CDP context stores.
        let createCtx2 = await awaitCDP(engine, tool: "cdp_create_context", args: ["context_id": "ctx-wipe"], store: store)
        #expect((createCtx2["ok"] as? Bool) == true)
        #expect(store.hasCDPContext(id: "ctx-wipe"))
        store.clearEphemeralData()
        #expect(!store.hasCDPContext(id: "ctx-wipe"))
    }

    @Test @MainActor func tabWebViewHostSkipsWebExtensionControllerForCDPAndEphemeralStores() {
        if #available(macOS 15.4, *) {
            let extCtrl = WKWebExtensionController()

            let normalStore = BrowserStore(isPrivate: false, compileRuleListsOnInit: false, forceEphemeralStores: false)
            _ = normalStore.createCDPContext(id: "ctx-no-ext")
            let cdpTab = normalStore.openTab(urlString: "about:blank", agentOwned: true, browserContextID: "ctx-no-ext")
            let cdpHost = TabWebViewHost(
                tab: cdpTab,
                space: normalStore.activeSpace,
                store: normalStore,
                webExtensionController: extCtrl,
                actionHandler: nil
            )
            #expect(cdpHost.webView.configuration.webExtensionController == nil)
            #expect(!cdpHost.webView.configuration.websiteDataStore.isPersistent)

            let ephStore = BrowserStore(isPrivate: false, compileRuleListsOnInit: false, forceEphemeralStores: true)
            let ephTab = ephStore.openTab(urlString: "about:blank")
            let ephHost = TabWebViewHost(
                tab: ephTab,
                space: ephStore.activeSpace,
                store: ephStore,
                webExtensionController: extCtrl,
                actionHandler: nil
            )
            #expect(ephHost.webView.configuration.webExtensionController == nil)
            #expect(!ephHost.webView.configuration.websiteDataStore.isPersistent)
        }
    }

    @Test @MainActor func bridgeValidateURLHonorsAllowPrivateNetworkAndStillBlocksIMDS() {
        #expect(!KestrelCoreBridge.validateURL("http://127.0.0.1:3000/", profile: "readonly", allowPrivateNetwork: false).allowed)
        #expect(KestrelCoreBridge.validateURL("http://127.0.0.1:3000/", profile: "readonly", allowPrivateNetwork: true).allowed)
        #expect(!KestrelCoreBridge.validateURL("http://169.254.169.254/latest/meta-data/", profile: "readonly", allowPrivateNetwork: true).allowed)
        #expect(!KestrelCoreBridge.validateURL("http://metadata.google.internal/computeMetadata/v1/", profile: "readonly", allowPrivateNetwork: true).allowed)
        #expect(!KestrelCoreBridge.validateURL("http://0.0.0.0:3000/", profile: "readonly", allowPrivateNetwork: true).allowed)
        #expect(!KestrelCoreBridge.validateURL("http://[fe80::1]/", profile: "readonly", allowPrivateNetwork: true).allowed)
        #expect(!KestrelCoreBridge.validateURL("http://[fd00:ec2::254]/", profile: "readonly", allowPrivateNetwork: true).allowed)
    }

    @Test @MainActor func cdpCreateTargetRespectsAllowPrivateNetworkAndBlocksIMDS() {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)

        let denied = ResultBox()
        _ = engine.handleCDPCommand(
            tool: "cdp_create_target",
            args: ["url": "http://127.0.0.1:3000/"],
            store: store
        ) { denied.value = $0 }
        #expect((denied.value?["ok"] as? Bool) == false)
        #expect((denied.value?["blocked"] as? Bool) == true)

        let imdsDenied = ResultBox()
        _ = engine.handleCDPCommand(
            tool: "cdp_create_target",
            args: ["url": "http://169.254.169.254/latest/meta-data/", "allow_private_network": true],
            store: store
        ) { imdsDenied.value = $0 }
        #expect((imdsDenied.value?["ok"] as? Bool) == false)
        #expect((imdsDenied.value?["blocked"] as? Bool) == true)

        let allowed = ResultBox()
        _ = engine.handleCDPCommand(
            tool: "cdp_create_target",
            args: ["url": "http://127.0.0.1:3000/", "allow_private_network": true],
            store: store
        ) { allowed.value = $0 }
        #expect((allowed.value?["ok"] as? Bool) == true)
        #expect(store.agentEvents.contains(where: { $0.action == "create_target" && $0.detail.contains("allow_private=true") }))
    }

    @Test func clipRectClampsToViewportAndRejectsZeroDimensions() {
        let valid = AgentEngine.parseClipRect(["x": 10.0, "y": 20.0, "width": 300.0, "height": 200.0, "scale": 1.0])
        #expect(valid == CGRect(x: 10, y: 20, width: 300, height: 200))
        #expect(AgentEngine.parseClipRect(["x": 0.0, "y": 0.0, "width": 0.0, "height": 100.0]) == nil)
        #expect(AgentEngine.parseClipRect(["x": 0.0, "y": 0.0, "width": 100.0, "height": -5.0]) == nil)
        #expect(AgentEngine.parseClipRect(["x": Double.nan, "y": 0.0, "width": 100.0, "height": 100.0]) == nil)
        #expect(AgentEngine.parseClipRect(nil) == nil)

        // Clamping helper for WKSnapshotConfiguration.rect against viewport bounds.
        let clamped = AgentEngine.clampClipRect(CGRect(x: 900, y: 700, width: 500, height: 300), to: CGSize(width: 1000, height: 800))
        #expect(clamped == CGRect(x: 900, y: 700, width: 100, height: 100))
        let negOrigin = AgentEngine.parseClipRect(["x": -10.0, "y": -20.0, "width": 110.0, "height": 120.0])
        #expect(negOrigin == CGRect(x: -10, y: -20, width: 110, height: 120))
        #expect(negOrigin.flatMap { AgentEngine.clampClipRect($0, to: CGSize(width: 1000, height: 800)) } == CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(AgentEngine.clampClipRect(CGRect(x: 1200, y: 0, width: 100, height: 100), to: CGSize(width: 1000, height: 800)) == nil)
    }

    @Test func screenshotToolHasExtendedTimeout() {
        #expect(AgentEngine.mcpTimeoutSeconds(for: "screenshot") >= 15)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_layout_metrics") >= 6)
    }

    @Test func clipScaleClampsSafely() {
        #expect(AgentEngine.parseClipScale(nil) == 1.0)
        #expect(AgentEngine.parseClipScale(["scale": 0.05]) == 0.25)
        #expect(AgentEngine.parseClipScale(["scale": 5.0]) == 3.0)
        #expect(AgentEngine.parseClipScale(["scale": 2.0]) == 2.0)
    }

    @Test func viewportDimensionsValidateBounds() {
        #expect(AgentEngine.validateViewport(width: 390, height: 844) == CGSize(width: 390, height: 844))
        #expect(AgentEngine.validateViewport(width: 200, height: 200) == CGSize(width: 200, height: 200))
        #expect(AgentEngine.validateViewport(width: 3840, height: 2160) == CGSize(width: 3840, height: 2160))
        #expect(AgentEngine.validateViewport(width: 50, height: 844) == nil)
        #expect(AgentEngine.validateViewport(width: 9000, height: 844) == nil)
        #expect(AgentEngine.validateViewport(width: 390, height: 199) == nil)
        #expect(AgentEngine.validateViewport(width: 390, height: 2161) == nil)
    }

    @Test @MainActor func cdpSetViewportRefusesHumanOwnedTabAndInvalidTargets() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let humanTab = store.openTab(urlString: "about:blank", agentOwned: false)

        let badBounds = await awaitCDP(
            engine,
            tool: "cdp_set_viewport",
            args: ["target_id": humanTab.id.uuidString, "width": 50, "height": 844],
            store: store
        )
        #expect((badBounds["ok"] as? Bool) == false)

        let refuseHuman = await awaitCDP(
            engine,
            tool: "cdp_set_viewport",
            args: ["target_id": humanTab.id.uuidString, "width": 390, "height": 844],
            store: store
        )
        #expect((refuseHuman["ok"] as? Bool) == false)
        #expect((refuseHuman["error"] as? String)?.contains("human-owned") == true)

        let missingTarget = await awaitCDP(
            engine,
            tool: "cdp_set_viewport",
            args: ["target_id": UUID().uuidString, "width": 390, "height": 844],
            store: store
        )
        #expect((missingTarget["ok"] as? Bool) == false)
        #expect((missingTarget["error"] as? String) == "Target not found")

        let clearMissing = await awaitCDP(
            engine,
            tool: "cdp_clear_viewport",
            args: ["target_id": UUID().uuidString],
            store: store
        )
        #expect((clearMissing["ok"] as? Bool) == false)
        #expect((clearMissing["error"] as? String) == "Target not found")
    }

    @Test @MainActor func cdpSetViewportResizesOffscreenWindowAndCleansUpOnCloseAndKill() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let wc = MainWindowController(store: store, agentEngine: engine)
        engine.attach(windowController: wc)
        defer { wc.close() }

        let agentTab = store.openTab(urlString: "about:blank", agentOwned: true)
        let setRes = await awaitCDP(
            engine,
            tool: "cdp_set_viewport",
            args: ["target_id": agentTab.id.uuidString, "width": 390, "height": 844, "mobile": true],
            store: store
        )
        #expect((setRes["ok"] as? Bool) == true)
        #expect((setRes["width"] as? Int) == 390)
        #expect((setRes["height"] as? Int) == 844)
        let vpWin = engine.cdpViewportWindows[agentTab.id]
        #expect(vpWin != nil)
        #expect(vpWin?.contentView === wc.webView(forTabID: agentTab.id))
        #expect(vpWin?.contentView?.bounds.size == CGSize(width: 390, height: 844))

        // Main window must not be resized to mobile dimensions.
        #expect(wc.window?.frame.width ?? 0 >= 820)

        // refreshAll must not steal the detached CDP viewport WebView back into the main window.
        wc.refreshAll()
        #expect(vpWin?.contentView === wc.webView(forTabID: agentTab.id))

        // innerWidth / innerHeight reflect the resized offscreen viewport.
        let metrics = await engine.readLayoutMetrics(on: wc.webView(forTabID: agentTab.id)!)
        #expect(metrics.innerWidth == 390)
        #expect(metrics.innerHeight == 844)

        // Clear restores the tab and closes the offscreen window.
        let clearRes = await awaitCDP(
            engine,
            tool: "cdp_clear_viewport",
            args: ["target_id": agentTab.id.uuidString],
            store: store
        )
        #expect((clearRes["ok"] as? Bool) == true)
        #expect(engine.cdpViewportWindows[agentTab.id] == nil)
        #expect(wc.webView(forTabID: agentTab.id)?.superview === wc.webContainer)

        // Re-apply and ensure killAll closes and clears all viewport windows.
        let setRes2 = await awaitCDP(
            engine,
            tool: "cdp_set_viewport",
            args: ["target_id": agentTab.id.uuidString, "width": 375, "height": 667],
            store: store
        )
        #expect((setRes2["ok"] as? Bool) == true)
        #expect(engine.cdpViewportWindows[agentTab.id] != nil)
        engine.killAll()
        #expect(engine.cdpViewportWindows.isEmpty)
    }

    @Test func evidenceRecorderEncodesValidAnimatedGIF() throws {
        let makeSolid: (CGFloat, CGFloat, CGFloat) -> CGImage = { r, g, b in
            let ctx = CGContext(
                data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            return ctx.makeImage()!
        }
        let outURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kestrel-test-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let bytes = try EvidenceRecorder.encodeGIF(
            frames: [makeSolid(1, 0, 0), makeSolid(0, 1, 0), makeSolid(0, 0, 1)],
            fps: 4.0,
            outputURL: outURL
        )
        let data = try Data(contentsOf: outURL)
        #expect(bytes == data.count)
        #expect(data.count > 100)
        #expect(String(data: data.prefix(6), encoding: .ascii) == "GIF89a")
        #expect(data.last == 0x3B)

        let source = CGImageSourceCreateWithData(data as CFData, nil)
        #expect(source != nil)
        #expect(source.map(CGImageSourceGetCount) == 3)
        let gifProps = source.flatMap { CGImageSourceCopyProperties($0, nil) as? [CFString: Any] }?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        #expect((gifProps?[kCGImagePropertyGIFLoopCount] as? Int) == 0)

        let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
    }

    @Test func evidenceRecorderRejectsEmptyFramesAndDownscalesWithoutUpscaling() throws {
        let outURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kestrel-empty-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: outURL) }

        #expect(throws: EvidenceRecorderError.self) {
            _ = try EvidenceRecorder.encodeGIF(frames: [], fps: 4.0, outputURL: outURL)
        }

        let makeImage: (Int, Int) -> CGImage = { w, h in
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage()!
        }

        let wide = makeImage(1920, 1080)
        let scaled = EvidenceRecorder.downscaleIfNeeded(wide, maxWidth: 960)
        #expect(scaled.width == 960)
        #expect(scaled.height == 540)

        let small = makeImage(320, 200)
        let unscaled = EvidenceRecorder.downscaleIfNeeded(small, maxWidth: 960)
        #expect(unscaled.width == 320)
        #expect(unscaled.height == 200)
    }

    @Test func evidenceRecorderCapsAndTimeouts() {
        #expect(EvidenceRecorder.clampFPS(0.1) == EvidenceRecorder.minFPS)
        #expect(EvidenceRecorder.clampFPS(100.0) == EvidenceRecorder.maxFPS)
        #expect(EvidenceRecorder.clampFPS(Double.nan) == EvidenceRecorder.defaultFPS)
        #expect(EvidenceRecorder.clampFPS(4.0) == 4.0)
        #expect(EvidenceRecorder.clampMaxWidth(0) == EvidenceRecorder.defaultMaxWidth)
        #expect(EvidenceRecorder.clampMaxWidth(50) == EvidenceRecorder.minWidth)
        #expect(EvidenceRecorder.clampMaxWidth(9999) == EvidenceRecorder.maxWidthCap)

        #expect(AgentEngine.mcpTimeoutSeconds(for: "record_stop") >= 15)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_screencast_start") >= 6)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_screencast_stop") >= 6)
        #expect(AgentEngine.mcpTimeoutSeconds(for: "cdp_screencast_poll") >= 6)
    }

    @Test @MainActor func evidenceRecorderCancelsOnTabCloseAndKillAll() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let wc = MainWindowController(store: store, agentEngine: engine)
        engine.attach(windowController: wc)
        defer { wc.close() }

        let tab = store.openTab(urlString: "about:blank", agentOwned: true)
        guard let wv = wc.webView(forTabID: tab.id) else {
            Issue.record("Expected WKWebView for test tab")
            return
        }

        // Start recording + screencast, close tab via CDP -> both must cancel.
        let recID = engine.evidenceRecorder.start(tabID: tab.id, webView: wv, fps: 2.0, maxWidth: 640)
        #expect(engine.evidenceRecorder.isRecording)
        let scStart = await awaitCDP(
            engine,
            tool: "cdp_screencast_start",
            args: ["target_id": tab.id.uuidString, "format": "jpeg", "max_width": 640, "max_height": 480],
            store: store
        )
        #expect((scStart["ok"] as? Bool) == true)
        #expect(engine.evidenceRecorder.isScreencasting)

        let closeRes = await awaitCDP(
            engine,
            tool: "cdp_close_target",
            args: ["target_id": tab.id.uuidString],
            store: store
        )
        #expect((closeRes["ok"] as? Bool) == true)
        #expect(!engine.evidenceRecorder.isRecording)
        #expect(!engine.evidenceRecorder.isScreencasting)
        #expect(throws: EvidenceRecorderError.invalidRecordingID) {
            _ = try engine.evidenceRecorder.stop(recordingID: recID)
        }

        // Start again and verify killAll() cancels both.
        let tab2 = store.openTab(urlString: "about:blank", agentOwned: true)
        guard let wv2 = wc.webView(forTabID: tab2.id) else {
            Issue.record("Expected WKWebView for second test tab")
            return
        }
        _ = engine.evidenceRecorder.start(tabID: tab2.id, webView: wv2, fps: 2.0, maxWidth: 640)
        _ = await awaitCDP(
            engine,
            tool: "cdp_screencast_start",
            args: ["target_id": tab2.id.uuidString, "format": "jpeg"],
            store: store
        )
        #expect(engine.evidenceRecorder.isRecording)
        #expect(engine.evidenceRecorder.isScreencasting)

        engine.killAll()
        #expect(!engine.evidenceRecorder.isRecording)
        #expect(!engine.evidenceRecorder.isScreencasting)
        #expect(throws: EvidenceRecorderError.notRecording) {
            _ = try engine.evidenceRecorder.stop(recordingID: nil)
        }

        // Poll after stop returns empty frame list cleanly.
        let pollRes = await awaitCDP(engine, tool: "cdp_screencast_poll", args: [:], store: store)
        #expect((pollRes["ok"] as? Bool) == true)
        let frames = pollRes["frames"] as? [[String: Any]] ?? []
        #expect(frames.isEmpty)

        // Unknown target rejected for start, stop, and poll.
        let badID = UUID().uuidString
        for tool in ["cdp_screencast_start", "cdp_screencast_stop", "cdp_screencast_poll"] {
            let badRes = await awaitCDP(
                engine,
                tool: tool,
                args: ["target_id": badID],
                store: store
            )
            #expect((badRes["ok"] as? Bool) == false)
            #expect((badRes["error"] as? String) == "Target not found")
        }

        // Cross-target stop/poll must not affect another target's active screencast.
        let tabA = store.openTab(urlString: "about:blank", agentOwned: true)
        let tabB = store.openTab(urlString: "about:blank", agentOwned: true)
        _ = await awaitCDP(
            engine,
            tool: "cdp_screencast_start",
            args: ["target_id": tabA.id.uuidString, "format": "jpeg"],
            store: store
        )
        #expect(engine.evidenceRecorder.activeScreencastTabID == tabA.id)
        let crossPoll = await awaitCDP(
            engine,
            tool: "cdp_screencast_poll",
            args: ["target_id": tabB.id.uuidString],
            store: store
        )
        #expect((crossPoll["ok"] as? Bool) == true)
        #expect((crossPoll["frames"] as? [[String: Any]] ?? []).isEmpty)
        let crossStop = await awaitCDP(
            engine,
            tool: "cdp_screencast_stop",
            args: ["target_id": tabB.id.uuidString],
            store: store
        )
        #expect((crossStop["ok"] as? Bool) == true)
        #expect(engine.evidenceRecorder.activeScreencastTabID == tabA.id)
        engine.evidenceRecorder.cancelAll()
    }

    @Test @MainActor func consoleDeltaTracksMonotonicSequence() {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let mark = store.consoleSeq
        store.recordConsoleEvent(level: "log", message: "hello", source: "app.test", tabID: nil)
        store.recordConsoleEvent(level: "error", message: "boom", source: "app.test", tabID: nil)
        let delta = store.consoleDelta(sinceSeq: mark)
        #expect(delta.count == 2)
        #expect(delta[0].level == "log")
        #expect(delta[1].level == "error")
        #expect(store.consoleSeq == mark + 2)
        #expect(store.consoleDelta(sinceSeq: store.consoleSeq).isEmpty)
    }

    @Test @MainActor func cdpHandleDialogResolvesPendingDialogOnceAndCleansUp() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let agentTab = store.openTab(urlString: "about:blank", agentOwned: true)
        let humanTab = store.openTab(urlString: "about:blank", agentOwned: false)

        // Human-owned tabs must never be intercepted.
        let humanIntercepted = engine.interceptCDPDialog(
            tabID: humanTab.id,
            type: "alert",
            message: "hi",
            defaultPrompt: nil,
            url: "https://example.com"
        ) { _, _ in }
        #expect(!humanIntercepted)

        // No dialog open returns ok: false.
        let noneRes = await awaitCDP(
            engine,
            tool: "cdp_handle_dialog",
            args: ["target_id": agentTab.id.uuidString, "accept": true],
            store: store
        )
        #expect((noneRes["ok"] as? Bool) == false)

        // Intercept prompt dialog and accept with prompt_text.
        final class DialogCapture: @unchecked Sendable {
            var count = 0
            var accepted: Bool?
            var text: String?
        }
        let cap = DialogCapture()
        let intercepted = engine.interceptCDPDialog(
            tabID: agentTab.id,
            type: "prompt",
            message: "Name?",
            defaultPrompt: "default",
            url: "https://example.com"
        ) { accept, promptText in
            cap.count += 1
            cap.accepted = accept
            cap.text = promptText
        }
        #expect(intercepted)

        let handleRes = await awaitCDP(
            engine,
            tool: "cdp_handle_dialog",
            args: ["target_id": agentTab.id.uuidString, "accept": true, "prompt_text": "Kestrel"],
            store: store
        )
        #expect((handleRes["ok"] as? Bool) == true)
        #expect(cap.count == 1)
        #expect(cap.accepted == true)
        #expect(cap.text == "Kestrel")

        // Second handle returns ok: false and does NOT invoke completion twice.
        let dupRes = await awaitCDP(
            engine,
            tool: "cdp_handle_dialog",
            args: ["target_id": agentTab.id.uuidString, "accept": false],
            store: store
        )
        #expect((dupRes["ok"] as? Bool) == false)
        #expect(cap.count == 1)

        // Cleanup on cdp_close_target cancels pending dialog exactly once.
        let closeCap = DialogCapture()
        #expect(engine.interceptCDPDialog(
            tabID: agentTab.id,
            type: "confirm",
            message: "Leave?",
            defaultPrompt: nil,
            url: "https://example.com"
        ) { accept, promptText in
            closeCap.count += 1
            closeCap.accepted = accept
            closeCap.text = promptText
        })
        let closeRes = await awaitCDP(
            engine,
            tool: "cdp_close_target",
            args: ["target_id": agentTab.id.uuidString],
            store: store
        )
        #expect((closeRes["ok"] as? Bool) == true)
        #expect(closeCap.count == 1)
        #expect(closeCap.accepted == false)
        #expect(closeCap.text == nil)

        // Cleanup on killAll cancels pending dialog and clears queued files.
        let tab2 = store.openTab(urlString: "about:blank", agentOwned: true)
        let killCap = DialogCapture()
        #expect(engine.interceptCDPDialog(
            tabID: tab2.id,
            type: "alert",
            message: "bye",
            defaultPrompt: nil,
            url: "https://example.com"
        ) { accept, _ in
            killCap.count += 1
            killCap.accepted = accept
        })
        engine.cdpPendingFileQueue[tab2.id] = AgentEngine.CDPQueuedFiles(urls: [URL(fileURLWithPath: "/tmp/dummy.txt")], queuedAt: Date())
        engine.killAll()
        #expect(killCap.count == 1)
        #expect(killCap.accepted == false)
        #expect(engine.cdpPendingDialogHandlers.isEmpty)
        #expect(engine.cdpPendingFileQueue.isEmpty)
    }

    @Test func cdpSetFileInputValidatesPathsAndBlocksSensitiveDirs() throws {
        let fm = FileManager.default
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kestrel-upload-test-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let goodFile = tempDir.appendingPathComponent("sample.txt")
        try "hello".write(to: goodFile, atomically: true, encoding: .utf8)

        let goodLink = tempDir.appendingPathComponent("same-dir-link.txt")
        try fm.createSymbolicLink(at: goodLink, withDestinationURL: goodFile)

        let evilLink = tempDir.appendingPathComponent("evil-etc-link.txt")
        try fm.createSymbolicLink(atPath: evilLink.path, withDestinationPath: "/etc/passwd")

        let outsideDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kestrel-upload-outside-\(UUID().uuidString)")
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: outsideDir) }
        let outsideFile = outsideDir.appendingPathComponent("outside.txt")
        try "outside".write(to: outsideFile, atomically: true, encoding: .utf8)
        let escapingLink = tempDir.appendingPathComponent("escape-link.txt")
        try fm.createSymbolicLink(at: escapingLink, withDestinationURL: outsideFile)

        let mcpToken = tempDir.appendingPathComponent("mcp.token")
        try "secret".write(to: mcpToken, atomically: true, encoding: .utf8)
        let cdpToken = tempDir.appendingPathComponent("cdp.token")
        try "secret".write(to: cdpToken, atomically: true, encoding: .utf8)

        // Valid regular file passes.
        switch AgentEngine.validateUploadFilePath(goodFile.path) {
        case .success(let url):
            #expect(url.lastPathComponent == "sample.txt")
        case .failure(let err):
            Issue.record("Expected valid file to pass, got error: \(err)")
        }

        // Same-directory symlink to non-sensitive regular file passes.
        if case .failure(let err) = AgentEngine.validateUploadFilePath(goodLink.path) {
            Issue.record("Expected same-dir symlink to pass, got error: \(err)")
        }

        // Blocked cases must all fail.
        let blockedPaths = [
            "",
            "relative/path.txt",
            tempDir.path,
            tempDir.appendingPathComponent("missing.txt").path,
            evilLink.path,
            escapingLink.path,
            mcpToken.path,
            cdpToken.path,
            "/etc/passwd",
            "/private/etc/hosts",
            "/var/db/auth.db",
            "/System/Library/CoreServices/SystemVersion.plist",
            "/Library/Keychains/System.keychain",
            "~/.ssh/id_rsa",
            "~/.aws/credentials",
            "~/.gnupg/secring.gpg",
            "~/.config/gcloud/credentials.db",
            "~/Library/Keychains/login.keychain-db",
        ]
        for path in blockedPaths {
            if case .success = AgentEngine.validateUploadFilePath(path) {
                Issue.record("Expected path to be blocked: \(path)")
            }
        }
    }

    @Test @MainActor func cdpPollEventsReturnsDeltasAndCursorOnly() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let tab = store.openTab(urlString: "about:blank", agentOwned: true)

        let start = await awaitCDP(
            engine,
            tool: "cdp_poll_events",
            args: ["cursor_only": true],
            store: store
        )
        #expect((start["ok"] as? Bool) == true)
        let cMark = (start["console_seq"] as? NSNumber)?.uint64Value ?? 0
        let nMark = (start["network_seq"] as? NSNumber)?.uint64Value ?? 0
        #expect((start["console"] as? [[String: Any]] ?? []).isEmpty)
        #expect((start["network"] as? [[String: Any]] ?? []).isEmpty)

        store.recordConsoleEvent(level: "info", message: "ready", source: "example.com", tabID: tab.id)
        store.recordNetworkEvent(url: "https://example.com/api", method: "GET", status: "200", source: "fetch", detail: "ok", tabID: tab.id)
        // Cross-tab & nil-scoped events must NOT leak into tab-scoped poll.
        let otherTab = store.openTab(urlString: "about:blank", agentOwned: true)
        store.recordConsoleEvent(level: "warn", message: "other", source: "other.example", tabID: otherTab.id)
        store.recordConsoleEvent(level: "warn", message: "unscoped", source: "nil.example", tabID: nil)
        store.recordNetworkEvent(url: "https://other.example/secret", method: "GET", status: "200", source: "fetch", detail: "", tabID: otherTab.id)
        store.recordNetworkEvent(url: "https://nil.example/secret", method: "GET", status: "200", source: "fetch", detail: "", tabID: nil)
        _ = engine.interceptCDPDialog(tabID: tab.id, type: "alert", message: "ping", defaultPrompt: nil, url: "https://example.com") { _, _ in }

        // Unknown target_id must return Target not found.
        let unknownPoll = await awaitCDP(
            engine,
            tool: "cdp_poll_events",
            args: ["console_since": cMark, "network_since": nMark, "target_id": UUID().uuidString],
            store: store
        )
        #expect((unknownPoll["ok"] as? Bool) == false)
        #expect((unknownPoll["error"] as? String) == "Target not found")

        // Without include_dialogs: true, dialogs must NOT be drained.
        let withoutDialogs = await awaitCDP(
            engine,
            tool: "cdp_poll_events",
            args: ["console_since": cMark, "network_since": nMark, "target_id": tab.id.uuidString],
            store: store
        )
        #expect((withoutDialogs["ok"] as? Bool) == true)
        #expect((withoutDialogs["dialogs"] as? [[String: Any]] ?? []).isEmpty)

        let consoleItems = withoutDialogs["console"] as? [[String: Any]] ?? []
        let networkItems = withoutDialogs["network"] as? [[String: Any]] ?? []
        #expect(consoleItems.count == 1)
        #expect((consoleItems[0]["level"] as? String) == "info")
        #expect((consoleItems[0]["message"] as? String) == "ready")
        #expect(networkItems.count == 1)
        #expect((networkItems[0]["url"] as? String) == "https://example.com/api")

        // With include_dialogs: true, pending dialog event is drained.
        let withDialogs = await awaitCDP(
            engine,
            tool: "cdp_poll_events",
            args: ["console_since": cMark, "network_since": nMark, "target_id": tab.id.uuidString, "include_dialogs": true],
            store: store
        )
        let dialogItems = withDialogs["dialogs"] as? [[String: Any]] ?? []
        #expect(dialogItems.count == 1)
        #expect((dialogItems[0]["message"] as? String) == "ping")

        engine.killAll()
    }

    @Test @MainActor func cdpFileQueueRejectsHardlinksExpiryAndRevalidates() throws {
        let fm = FileManager.default
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kestrel-upload-sec-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let targetFile = tempDir.appendingPathComponent("orig.txt")
        try "hello".write(to: targetFile, atomically: true, encoding: .utf8)
        let hardLink = tempDir.appendingPathComponent("hardlink.txt")
        try fm.linkItem(at: targetFile, to: hardLink)

        // Both original (nlink=2) and hardlink (nlink=2) must be rejected.
        if case .success = AgentEngine.validateUploadFilePath(hardLink.path) {
            Issue.record("Expected hardlink to be blocked")
        }
        if case .success = AgentEngine.validateUploadFilePath(targetFile.path) {
            Issue.record("Expected file with st_nlink > 1 to be blocked")
        }

        // Single-link file passes, then fails TOCTOU re-validation when deleted or expired.
        let singleFile = tempDir.appendingPathComponent("single.txt")
        try "solo".write(to: singleFile, atomically: true, encoding: .utf8)
        if case .failure(let err) = AgentEngine.validateUploadFilePath(singleFile.path) {
            Issue.record("Expected single-link file to pass, got: \(err.message)")
        }

        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let tab = store.openTab(urlString: "about:blank", agentOwned: true)

        // Expired queue entry (> 10s) must be dropped.
        engine.cdpPendingFileQueue[tab.id] = AgentEngine.CDPQueuedFiles(
            urls: [singleFile],
            queuedAt: Date().addingTimeInterval(-15)
        )
        #expect(engine.consumeCDPQueuedFiles(tabID: tab.id) == nil)

        // Fresh queue entry whose file is removed before consumption must fail closed.
        engine.cdpPendingFileQueue[tab.id] = AgentEngine.CDPQueuedFiles(
            urls: [singleFile],
            queuedAt: Date()
        )
        try fm.removeItem(at: singleFile)
        #expect(engine.consumeCDPQueuedFiles(tabID: tab.id) == nil)

        // clearCDPQueuedFiles removes pending entry.
        engine.cdpPendingFileQueue[tab.id] = AgentEngine.CDPQueuedFiles(
            urls: [targetFile],
            queuedAt: Date()
        )
        engine.clearCDPQueuedFiles(for: tab.id)
        #expect(engine.cdpPendingFileQueue[tab.id] == nil)
    }

    @Test @MainActor func privateWindowCloseCleansUpCDPPendingDialogs() {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let wc = MainWindowController(store: store, agentEngine: engine)
        engine.attach(windowController: wc)

        let tab = store.openTab(urlString: "about:blank", agentOwned: true)
        final class Flag: @unchecked Sendable { var count = 0; var accept: Bool? }
        let flag = Flag()
        #expect(engine.interceptCDPDialog(
            tabID: tab.id,
            type: "confirm",
            message: "Close?",
            defaultPrompt: nil,
            url: "https://example.com"
        ) { accept, _ in
            flag.count += 1
            flag.accept = accept
        })
        wc.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(flag.count == 1)
        #expect(flag.accept == false)
        #expect(engine.cdpPendingDialogHandlers.isEmpty)
    }

    @Test func resampleCGImageProducesExactTargetPixelDimensions() throws {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: 600,
            height: 400,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.6, blue: 0.4, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let source = try #require(ctx.makeImage())
        #expect(source.width == 600)
        #expect(source.height == 400)

        let resampled = try #require(AgentEngine.resampleCGImage(source, toPixelWidth: 300, pixelHeight: 200))
        #expect(resampled.width == 300)
        #expect(resampled.height == 200)
    }

    @Test @MainActor func webViewForTabIDReturnsNilForStaleTargetAndCDPCommandsFail() async {
        let store = BrowserStore(isPrivate: true, compileRuleListsOnInit: false)
        let engine = AgentEngine(store: store, startSocket: false)
        let wc = MainWindowController(store: store, agentEngine: engine)
        engine.attach(windowController: wc)
        defer { wc.close() }

        _ = store.openTab(urlString: "about:blank", agentOwned: false)
        let staleUUID = UUID()
        #expect(wc.webView(forTabID: nil) != nil)
        #expect(wc.webView(forTabID: staleUUID) == nil)

        let evalRes = await awaitCDP(
            engine,
            tool: "cdp_eval",
            args: ["target_id": staleUUID.uuidString, "expression": "1 + 1"],
            store: store
        )
        #expect((evalRes["ok"] as? Bool) == false)

        let shotRes = await awaitCDP(
            engine,
            tool: "cdp_screenshot",
            args: ["target_id": staleUUID.uuidString],
            store: store
        )
        #expect((shotRes["ok"] as? Bool) == false)
    }

    @Test func clipConfigurationAppliesBackingScaleAndEnforces16MPCap() throws {
        // 300x200 clip at scale 1 on 2x Retina requests snapshotWidth 150 points so WebKit rasterizes ~300px wide.
        let retinaCfg = try AgentEngine.makeClipConfiguration(
            parsedClip: CGRect(x: 10, y: 20, width: 300, height: 200),
            scale: 1.0,
            bounds: CGSize(width: 1200, height: 800),
            backingScaleFactor: 2.0
        ).get()
        #expect(retinaCfg.targetWidth == 300)
        #expect(retinaCfg.targetHeight == 200)
        #expect(retinaCfg.snapshotWidth == 150.0)

        // 300x200 clip at scale 2 on 2x Retina requests snapshotWidth 300 points -> 600x400 target pixels.
        let scaledCfg = try AgentEngine.makeClipConfiguration(
            parsedClip: CGRect(x: 0, y: 0, width: 300, height: 200),
            scale: 2.0,
            bounds: CGSize(width: 1200, height: 800),
            backingScaleFactor: 2.0
        ).get()
        #expect(scaledCfg.targetWidth == 600)
        #expect(scaledCfg.targetHeight == 400)
        #expect(scaledCfg.snapshotWidth == 300.0)

        // Exceeding 8192 px single dimension or 16 MP total pixels fails closed.
        let overDim = AgentEngine.makeClipConfiguration(
            parsedClip: CGRect(x: 0, y: 0, width: 4000, height: 500),
            scale: 3.0,
            bounds: CGSize(width: 5000, height: 1000),
            backingScaleFactor: 2.0
        )
        #expect(overDim == .failure(AgentEngine.ClipConfigError(message: "Clip pixel dimensions exceed 16 MP cap")))

        let overPixels = AgentEngine.makeClipConfiguration(
            parsedClip: CGRect(x: 0, y: 0, width: 4500, height: 4500),
            scale: 1.0,
            bounds: CGSize(width: 5000, height: 5000),
            backingScaleFactor: 2.0
        )
        #expect(overPixels == .failure(AgentEngine.ClipConfigError(message: "Clip pixel dimensions exceed 16 MP cap")))
    }

    @Test func fullPageCanvasSizeCapsUltraWideAnd16MP() throws {
        let normal = try #require(AgentEngine.computeFullPageCanvasSize(innerWidth: 1280, scrollHeight: 3000, maxHeight: 16000))
        #expect(normal.width == 1280)
        #expect(normal.height == 3000)

        let ultraWide = try #require(AgentEngine.computeFullPageCanvasSize(innerWidth: 10000, scrollHeight: 16000, maxHeight: 16000))
        #expect(ultraWide.width == 8192)
        #expect(ultraWide.height == 2048)
        #expect(ultraWide.width * ultraWide.height <= AgentEngine.maxSnapshotPixels)

        let wideTall = try #require(AgentEngine.computeFullPageCanvasSize(innerWidth: 4096, scrollHeight: 16000, maxHeight: 16000))
        #expect(wideTall.width == 4096)
        #expect(wideTall.height == 4096)
        #expect(wideTall.width * wideTall.height <= AgentEngine.maxSnapshotPixels)

        #expect(AgentEngine.computeFullPageCanvasSize(innerWidth: 0, scrollHeight: 1000, maxHeight: 16000) == nil)
        #expect(AgentEngine.computeFullPageCanvasSize(innerWidth: 1000, scrollHeight: .nan, maxHeight: 16000) == nil)
    }
}
