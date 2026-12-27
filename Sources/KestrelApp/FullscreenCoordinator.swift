import Foundation

/// Captured browser chrome & window state before entering HTML5 element fullscreen,
/// restored verbatim when element fullscreen exits.
struct ElementFullscreenSnapshot: Equatable, Sendable {
    let tabID: UUID
    let wasWindowFullScreen: Bool
    let wasSidebarOpen: Bool
    let wasDrawerOpen: Bool
    let wasDevToolsOpen: Bool
    let wasFindBarVisible: Bool
}

enum WindowFullScreenAction: Equatable, Sendable {
    case none
    case enter
    case exit
}

/// Pure, testable state machine coordinating HTML5 element fullscreen with AppKit's
/// asynchronous `NSWindow.toggleFullScreen(_:)` transition so rapid toggles (e.g. pressing
/// `f` repeatedly on YouTube) never call `toggleFullScreen:` mid-animation or lose chrome.
struct FullscreenTransitionState: Equatable, Sendable {
    private(set) var elementSnapshot: ElementFullscreenSnapshot?
    private(set) var isWindowFullScreen: Bool = false
    private(set) var isWindowTransitioning: Bool = false
    private(set) var pendingAction: WindowFullScreenAction = .none
    private(set) var deferDOMExitUntilWindowDidExit: Bool = false

    var isElementFullscreenActive: Bool { elementSnapshot != nil }

    var owningTabID: UUID? { elementSnapshot?.tabID }

    mutating func syncWindowFullScreen(_ fullScreen: Bool) {
        isWindowFullScreen = fullScreen
    }

    /// Requests entry into element fullscreen for `snapshot.tabID`.
    /// Returns the `NSWindow` transition action the controller should perform right now.
    mutating func beginElementFullscreen(_ snapshot: ElementFullscreenSnapshot) -> (accepted: Bool, windowAction: WindowFullScreenAction) {
        if let existing = elementSnapshot {
            // Re-entering on the same tab is a no-op; another tab cannot hijack active fullscreen.
            return (existing.tabID == snapshot.tabID, .none)
        }
        elementSnapshot = snapshot
        deferDOMExitUntilWindowDidExit = false

        if snapshot.wasWindowFullScreen || isWindowFullScreen {
            // Already in a macOS fullscreen Space: expand in place with zero Space transition.
            pendingAction = .none
            return (true, .none)
        }

        if isWindowTransitioning {
            pendingAction = .enter
            return (true, .none)
        }

        isWindowTransitioning = true
        pendingAction = .none
        return (true, .enter)
    }

    /// Requests exit from element fullscreen.
    /// When `shouldApplyDOMAndChromeNow` is `true`, the controller restores chrome and resolves JS immediately.
    /// When `false`, exit is deferred until `windowDidExitFullScreen` so YouTube doesn't flash comments mid-animation.
    mutating func requestExitElementFullscreen(for tabID: UUID?) -> (
        snapshot: ElementFullscreenSnapshot?,
        windowAction: WindowFullScreenAction,
        shouldApplyDOMAndChromeNow: Bool
    ) {
        guard let snap = elementSnapshot else {
            return (nil, .none, false)
        }
        if let tabID, snap.tabID != tabID {
            return (nil, .none, false)
        }

        if snap.wasWindowFullScreen {
            // User was already in window fullscreen before clicking YouTube fullscreen:
            // stay in the fullscreen Space and restore chrome immediately in place.
            elementSnapshot = nil
            deferDOMExitUntilWindowDidExit = false
            pendingAction = .none
            return (snap, .none, true)
        }

        if isWindowTransitioning {
            // Window is still animating into fullscreen; wait until DidEnter to toggle back out.
            pendingAction = .exit
            deferDOMExitUntilWindowDidExit = true
            return (snap, .none, false)
        }

        if isWindowFullScreen {
            // Trigger native single-window exit; keep pure video frame until DidExit.
            isWindowTransitioning = true
            pendingAction = .none
            deferDOMExitUntilWindowDidExit = true
            return (snap, .exit, false)
        }

        // Window is already windowed (e.g. enter failed or exited externally).
        elementSnapshot = nil
        deferDOMExitUntilWindowDidExit = false
        pendingAction = .none
        return (snap, .none, true)
    }

    mutating func windowWillEnterFullScreen() {
        isWindowTransitioning = true
    }

    /// Returns any deferred window action (e.g., user hit Esc before Enter finished).
    mutating func windowDidEnterFullScreen() -> WindowFullScreenAction {
        isWindowFullScreen = true
        isWindowTransitioning = false
        if pendingAction == .exit {
            pendingAction = .none
            isWindowTransitioning = true
            return .exit
        }
        pendingAction = .none
        return .none
    }

    mutating func windowWillExitFullScreen() {
        isWindowTransitioning = true
    }

    /// Returns the snapshot to restore (if element fullscreen was active) and any deferred action.
    mutating func windowDidExitFullScreen() -> (
        restoreSnapshot: ElementFullscreenSnapshot?,
        windowAction: WindowFullScreenAction,
        shouldNotifyJSExit: Bool
    ) {
        isWindowFullScreen = false
        isWindowTransitioning = false

        if pendingAction == .enter, elementSnapshot != nil {
            pendingAction = .none
            isWindowTransitioning = true
            return (nil, .enter, false)
        }

        pendingAction = .none
        let snap = elementSnapshot
        let notifyJS = deferDOMExitUntilWindowDidExit || snap != nil
        elementSnapshot = nil
        deferDOMExitUntilWindowDidExit = false
        return (snap, .none, notifyJS)
    }

    /// Cleans up transition flags if AppKit fails to enter fullscreen (e.g. rapid cancel).
    mutating func windowDidFailToEnterFullScreen() -> (
        restoreSnapshot: ElementFullscreenSnapshot?,
        shouldNotifyJSExit: Bool
    ) {
        isWindowTransitioning = false
        pendingAction = .none
        let snap = elementSnapshot
        elementSnapshot = nil
        deferDOMExitUntilWindowDidExit = false
        return (snap, snap != nil)
    }

    /// Cleans up transition flags if AppKit fails to exit fullscreen.
    mutating func windowDidFailToExitFullScreen() -> (
        restoreSnapshot: ElementFullscreenSnapshot?,
        shouldNotifyJSExit: Bool
    ) {
        isWindowTransitioning = false
        pendingAction = .none
        let snap = elementSnapshot
        elementSnapshot = nil
        deferDOMExitUntilWindowDidExit = false
        return (snap, snap != nil)
    }
}
