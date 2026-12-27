import Foundation
import Testing
@testable import KestrelApp

@Suite("Single-Window Element Fullscreen")
struct FullscreenTests {
    private func makeSnapshot(
        tabID: UUID = UUID(),
        wasWindowFullScreen: Bool = false,
        wasSidebarOpen: Bool = true,
        wasDrawerOpen: Bool = false,
        wasDevToolsOpen: Bool = false,
        wasFindBarVisible: Bool = false
    ) -> ElementFullscreenSnapshot {
        ElementFullscreenSnapshot(
            tabID: tabID,
            wasWindowFullScreen: wasWindowFullScreen,
            wasSidebarOpen: wasSidebarOpen,
            wasDrawerOpen: wasDrawerOpen,
            wasDevToolsOpen: wasDevToolsOpen,
            wasFindBarVisible: wasFindBarVisible
        )
    }

    @Test func windowedEnterAndExitDefersDOMRestoreUntilWindowDidExit() {
        var state = FullscreenTransitionState()
        let tabID = UUID()
        let snap = makeSnapshot(tabID: tabID, wasWindowFullScreen: false, wasSidebarOpen: true, wasDrawerOpen: true, wasDevToolsOpen: true, wasFindBarVisible: true)

        let enter = state.beginElementFullscreen(snap)
        #expect(enter.accepted)
        #expect(enter.windowAction == .enter)
        #expect(state.isElementFullscreenActive)
        #expect(state.owningTabID == tabID)

        // Window finishes entering fullscreen.
        #expect(state.windowDidEnterFullScreen() == .none)
        #expect(state.isWindowFullScreen)

        // Exit initiates NSWindow exit first; DOM/chrome restore waits for windowDidExitFullScreen.
        let exitReq = state.requestExitElementFullscreen(for: tabID)
        #expect(exitReq.snapshot == snap)
        #expect(exitReq.windowAction == .exit)
        #expect(!exitReq.shouldApplyDOMAndChromeNow)

        let exitDone = state.windowDidExitFullScreen()
        #expect(exitDone.restoreSnapshot == snap)
        #expect(exitDone.windowAction == .none)
        #expect(exitDone.shouldNotifyJSExit)
        #expect(!state.isElementFullscreenActive)
        #expect(!state.isWindowFullScreen)
    }

    @Test func alreadyFullscreenWindowExpandsInPlaceWithoutSecondSpace() {
        var state = FullscreenTransitionState()
        state.syncWindowFullScreen(true)
        let tabID = UUID()
        let snap = makeSnapshot(tabID: tabID, wasWindowFullScreen: true, wasSidebarOpen: false)

        let enter = state.beginElementFullscreen(snap)
        #expect(enter.accepted)
        #expect(enter.windowAction == .none)

        let exitReq = state.requestExitElementFullscreen(for: tabID)
        #expect(exitReq.snapshot == snap)
        #expect(exitReq.windowAction == .none)
        #expect(exitReq.shouldApplyDOMAndChromeNow)
        #expect(!state.isElementFullscreenActive)
        #expect(state.isWindowFullScreen)
    }

    @Test func rapidExitDuringEnterQueuesToggleWithoutMidTransitionCall() {
        var state = FullscreenTransitionState()
        let tabID = UUID()
        let snap = makeSnapshot(tabID: tabID, wasWindowFullScreen: false)

        #expect(state.beginElementFullscreen(snap).windowAction == .enter)

        // User hits Esc before macOS finishes entering fullscreen.
        let earlyExit = state.requestExitElementFullscreen(for: tabID)
        #expect(earlyExit.windowAction == .none)
        #expect(!earlyExit.shouldApplyDOMAndChromeNow)

        // Once DidEnter arrives, the state machine immediately requests exit.
        #expect(state.windowDidEnterFullScreen() == .exit)

        let finished = state.windowDidExitFullScreen()
        #expect(finished.restoreSnapshot == snap)
        #expect(finished.shouldNotifyJSExit)
        #expect(!state.isElementFullscreenActive)
    }

    @Test func externalWindowExitRestoresChromeAndNotifiesJS() {
        var state = FullscreenTransitionState()
        state.syncWindowFullScreen(true)
        let snap = makeSnapshot(wasWindowFullScreen: true)

        #expect(state.beginElementFullscreen(snap).windowAction == .none)
        state.windowWillExitFullScreen()
        let done = state.windowDidExitFullScreen()
        #expect(done.restoreSnapshot == snap)
        #expect(done.shouldNotifyJSExit)
        #expect(!state.isElementFullscreenActive)
    }

    @Test func backgroundTabCannotHijackOrExitActiveFullscreen() {
        var state = FullscreenTransitionState()
        let tabA = UUID()
        let tabB = UUID()

        #expect(state.beginElementFullscreen(makeSnapshot(tabID: tabA)).accepted)
        let hijack = state.beginElementFullscreen(makeSnapshot(tabID: tabB))
        #expect(!hijack.accepted)
        #expect(hijack.windowAction == .none)

        let wrongExit = state.requestExitElementFullscreen(for: tabB)
        #expect(wrongExit.snapshot == nil)
        #expect(wrongExit.windowAction == .none)
        #expect(state.owningTabID == tabA)
    }

    @Test func failedEnterCleansUpAndNotifiesJS() {
        var state = FullscreenTransitionState()
        let snap = makeSnapshot(wasWindowFullScreen: false)

        #expect(state.beginElementFullscreen(snap).windowAction == .enter)
        let failed = state.windowDidFailToEnterFullScreen()
        #expect(failed.restoreSnapshot == snap)
        #expect(failed.shouldNotifyJSExit)
        #expect(!state.isElementFullscreenActive)
        #expect(!state.isWindowTransitioning)
    }

    @Test func toolbarLeadingInsetRemovesTrafficLightGapInWindowFullScreen() {
        #expect(MainWindowController.toolbarLeadingInset(sidebarOpen: true, isWindowFullScreen: false) == 12)
        #expect(MainWindowController.toolbarLeadingInset(sidebarOpen: false, isWindowFullScreen: false) == 74)
        #expect(MainWindowController.toolbarLeadingInset(sidebarOpen: false, isWindowFullScreen: true) == 12)
        #expect(MainWindowController.toolbarLeadingInset(sidebarOpen: true, isWindowFullScreen: true) == 12)
    }

    @Test func fullscreenBridgeScriptCoversStandardAPIsAndSafetyGuards() {
        let js = KestrelWebScripts.elementFullscreenBridgeJS
        #expect(js.contains("location.protocol === 'kestrel:'"))
        #expect(js.contains("requestFullscreen"))
        #expect(js.contains("webkitRequestFullscreen"))
        #expect(js.contains("webkitRequestFullScreen"))
        #expect(js.contains("exitFullscreen"))
        #expect(js.contains("webkitExitFullscreen"))
        #expect(js.contains("fullscreenElement"))
        #expect(js.contains("fullscreenchange"))
        #expect(js.contains("webkitfullscreenchange"))
        #expect(js.contains("enterElementFullscreen"))
        #expect(js.contains("exitElementFullscreen"))
        #expect(js.contains("e.key === 'Escape'"))
        #expect(js.contains("frame.contentWindow === e.source"))
        #expect(js.contains("e.source === window.parent"))
        #expect(js.contains("pagehide"))
        #expect(js.contains("background: #000 !important"))
    }
}
