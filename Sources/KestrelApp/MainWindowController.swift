import AppKit
import WebKit

/// Primary macOS browser window with traffic-light-safe collapsing sidebar, precision Omnibox,
/// inline FindBarView, resizable NSSplitView (1/2/4 panes), Peek overlay, Identity editor,
/// Export menu (Markdown/PDF/PNG/Links), and live-preview Agent Activity Drawer.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, TabHostActionDelegate {
    nonisolated static func trafficLightSafeInset(sidebarOpen: Bool) -> CGFloat {
        sidebarOpen ? 12 : 74
    }

    nonisolated static func toolbarLeadingInset(sidebarOpen: Bool, isWindowFullScreen: Bool) -> CGFloat {
        isWindowFullScreen ? 12 : trafficLightSafeInset(sidebarOpen: sidebarOpen)
    }

    let store: BrowserStore
    let agentEngine: AgentEngine
    var onWindowClosed: ((MainWindowController) -> Void)?
    var onNewPrivateWindow: (() -> Void)?
    let extensionHost: ExtensionHost
    let sidebar: SidebarView
    let sidebarResizeHandle = SidebarResizeHandleView()
    let agentDrawer: AgentDrawerView
    let toolbar = NSView()
    let topRule = NSBox()
    var toolbarHeightConstraint: NSLayoutConstraint!
    private var sidebarWidthConstraint: NSLayoutConstraint!
    var leftStackLeadingConstraint: NSLayoutConstraint!
    private var drawerWidthConstraint: NSLayoutConstraint!
    var webContainerTopConstraint: NSLayoutConstraint!
    var webContainerLeadingConstraint: NSLayoutConstraint!
    var webContainerTrailingConstraint: NSLayoutConstraint!
    var fsEdgeConstraints: [NSLayoutConstraint] = []
    var fullscreenState = FullscreenTransitionState()
    private var expandedSidebarWidth: CGFloat = SidebarResizePolicy.clampPersistedWidth(
        UserDefaults.standard.double(forKey: SidebarResizePolicy.persistenceKey)
    )
    var isSidebarOpen = true
    var isDrawerOpen = false
    var isFloatingOnTop = false
    var isFocusMode = false
    var isCompactMode = UserDefaults.standard.bool(forKey: WindowChromePolicy.compactModeKey)
    var focusModeSnapshot: FocusModeSnapshot?
    var readerOriginalURLByTab: [UUID: String] = [:]
    var readingListPopover: ReadingListPopoverController?
    var tabSwitcherHUD: TabSwitcherHUD?
    var pdfViewers: [PDFViewerWindowController] = []

    private let omnibox = OmniboxView()
    private let suggestionsController = OmniboxSuggestionsController()
    private let findBar = FindBarView()
    private var findLastQuery = ""
    private var findLastCaseSensitive = false
    private var findLastTabID: UUID?
    private var findMatchIndex = 0
    private var findMatchTotal = 0
    private var findMatchFound = false
    private var findMatchCompleted = false
    private var findQueryGeneration: UInt64 = 0
    private var findStepGeneration: UInt64 = 0
    let webContainer = NSView()
    private let backBtn = HoverPillButton()
    private let fwdBtn = HoverPillButton()
    private let reloadBtn = HoverPillButton()
    private let downloadsBtn = HoverPillButton()
    let moreBtn = HoverPillButton()
    private let drawerBtn = NSButton()
    private var downloadsPopover: DownloadsPopoverController?
    private var bookmarkPopover: BookmarkPopoverController?
    private var siteInfoPopover: SiteInfoPopoverController?
    private var themeObserver: NSObjectProtocol?
    private var isActivePageLoading = false
    var devToolsView: DevToolsView?
    var devToolsHeightConstraint: NSLayoutConstraint?
    var webContainerBottomConstraint: NSLayoutConstraint?
    var isDevToolsOpen = false
    var isElementFullscreenActive: Bool { fullscreenState.isElementFullscreenActive }
    var devToolsHeight: CGFloat = 272
    var attachedConsoleTabID: UUID?
    var sourceWindow: NSWindow?
    var hosts: [UUID: TabWebViewHost] = [:]
    private var lastRenderedLayout: SplitLayout?
    private var lastRenderedTabIDs: [UUID] = []
    private var lastPushedRuleListsVersion: Int = -1
    var palette: CommandPaletteController?
    private var peekController: PeekOverlayController?
    private var appearanceObservation: NSKeyValueObservation?

    init(store: BrowserStore, agentEngine: AgentEngine, extensionHost: ExtensionHost? = nil) {
        self.store = store
        self.agentEngine = agentEngine
        self.extensionHost = extensionHost ?? ExtensionHost()
        self.sidebar = SidebarView(store: store)
        self.agentDrawer = AgentDrawerView(store: store)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = store.isPrivate ? "Kestrel — Private" : "Kestrel"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        if store.isPrivate {
            win.appearance = NSAppearance(named: .darkAqua)
        }
        win.minSize = NSSize(width: 820, height: 540)
        win.backgroundColor = KestrelTheme.ground
        win.collectionBehavior = [.fullScreenPrimary]
        if store.isPrivate {
            win.cascadeTopLeft(from: NSPoint(x: 120, y: 860))
        } else {
            win.center()
        }

        super.init(window: win)
        win.delegate = self
        if !store.isPrivate && !store.forceEphemeralStores {
            self.extensionHost.attach(window: win)
        }
        buildLayout()
        wireCallbacks()
        appearanceObservation = win.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.refreshAppearance() }
        }
        refreshAll()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func windowWillClose(_ notification: Notification) {
        suggestionsController.dismiss()
        if let themeObserver {
            NotificationCenter.default.removeObserver(themeObserver)
            self.themeObserver = nil
        }
        tabSwitcherHUD?.dismiss()
        readingListPopover?.close()
        if store.isPrivate || store.isSecondaryWindow {
            let tabIDs = Set(hosts.keys).union(agentEngine.cdpViewportWindows.keys).union(store.tabs.map(\.id))
            for tabID in tabIDs {
                agentEngine.cleanupCDPInteractionState(for: tabID)
            }
            if store.isPrivate {
                agentEngine.evidenceRecorder.cancelAll()
            }
            for tabID in Array(agentEngine.cdpViewportWindows.keys) where hosts[tabID] != nil {
                agentEngine.closeCDPViewportWindow(for: tabID)
            }
            for host in hosts.values { host.teardown() }
            hosts.removeAll()
            store.shutdown()
            onWindowClosed?(self)
        }
    }

    func activeWebView() -> WKWebView? {
        guard let tab = store.activeTab else { return nil }
        return host(for: tab).webView
    }

    func webView(forTabID id: UUID?) -> WKWebView? {
        guard let id else { return activeWebView() }
        guard let tab = store.tabs.first(where: { $0.id == id }) else { return nil }
        return host(for: tab).webView
    }

    func awaitExistingTabLoad(tabID: UUID, timeoutSeconds: Double = 8.0) async -> Bool {
        guard let tab = store.tabs.first(where: { $0.id == tabID }) else { return false }
        let tabHost = host(for: tab)
        let ok = await tabHost.awaitLoadCompletion(timeoutSeconds: timeoutSeconds)
        if ok && tab.urlString.hasPrefix("kestrel://") {
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return ok
    }

    func navigateAndAwaitLoad(tabID: UUID, urlString: String, timeoutSeconds: Double = 10.0) async -> Bool {
        guard let tab = store.tabs.first(where: { $0.id == tabID }) else { return false }
        let tabHost = host(for: tab)
        tabHost.load(urlString: urlString)
        return await tabHost.awaitLoadCompletion(timeoutSeconds: timeoutSeconds)
    }

    func reloadAndAwaitLoad(tabID: UUID, timeoutSeconds: Double = 10.0) async -> Bool {
        guard let tab = store.tabs.first(where: { $0.id == tabID }) else { return false }
        let tabHost = host(for: tab)
        tabHost.webView.reload()
        return await tabHost.awaitLoadCompletion(timeoutSeconds: timeoutSeconds)
    }

    func openTabAndAwaitLoad(urlString: String, agentOwned: Bool, timeoutSeconds: Double = 8.0) async -> Bool {
        let tab = store.openTab(urlString: urlString, agentOwned: agentOwned)
        let tabHost = host(for: tab)
        // host(for:) starts the initial load immediately (if store.onChange didn't already);
        // awaitLoadCompletion handles both in-flight and already-finished states without double-loading.
        let ok = await tabHost.awaitLoadCompletion(timeoutSeconds: timeoutSeconds)
        if ok && urlString.hasPrefix("kestrel://") {
            // Allow inline DOMContentLoaded / WebMCP registration script microtasks to settle.
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return ok
    }

    func cancelAllPendingNavigations() {
        for tabHost in hosts.values { tabHost.cancelPendingLoadWaiters() }
    }

    func surfaceTabForHumanHandoff(tabID: UUID, reason: String) {
        guard let tab = store.tabs.first(where: { $0.id == tabID }) else { return }
        if store.activeSpaceID != tab.spaceID {
            store.switchSpace(id: tab.spaceID)
        } else if store.splitLayout != .single && !store.splitTabIDs.contains(tab.id) {
            store.splitLayout = .single
            store.splitTabIDs = []
        }
        store.activeTabID = tab.id
        window?.makeKeyAndOrderFront(nil)
        if !isDrawerOpen { toggleAgentDrawer() }
        _ = store.beginHandoff(tabID: tab.id, url: tab.urlString, reason: reason)
        refreshAll()
    }

    private func refreshAppearance() {
        guard !fullscreenState.isElementFullscreenActive else { return }
        window?.backgroundColor = KestrelTheme.ground
        window?.contentView?.layer?.backgroundColor = KestrelTheme.ground.cgColor
        webContainer.layer?.backgroundColor = KestrelTheme.ground.cgColor
        toolbar.layer?.backgroundColor = KestrelTheme.ground.cgColor
    }

    private func buildLayout() {
        guard let root = window?.contentView else { return }
        root.wantsLayer = true
        root.layer?.backgroundColor = KestrelTheme.ground.cgColor

        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = KestrelTheme.ground.cgColor
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        topRule.boxType = .separator
        topRule.translatesAutoresizingMaskIntoConstraints = false

        let sidebarBtn = makeIconButton(symbol: "sidebar.left", tip: "Toggle Sidebar (⌘⇧S)", action: #selector(toggleSidebar))
        configureIconButton(backBtn, symbol: "chevron.left", tip: "Back (⌘[)", action: #selector(goBack))
        configureIconButton(fwdBtn, symbol: "chevron.right", tip: "Forward (⌘])", action: #selector(goForward))
        configureIconButton(reloadBtn, symbol: "arrow.clockwise", tip: "Reload (⌘R)", action: #selector(reloadOrStop))

        omnibox.translatesAutoresizingMaskIntoConstraints = false
        suggestionsController.faviconProvider = { [weak self] host in
            self?.store.faviconService.cachedIcon(forHost: host)
        }
        suggestionsController.onAccept = { [weak self] suggestion in
            self?.acceptOmniboxSuggestion(suggestion)
        }
        omnibox.onQueryChanged = { [weak self] query in
            self?.updateOmniboxSuggestions(query: query)
        }
        omnibox.onMoveSelection = { [weak self] delta in
            self?.suggestionsController.moveSelection(delta) ?? false
        }
        omnibox.onAcceptSelection = { [weak self] in
            guard let self, let picked = self.suggestionsController.acceptSelection() else { return false }
            self.acceptOmniboxSuggestion(picked)
            return true
        }
        omnibox.onEndEditing = { [weak self] in
            self?.suggestionsController.dismiss()
        }
        omnibox.onSubmit = { [weak self] val in
            guard let self, let tab = self.store.activeTab else { return }
            self.suggestionsController.dismiss()
            self.host(for: tab).load(urlString: val)
            self.window?.makeFirstResponder(self.host(for: tab).webView)
        }
        omnibox.onCancel = { [weak self] in
            guard let self, let tab = self.store.activeTab else { return }
            self.suggestionsController.dismiss()
            self.window?.makeFirstResponder(self.host(for: tab).webView)
        }
        omnibox.onSecurityIconClicked = { [weak self] anchor in self?.toggleSiteInfoPopover(relativeTo: anchor) }
        omnibox.onZoomResetClicked = { [weak self] in self?.resetZoom() }
        omnibox.onBookmarkClicked = { [weak self] anchor in self?.toggleBookmarkPopover(relativeTo: anchor) }
        omnibox.onAutofillClicked = { [weak self] _ in self?.autofillActiveTab() }
        omnibox.onShieldClicked = { [weak self] in self?.toggleSiteShield() }
        omnibox.onExportClicked = { [weak self] anchor in self?.showExportMenu(relativeTo: anchor) }

        drawerBtn.title = "Stop agents"
        drawerBtn.bezelStyle = .rounded
        drawerBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        drawerBtn.toolTip = "Show running agent tasks (⌘⇧A)"
        drawerBtn.target = self
        drawerBtn.action = #selector(toggleAgentDrawer)
        drawerBtn.isHidden = true

        downloadsBtn.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Downloads")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        downloadsBtn.contentTintColor = KestrelTheme.inkMuted
        downloadsBtn.toolTip = "Downloads (⌥⌘L)"
        downloadsBtn.target = self
        downloadsBtn.action = #selector(toggleDownloadsPopover)
        downloadsBtn.translatesAutoresizingMaskIntoConstraints = false
        downloadsBtn.widthAnchor.constraint(equalToConstant: 26).isActive = true
        downloadsBtn.heightAnchor.constraint(equalToConstant: 26).isActive = true

        moreBtn.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More options")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        moreBtn.contentTintColor = KestrelTheme.inkMuted
        moreBtn.toolTip = "More options (Split view, Export, Settings)"
        moreBtn.target = self
        moreBtn.action = #selector(showMoreMenu)
        moreBtn.translatesAutoresizingMaskIntoConstraints = false
        moreBtn.widthAnchor.constraint(equalToConstant: 26).isActive = true
        moreBtn.heightAnchor.constraint(equalToConstant: 26).isActive = true

        let leftStack = NSStackView(views: [sidebarBtn, backBtn, fwdBtn, reloadBtn])
        leftStack.spacing = 4
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [drawerBtn, downloadsBtn, moreBtn])
        rightStack.spacing = 6
        rightStack.alignment = .centerY
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        toolbar.addSubview(leftStack)
        toolbar.addSubview(omnibox)
        toolbar.addSubview(rightStack)

        sidebar.translatesAutoresizingMaskIntoConstraints = false
        webContainer.wantsLayer = true
        webContainer.layer?.backgroundColor = KestrelTheme.ground.cgColor
        webContainer.translatesAutoresizingMaskIntoConstraints = false
        agentDrawer.translatesAutoresizingMaskIntoConstraints = false
        agentDrawer.isHidden = true
        findBar.isHidden = true
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.onQueryChanged = { [weak self] query, forward, caseSens in
            self?.handleFindQueryChanged(query: query, forward: forward, caseSensitive: caseSens)
        }
        findBar.onDismiss = { [weak self] in
            guard let self else { return }
            self.resetFindState()
            self.findBar.isHidden = true
            if let tab = self.store.activeTab {
                self.window?.makeFirstResponder(self.host(for: tab).webView)
            }
        }

        sidebarResizeHandle.translatesAutoresizingMaskIntoConstraints = false
        sidebarResizeHandle.onDragWidth = { [weak self] proposedX in
            self?.handleSidebarResizeDrag(proposedWidth: proposedX)
        }
        sidebarResizeHandle.onDragEnded = { [weak self] in
            self?.persistSidebarWidth()
        }
        sidebarResizeHandle.onDoubleClickReset = { [weak self] in
            self?.resetSidebarWidth()
        }

        root.addSubview(sidebar)
        root.addSubview(toolbar)
        root.addSubview(topRule)
        root.addSubview(webContainer)
        root.addSubview(findBar)
        root.addSubview(agentDrawer)
        root.addSubview(sidebarResizeHandle)

        sidebarWidthConstraint = sidebar.widthAnchor.constraint(equalToConstant: expandedSidebarWidth)
        sidebar.updateLayoutDensity(width: expandedSidebarWidth)
        leftStackLeadingConstraint = leftStack.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: Self.trafficLightSafeInset(sidebarOpen: true))
        drawerWidthConstraint = agentDrawer.widthAnchor.constraint(equalToConstant: 0)
        let webTop = webContainer.topAnchor.constraint(equalTo: topRule.bottomAnchor)
        let webLeading = webContainer.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor)
        let webTrailing = webContainer.trailingAnchor.constraint(equalTo: agentDrawer.leadingAnchor)
        let webBottom = webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        webContainerTopConstraint = webTop
        webContainerLeadingConstraint = webLeading
        webContainerTrailingConstraint = webTrailing
        webContainerBottomConstraint = webBottom
        fsEdgeConstraints = [
            webContainer.topAnchor.constraint(equalTo: root.topAnchor),
            webContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ]

        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebarWidthConstraint,

            sidebarResizeHandle.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarResizeHandle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarResizeHandle.centerXAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sidebarResizeHandle.widthAnchor.constraint(equalToConstant: 8),

            toolbar.topAnchor.constraint(equalTo: root.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: agentDrawer.leadingAnchor),
            {
                toolbarHeightConstraint = toolbar.heightAnchor.constraint(equalToConstant: WindowChromePolicy.toolbarHeight(compact: isCompactMode))
                return toolbarHeightConstraint
            }(),

            leftStackLeadingConstraint,
            leftStack.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            rightStack.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            omnibox.leadingAnchor.constraint(equalTo: leftStack.trailingAnchor, constant: 12),
            omnibox.trailingAnchor.constraint(equalTo: rightStack.leadingAnchor, constant: -12),
            omnibox.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            topRule.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            topRule.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            topRule.heightAnchor.constraint(equalToConstant: 1),

            webTop,
            webLeading,
            webTrailing,
            webBottom,

            findBar.topAnchor.constraint(equalTo: webContainer.topAnchor, constant: 10),
            findBar.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor, constant: -14),

            agentDrawer.topAnchor.constraint(equalTo: root.topAnchor),
            agentDrawer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            agentDrawer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            drawerWidthConstraint,
        ])
    }

    private func makeIconButton(symbol: String, tip: String, action: Selector) -> HoverPillButton {
        let btn = HoverPillButton()
        configureIconButton(btn, symbol: symbol, tip: tip, action: action)
        return btn
    }

    private func configureIconButton(_ btn: HoverPillButton, symbol: String, tip: String, action: Selector) {
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        btn.contentTintColor = KestrelTheme.inkMuted
        btn.toolTip = tip
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.widthAnchor.constraint(equalToConstant: 26).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
    }

    private func wireCallbacks() {
        store.onChange = { [weak self] in self?.refreshAll() }
        store.onDirty = { [weak self] flags in self?.handleStoreDirty(flags) }
        store.onCloseTab = { [weak self] tabID in
            guard let self else { return }
            self.agentEngine.cleanupCDPInteractionState(for: tabID)
            self.agentEngine.evidenceRecorder.cancelForTab(tabID: tabID)
            self.agentEngine.closeCDPViewportWindow(for: tabID)
            if self.fullscreenState.owningTabID == tabID {
                self.requestExitElementFullscreen(tabID: tabID)
            }
            if let removed = self.hosts.removeValue(forKey: tabID) {
                removed.teardown()
            }
            if self.attachedConsoleTabID == tabID {
                self.attachedConsoleTabID = nil
            }
            if self.lastRenderedTabIDs.contains(tabID) {
                self.lastRenderedTabIDs = []
            }
        }
        store.onHibernateTab = { [weak self] tabID in
            self?.evictHostForHibernation(tabID: tabID)
        }
        store.hibernationVeto = { [weak self] tabID in
            guard let self else { return true }
            if self.fullscreenState.owningTabID == tabID { return true }
            if self.agentEngine.cdpViewportWindows[tabID] != nil { return true }
            if !self.store.isPrivate && self.agentEngine.activeTaskCount > 0,
               self.store.tabs.first(where: { $0.id == tabID })?.isAgentOwned == true {
                return true
            }
            guard let wv = self.hosts[tabID]?.webView else { return false }
            if wv.cameraCaptureState != .none || wv.microphoneCaptureState != .none {
                return true
            }
            let playbackState: WKMediaPlaybackState = await withCheckedContinuation { cont in
                wv.requestMediaPlaybackState { state in
                    cont.resume(returning: state)
                }
            }
            return playbackState == .playing
        }
        if !store.isPrivate {
            agentEngine.onApprovalRequested = { [weak self] req in
                ApprovalSheetPresenter.present(request: req, over: self?.window)
            }
            agentEngine.onLiveFrameUpdated = { [weak self] img, status, url, active in
                self?.agentDrawer.updateLiveFrame(img, status: status, url: url, active: active)
            }
        }
        sidebar.onSelectTab = { [weak self] id in self?.store.activeTabID = id; self?.refreshAll() }
        sidebar.onCloseTab = { [weak self] id in
            self?.store.closeTab(id: id)
        }
        sidebar.onMoveTab = { [weak self] id, destIdx in
            self?.store.moveTab(id: id, toIndexInActiveSpace: destIdx)
        }
        sidebar.onToggleMute = { [weak self] id in
            guard let self else { return }
            let muted = self.store.toggleTabMute(id: id)
            self.hosts[id]?.setMediaMuted(muted)
        }
        sidebar.onPauseAllMedia = { [weak self] id in
            self?.hosts[id]?.pauseAllMedia()
        }
        sidebar.onNewTab = { [weak self] in
            self?.store.openTab(urlString: "kestrel://start")
            self?.focusAddressBar()
        }
        sidebar.onOpenURLInNewTab = { [weak self] urlString in
            guard let self else { return }
            self.store.openTab(urlString: urlString)
            self.refreshAll()
        }
        sidebar.onReopenClosedTab = { [weak self] in
            self?.store.reopenLastClosed()
        }
        sidebar.onNewPrivateWindow = { [weak self] in
            self?.onNewPrivateWindow?()
        }
        sidebar.onOpenCommandPalette = { [weak self] in
            self?.showCommandPalette()
        }
        sidebar.onNewSpace = { [weak self] in self?.promptNewSpace() }
        sidebar.onEditSpace = { [weak self] sp in self?.requestEditSpaceIdentity(space: sp) }
        sidebar.onSwitchSpace = { [weak self] sid in self?.store.switchSpace(id: sid) }
        sidebar.onOpenDashboard = { [weak self] url in self?.openOrFocusDashboard(url: url) }
        agentDrawer.onKillAll = { [weak self] in self?.triggerKillSwitch() }
        agentDrawer.onExportAudit = { [weak self] in self?.exportAuditLog() }
        agentDrawer.onVerifyAudit = { [weak self] in self?.verifyAuditChain() }
        agentDrawer.isCDPRunning = { [weak self] in self?.agentEngine.isCDPServerRunning ?? false }
        agentDrawer.cdpPortProvider = { [weak self] in self?.agentEngine.cdpServerPort ?? 9222 }
        agentDrawer.onToggleCDP = { [weak self] in
            guard let self else { return false }
            if self.agentEngine.isCDPServerRunning {
                self.agentEngine.stopCDPServer()
                self.store.recordEvent(actor: "cdp", action: "serve_stop", target: "127.0.0.1:\(self.agentEngine.cdpServerPort)", status: "ok", detail: "Stopped native Kestrel CDP server", tokens: 0, owasp: nil)
                return false
            }
            return self.agentEngine.startCDPServer(port: 9222)
        }

        store.downloadManager.presentSavePanel = { [weak self] suggestedName, defaultDir, completion in
            guard let window = self?.window else {
                completion(DownloadManager.uniqueDestinationURL(directory: defaultDir, suggestedFilename: suggestedName))
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            panel.directoryURL = defaultDir
            panel.beginSheetModal(for: window) { resp in
                Task { @MainActor in
                    completion(resp == .OK ? panel.url : nil)
                }
            }
        }

        themeObserver = NotificationCenter.default.addObserver(
            forName: KestrelTheme.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyThemeUpdate() }
        }
    }

    private func pushCompiledRuleListsToOpenHostsIfNeeded() {
        let currentVersion = store.compiledRuleListsVersion
        guard currentVersion > 0, currentVersion != lastPushedRuleListsVersion else { return }
        lastPushedRuleListsVersion = currentVersion
        let ruleLists = store.compiledRuleLists
        for (tabID, host) in hosts {
            let hostName = host.webView.url?.host
                ?? store.tabs.first(where: { $0.id == tabID }).flatMap({ URL(string: $0.urlString)?.host })
            let enabled = store.isShieldEnabled(for: hostName)
            host.applyShieldRules(enabled: enabled, ruleLists: ruleLists, version: currentVersion)
        }
    }

    private func handleStoreDirty(_ flags: StoreDirtyFlags) {
        let refreshedAll = flags.contains(.tabs) || flags.contains(.space)
        if refreshedAll {
            refreshAll()
        }
        if flags.contains(.shield) {
            pushCompiledRuleListsToOpenHostsIfNeeded()
        }
        if !refreshedAll && (flags.contains(.shield) || flags.contains(.agents)) {
            updateToolbarBadges()
        }
        if isDrawerOpen && (flags.contains(.agents) || flags.contains(.logs) || flags.contains(.handoff)) {
            agentDrawer.reload()
        }
        if isDevToolsOpen && flags.contains(.logs), let tab = store.activeTab {
            let scopedLogs = store.consoleLog.filter { $0.tabID == nil || $0.tabID == tab.id }
            devToolsView?.updateConsoleLogs(scopedLogs)
        }
        if flags.contains(.downloads) {
            updateDownloadsIndicator()
            downloadsPopover?.reload()
            for host in hosts.values where host.webView.url?.fragment == "downloads" {
                host.pushDownloadsToInternalPage()
            }
        }
        if flags.contains(.bookmarks) {
            updateBookmarkIndicator()
            for host in hosts.values where host.webView.url?.fragment == "bookmarks" {
                host.pushBookmarksToInternalPage()
            }
        }
        if flags.contains(.history) {
            for host in hosts.values where host.webView.url?.fragment == "history" {
                host.pushHistoryToInternalPage()
            }
        }
        if flags.contains(.data) {
            let targets = hosts.values.filter { host in
                let frag = host.webView.url?.fragment
                return frag == "data" || frag == "privacy" || frag == "storage" || frag == "settings"
            }
            if !targets.isEmpty {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let usage = await self.store.dataMaintenance.measureUsage()
                    let dict = usage.toPayloadDictionary(
                        policy: self.store.dataMaintenance.policy,
                        disableAuditClear: self.store.mdm.disableAuditClear,
                        isPrivate: self.store.isPrivate
                    )
                    guard let data = try? JSONSerialization.data(withJSONObject: dict),
                          let json = String(data: data, encoding: .utf8) else { return }
                    for host in targets {
                        let frag = host.webView.url?.fragment
                        if frag == "data" || frag == "privacy" || frag == "storage" || frag == "settings" {
                            _ = try? await host.webView.evaluateJavaScript("window.__kestrelUpdateStorage && window.__kestrelUpdateStorage(\(json));")
                        }
                    }
                }
            }
        }
        if flags.contains(.theme) {
            applyThemeUpdate()
        }
    }

    private func updateDownloadsIndicator() {
        let active = store.downloadManager.activeCount
        let symbol = active > 0 ? "arrow.down.circle.fill" : "arrow.down.circle"
        downloadsBtn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Downloads")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        downloadsBtn.contentTintColor = active > 0 ? KestrelTheme.accent : KestrelTheme.inkMuted
        downloadsBtn.toolTip = active > 0 ? "Downloads (\(active) active) (⌥⌘L)" : "Downloads (⌥⌘L)"
    }

    func applyThemeUpdate() {
        refreshAppearance()
        sidebar.refreshTheme()
        sidebarResizeHandle.refreshTheme()
        findBar.refreshTheme()
        suggestionsController.refreshTheme()
        omnibox.setURL(
            store.activeTab?.urlString ?? "kestrel://start",
            isInternal: store.activeTab?.urlString.hasPrefix("kestrel://") ?? true,
            isTLSError: isActiveTabTLSError()
        )
        updateToolbarBadges()
        updateDownloadsIndicator()
        downloadsPopover?.refreshTheme()
        lastRenderedTabIDs = []
        renderActiveWebViews()
        for host in hosts.values {
            host.applyThemeToInternalPage()
        }
    }

    @objc func toggleDownloadsPopover() {
        if downloadsPopover == nil {
            let pop = DownloadsPopoverController(store: store)
            pop.onRetry = { [weak self] id in self?.requestRetryDownload(id: id) }
            pop.onShowAll = { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#downloads") }
            downloadsPopover = pop
        }
        downloadsPopover?.show(relativeTo: downloadsBtn)
    }

    func requestChooseDownloadFolder(completion: @escaping @MainActor (URL?) -> Void) {
        guard let window else {
            completion(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.directoryURL = store.downloadManager.downloadDirectory
        panel.beginSheetModal(for: window) { resp in
            Task { @MainActor in
                completion(resp == .OK ? panel.url : nil)
            }
        }
    }

    func requestRetryDownload(id: UUID) {
        store.downloadManager.retry(id: id, webView: activeWebView()) { [weak self] url in
            guard let self, let tab = self.store.activeTab else { return }
            self.host(for: tab).load(urlString: url)
        }
    }

    private func updateBookmarkIndicator() {
        if let tab = store.activeTab {
            let isInternal = tab.urlString.hasPrefix("kestrel://")
            let scheme = URL(string: tab.urlString)?.scheme?.lowercased()
            let canBookmark = !isInternal && (scheme == "http" || scheme == "https")
            omnibox.setBookmarked(canBookmark && store.bookmarksStore.isBookmarked(url: tab.urlString), isInternal: !canBookmark)
            let origin = (!store.isPrivate && !tab.isAgentOwned) ? KeychainAutofill.normalizeOrigin(tab.urlString) : ""
            let hasSaved = !origin.isEmpty && KeychainAutofill.hasCredential(forOrigin: origin)
            omnibox.setSavedLoginAvailable(hasSaved, origin: origin.isEmpty ? nil : origin)
        } else {
            omnibox.setBookmarked(false, isInternal: true)
            omnibox.setSavedLoginAvailable(false, origin: nil)
        }
    }

    @objc func autofillActiveTab() {
        guard !store.isPrivate,
              let tab = store.activeTab,
              !tab.isAgentOwned,
              let wv = activeWebView() else { return }
        let origin = KeychainAutofill.normalizeOrigin(wv.url?.absoluteString ?? tab.urlString)
        let credentials = origin.isEmpty ? [] : KeychainAutofill.loadAll(origin: origin)
        guard !credentials.isEmpty,
              let win = window else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Autofill login for \(origin)?"
        var picker: NSPopUpButton?
        if credentials.count == 1 {
            alert.informativeText = "Account: \(credentials[0].username)\n\nCredentials will be injected inside an isolated content world without exposing the password to page scripts."
        } else {
            alert.informativeText = "Choose an account to inject inside an isolated content world without exposing the password to page scripts."
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
            popup.addItems(withTitles: credentials.map(\.username))
            alert.accessoryView = popup
            picker = popup
        }
        alert.addButton(withTitle: "Autofill")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: win) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            let selectedIdx = picker?.indexOfSelectedItem ?? 0
            let chosen = credentials.indices.contains(selectedIdx) ? credentials[selectedIdx] : credentials[0]
            Task { @MainActor in
                let res = await KeychainAutofill.fillActivePage(webView: wv, expectedOrigin: origin, credential: chosen)
                let ok = (res["injected"] as? Bool) == true
                self?.store.recordEvent(
                    actor: "keychain",
                    action: "human_autofill",
                    target: origin,
                    status: ok ? "ok" : "warn",
                    detail: (res["reason"] as? String) ?? (ok ? "Autofilled saved login (secret omitted)" : "Autofill skipped"),
                    tokens: 0,
                    owasp: "ASI03"
                )
            }
        }
    }

    func requestSavePasswordPrompt(tabID: UUID, origin: String, username: String, password: String) {
        guard let tab = store.tabs.first(where: { $0.id == tabID }),
              let win = window else { return }
        let existing = KeychainAutofill.load(origin: origin, username: username)
        guard KeychainAutofill.shouldOfferSavePrompt(
            origin: origin,
            username: username,
            password: password,
            isPrivate: store.isPrivate,
            isAgentOwned: tab.isAgentOwned,
            existing: existing
        ) else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = existing == nil ? "Save password for \(origin)?" : "Update saved password for \(origin)?"
        alert.informativeText = "Stored locally in macOS Keychain (this device only)."
        let userField = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        userField.stringValue = username
        userField.placeholderString = "Username"
        alert.accessoryView = userField
        alert.addButton(withTitle: existing == nil ? "Save" : "Update")
        alert.addButton(withTitle: "Not Now")
        alert.beginSheetModal(for: win) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            let saved = KeychainAutofill.save(origin: origin, username: userField.stringValue, password: password)
            if saved {
                self?.store.recordEvent(
                    actor: "keychain",
                    action: "password_saved",
                    target: origin,
                    status: "ok",
                    detail: "Saved login via human prompt (secret omitted)",
                    tokens: 0,
                    owasp: "ASI03"
                )
                self?.updateBookmarkIndicator()
            }
        }
    }

    @objc func toggleBookmarkOnActiveTab() {
        toggleBookmarkPopover(relativeTo: omnibox.bookmarkAnchorView)
    }

    private func toggleBookmarkPopover(relativeTo anchor: NSView) {
        guard let tab = store.activeTab,
              let scheme = URL(string: tab.urlString)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }

        let existing = store.bookmarksStore.bookmark(forURL: tab.urlString)
        let isNew = existing == nil
        guard let item = existing ?? store.bookmarksStore.add(title: tab.title, url: tab.urlString, folder: "Bookmarks") else { return }
        if isNew {
            store.markDirty(.bookmarks)
        }
        if bookmarkPopover == nil {
            let pop = BookmarkPopoverController()
            pop.onSave = { [weak self] id, title, folder in
                self?.store.bookmarksStore.update(id: id, title: title, folder: folder)
                self?.store.markDirty(.bookmarks)
            }
            pop.onDelete = { [weak self] id in
                self?.store.bookmarksStore.remove(id: id)
                self?.store.markDirty(.bookmarks)
            }
            bookmarkPopover = pop
        }
        bookmarkPopover?.show(item: item, folders: store.bookmarksStore.folders, isNewlyAdded: isNew, relativeTo: anchor)
    }

    private func updateToolbarBadges() {
        if let tab = store.activeTab {
            let isInternal = tab.urlString.hasPrefix("kestrel://")
            let hostName = URL(string: tab.urlString)?.host
            let enabled = store.isShieldEnabled(for: hostName)
            omnibox.setShieldState(enabled: enabled, blockedCount: store.latestShieldStats.blocked_requests, isInternal: isInternal)
        }
        updateBookmarkIndicator()
        let activeAgents = store.isPrivate ? 0 : agentEngine.activeTaskCount
        let blocked = store.isPrivate ? 0 : store.agentEvents.filter { $0.status == "blocked" }.count
        let showAgentControl = !store.isPrivate && (isDrawerOpen || activeAgents > 0 || blocked > 0)
        drawerBtn.isHidden = !showAgentControl
        if activeAgents > 0 {
            drawerBtn.title = "Stop agents (\(activeAgents))"
            drawerBtn.contentTintColor = KestrelTheme.danger
        } else if !isDrawerOpen && blocked > 0 {
            drawerBtn.title = "Agents (\(blocked))"
            drawerBtn.contentTintColor = KestrelTheme.warn
        } else {
            drawerBtn.title = "Agents"
            drawerBtn.contentTintColor = KestrelTheme.inkMuted
        }
    }

    private func evictHostForHibernation(tabID: UUID) {
        agentEngine.evidenceRecorder.cancelForTab(tabID: tabID)
        agentEngine.closeCDPViewportWindow(for: tabID)
        if fullscreenState.owningTabID == tabID {
            requestExitElementFullscreen(tabID: tabID)
        }
        guard let existing = hosts.removeValue(forKey: tabID) else { return }
        if lastRenderedTabIDs.contains(tabID) {
            lastRenderedTabIDs = []
        }
        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func fire(_ block: () -> Void) {
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                block()
            }
        }
        let once = OnceFlag()
        let finishTeardown: @MainActor (Double?) -> Void = { [weak self] scrollY in
            once.fire {
                if let scrollY,
                   let idx = self?.store.tabs.firstIndex(where: { $0.id == tabID }),
                   self?.store.tabs[idx].isHibernated == true {
                    self?.store.tabs[idx].scrollY = scrollY
                }
                existing.teardown()
            }
        }
        existing.webView.evaluateJavaScript("window.scrollY") { val, _ in
            let y = (val as? Double) ?? ((val as? NSNumber)?.doubleValue ?? 0)
            Task { @MainActor in finishTeardown(y) }
        }
        // Guarantee teardown even if WebContent process is suspended or unresponsive.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            finishTeardown(nil)
        }
        existing.webView.stopLoading()
        existing.webView.removeFromSuperview()
    }

    func host(for tab: BrowserTabModel) -> TabWebViewHost {
        if let existing = hosts[tab.id] { return existing }
        let space = store.spaces.first(where: { $0.id == tab.spaceID }) ?? store.activeSpace
        let created = TabWebViewHost(
            tab: tab,
            space: space,
            store: store,
            webExtensionController: (!store.isPrivate && !store.forceEphemeralStores && tab.browserContextID == nil) ? extensionHost.sharedController : nil,
            actionHandler: self
        )
        hosts[tab.id] = created
        created.load(urlString: tab.urlString)
        return created
    }

    func refreshAll() {
        if let ownerID = fullscreenState.owningTabID, store.activeTabID != ownerID {
            requestExitElementFullscreen(tabID: ownerID)
        }
        sidebar.reload()
        if isDrawerOpen && !fullscreenState.isElementFullscreenActive {
            agentDrawer.reload()
        }
        renderActiveWebViews()
        syncDevToolsForActiveTab()

        if let tab = store.activeTab {
            let isInternal = tab.urlString.hasPrefix("kestrel://")
            if !omnibox.isFocused {
                omnibox.setURL(tab.urlString, isInternal: isInternal, isTLSError: isActiveTabTLSError())
            }
            let zoomHost = hosts[tab.id]?.webView.url?.host ?? URL(string: tab.urlString)?.host
            let zoom = isInternal ? 1.0 : store.zoomLevel(forHost: zoomHost)
            omnibox.setZoomLevel(zoom, isInternal: isInternal)
            if let tabHost = hosts[tab.id], !isInternal, abs(tabHost.webView.pageZoom - zoom) >= 0.005 {
                tabHost.webView.pageZoom = zoom
            }
            moreBtn.contentTintColor = tab.isLockdown ? KestrelTheme.danger : KestrelTheme.inkMuted
            syncNavigationControls(for: hosts[tab.id]?.webView)
        } else {
            omnibox.setZoomLevel(1.0, isInternal: true)
            backBtn.isEnabled = false
            fwdBtn.isEnabled = false
            updateLoadingIndicator(progress: 0)
        }
        updateToolbarBadges()
    }

    func detachTabForCDPViewport(tabID: UUID) {
        if fullscreenState.owningTabID == tabID {
            requestExitElementFullscreen(tabID: tabID)
        }
        if lastRenderedTabIDs.contains(tabID) {
            hosts[tabID]?.webView.removeFromSuperview()
            lastRenderedTabIDs = []
        }
    }

    func restoreTabFromCDPViewport(tabID: UUID) {
        let shouldReattach = store.activeTabID == tabID || store.splitTabIDs.contains(tabID)
        if shouldReattach {
            lastRenderedTabIDs = []
            refreshAll()
        }
    }

    @discardableResult
    private func renderActiveWebViews() -> SplitLayout {
        guard let active = store.activeTab else {
            lastRenderedLayout = nil
            lastRenderedTabIDs = []
            webContainer.subviews.forEach { $0.removeFromSuperview() }
            return .single
        }

        let desiredLayout: SplitLayout
        let desiredIDs: [UUID]

        if let ownerID = fullscreenState.owningTabID,
           store.tabs.contains(where: { $0.id == ownerID }) {
            desiredLayout = .single
            desiredIDs = [ownerID]
        } else if store.splitLayout == .quad && store.splitTabIDs.count >= 4 {
            let valid = store.splitTabIDs.prefix(4).compactMap { id in store.tabs.first(where: { $0.id == id })?.id }
            if valid.count == 4 {
                desiredLayout = .quad
                desiredIDs = valid
            } else {
                desiredLayout = .single
                desiredIDs = [active.id]
            }
        } else if store.splitLayout == .dual,
                  store.splitTabIDs.count >= 2,
                  let secTab = store.tabs.first(where: { $0.id == store.splitTabIDs[1] }),
                  secTab.id != active.id {
            desiredLayout = .dual
            desiredIDs = [active.id, secTab.id]
        } else {
            desiredLayout = .single
            desiredIDs = [active.id]
        }

        // Preserve WKWebView first responder, active typing, IME, scroll, and constraints when layout hasn't changed.
        let renderedIDs = desiredIDs.filter { agentEngine.cdpViewportWindows[$0] == nil }
        if desiredLayout == lastRenderedLayout && renderedIDs == lastRenderedTabIDs {
            return desiredLayout
        }
        lastRenderedLayout = desiredLayout
        lastRenderedTabIDs = renderedIDs

        webContainer.subviews.forEach { $0.removeFromSuperview() }

        let tabModels = renderedIDs.compactMap { id in store.tabs.first(where: { $0.id == id }) }
        let views = tabModels.map { tab -> NSView in
            let wv = host(for: tab).webView
            wv.translatesAutoresizingMaskIntoConstraints = false
            wv.wantsLayer = true
            if desiredLayout != .single && tab.id == active.id {
                wv.layer?.borderWidth = 1.5
                wv.layer?.borderColor = KestrelTheme.accent.cgColor
            } else {
                wv.layer?.borderWidth = 0
                wv.layer?.borderColor = nil
            }
            return wv
        }
        if desiredLayout == .quad && views.count == 4 {
            let topSplit = NSSplitView()
            topSplit.isVertical = true
            topSplit.dividerStyle = .thin
            topSplit.addArrangedSubview(views[0])
            topSplit.addArrangedSubview(views[1])

            let botSplit = NSSplitView()
            botSplit.isVertical = true
            botSplit.dividerStyle = .thin
            botSplit.addArrangedSubview(views[2])
            botSplit.addArrangedSubview(views[3])

            let outer = NSSplitView()
            outer.isVertical = false
            outer.dividerStyle = .thin
            outer.addArrangedSubview(topSplit)
            outer.addArrangedSubview(botSplit)
            outer.translatesAutoresizingMaskIntoConstraints = false
            webContainer.addSubview(outer)
            NSLayoutConstraint.activate([
                outer.topAnchor.constraint(equalTo: webContainer.topAnchor),
                outer.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
                outer.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
                outer.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            ])
        } else if desiredLayout == .dual && views.count == 2 {
            let split = NSSplitView()
            split.isVertical = true
            split.dividerStyle = .thin
            split.addArrangedSubview(views[0])
            split.addArrangedSubview(views[1])
            split.translatesAutoresizingMaskIntoConstraints = false
            webContainer.addSubview(split)
            NSLayoutConstraint.activate([
                split.topAnchor.constraint(equalTo: webContainer.topAnchor),
                split.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
                split.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
                split.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            ])
        } else if let primaryView = views.first {
            primaryView.translatesAutoresizingMaskIntoConstraints = false
            webContainer.addSubview(primaryView)
            NSLayoutConstraint.activate([
                primaryView.topAnchor.constraint(equalTo: webContainer.topAnchor),
                primaryView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
                primaryView.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
                primaryView.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            ])
        }
        return desiredLayout
    }

    @objc func navigateBack() { if let tab = store.activeTab { hosts[tab.id]?.webView.goBack() } }
    @objc func navigateForward() { if let tab = store.activeTab { hosts[tab.id]?.webView.goForward() } }
    @objc func reloadActivePage(force: Bool = false) {
        guard let tab = store.activeTab, let host = hosts[tab.id] else { return }
        let currentURL = host.webView.url?.absoluteString
        if let failed = host.lastFailedURL, currentURL == nil || currentURL == "about:blank" {
            host.load(urlString: failed)
            return
        }
        if force { host.webView.reloadFromOrigin() }
        else { host.webView.reload() }
    }
    @objc private func goBack() { navigateBack() }
    @objc private func goForward() { navigateForward() }
    @objc private func reloadOrStop() {
        guard let tab = store.activeTab, let host = hosts[tab.id] else { return }
        if isActivePageLoading {
            host.webView.stopLoading()
            updateLoadingIndicator(progress: 1.0)
        } else {
            let currentURL = host.webView.url?.absoluteString
            if let failed = host.lastFailedURL, currentURL == nil || currentURL == "about:blank" {
                host.load(urlString: failed)
            } else {
                host.webView.reload()
            }
        }
    }

    private func syncNavigationControls(for webView: WKWebView?) {
        backBtn.isEnabled = webView?.canGoBack ?? false
        fwdBtn.isEnabled = webView?.canGoForward ?? false
        updateLoadingIndicator(progress: webView?.estimatedProgress ?? 0)
    }

    private func updateLoadingIndicator(progress: Double) {
        let loading = progress > 0.02 && progress < 0.99
        guard loading != isActivePageLoading else { return }
        isActivePageLoading = loading
        reloadBtn.image = NSImage(
            systemSymbolName: loading ? "xmark" : "arrow.clockwise",
            accessibilityDescription: loading ? "Stop loading" : "Reload"
        )
        reloadBtn.toolTip = loading ? "Stop loading (Esc)" : "Reload (⌘R)"
    }
    @objc func toggleZapper() { if let tab = store.activeTab { hosts[tab.id]?.webView.evaluateJavaScript(KestrelWebScripts.elementZapperJS) } }

    private func isActiveTabTLSError() -> Bool {
        guard let tab = store.activeTab,
              let url = URL(string: tab.urlString),
              url.scheme?.lowercased() == "https",
              let cert = hosts[tab.id]?.certificateSummary(forHost: url.host) else {
            return false
        }
        return !cert.isTrusted
    }

    private func buildActiveSiteInfoSnapshot() -> SiteInfoSnapshot {
        guard let tab = store.activeTab else {
            return SiteInfoSnapshot.build(
                urlString: "",
                isShieldEnabled: true,
                isLockdown: false,
                certificateSummary: nil,
                permissions: [:]
            )
        }
        let activeURLString = hosts[tab.id]?.webView.url?.absoluteString ?? tab.urlString
        let hostName = hosts[tab.id]?.webView.url?.host ?? URL(string: tab.urlString)?.host
        let originKey = BrowserStore.normalizePermissionOrigin(urlString: activeURLString)
        let savedPerms = originKey.map { store.sitePermissions(forOrigin: $0) } ?? [:]
        return SiteInfoSnapshot.build(
            urlString: activeURLString,
            isShieldEnabled: store.isShieldEnabled(for: hostName),
            isLockdown: tab.isLockdown,
            certificateSummary: hosts[tab.id]?.certificateSummary(forHost: hostName),
            permissions: savedPerms,
            customization: store.siteCustomization(forHost: hostName)
        )
    }

    private func toggleSiteInfoPopover(relativeTo anchor: NSView) {
        if let existing = siteInfoPopover, existing.isShown {
            existing.close()
            return
        }
        if siteInfoPopover == nil {
            let pop = SiteInfoPopoverController()
            pop.onToggleShield = { [weak self] in
                guard let self else { return }
                self.toggleSiteShield()
                self.siteInfoPopover?.update(snapshot: self.buildActiveSiteInfoSnapshot())
            }
            pop.onToggleLockdown = { [weak self] in
                guard let self else { return }
                self.toggleLockdown()
                self.siteInfoPopover?.update(snapshot: self.buildActiveSiteInfoSnapshot())
            }
            pop.onUpdateCustomization = { [weak self] host, updated in
                guard let self else { return }
                let prev = self.store.siteCustomization(forHost: host)
                self.store.setSiteCustomization(updated, forHost: host)
                if let tab = self.store.activeTab, let wv = self.activeWebView() {
                    if prev.blockJS != updated.blockJS || prev.forceDark != updated.forceDark || prev.killSticky != updated.killSticky || prev.unlockCopyPaste != updated.unlockCopyPaste || prev.blockWebfonts != updated.blockWebfonts {
                        wv.reload()
                    }
                    _ = tab
                }
                self.siteInfoPopover?.update(snapshot: self.buildActiveSiteInfoSnapshot())
                self.siteInfoPopover?.setFeedback("Updated site settings for \(host).")
            }
            pop.onResetPermissions = { [weak self] host in
                guard let self else { return }
                let activeURL = self.store.activeTab.flatMap { self.hosts[$0.id]?.webView.url?.absoluteString ?? $0.urlString }
                if let originKey = BrowserStore.normalizePermissionOrigin(urlString: activeURL),
                   URL(string: originKey)?.host?.lowercased() == host.lowercased() {
                    self.store.resetSitePermissions(forOrigin: originKey)
                } else {
                    self.store.resetSitePermissions(forHost: host)
                }
                self.store.recordEvent(actor: "privacy", action: "reset_permissions", target: host, status: "ok", detail: "Cleared saved site permissions", tokens: 0, owasp: nil)
                self.siteInfoPopover?.update(snapshot: self.buildActiveSiteInfoSnapshot())
                self.siteInfoPopover?.setFeedback("Permissions reset for \(host).")
            }
            pop.onClearSiteData = { [weak self] host in
                self?.clearCookiesAndSiteData(forHost: host)
            }
            siteInfoPopover = pop
        }
        siteInfoPopover?.show(snapshot: buildActiveSiteInfoSnapshot(), relativeTo: anchor)
    }

    private func clearCookiesAndSiteData(forHost host: String) {
        let dataStore = store.dataStore(for: store.activeSpace)
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        dataStore.fetchDataRecords(ofTypes: types) { [weak self] records in
            let matching = records.filter {
                SiteInfoSnapshot.matchesHost(recordDisplayName: $0.displayName, targetHost: host)
            }
            guard !matching.isEmpty else {
                Task { @MainActor in
                    guard let self else { return }
                    self.siteInfoPopover?.update(snapshot: self.buildActiveSiteInfoSnapshot())
                    self.siteInfoPopover?.setFeedback("No saved data found for \(host).")
                }
                return
            }
            dataStore.removeData(ofTypes: types, for: matching) { [weak self] in
                let count = matching.count
                Task { @MainActor in
                    guard let self else { return }
                    self.store.recordEvent(
                        actor: "privacy",
                        action: "clear_site_data",
                        target: host,
                        status: "ok",
                        detail: "Removed \(count) website data record(s)",
                        tokens: 0,
                        owasp: nil
                    )
                    self.siteInfoPopover?.update(snapshot: self.buildActiveSiteInfoSnapshot())
                    let noun = count == 1 ? "record" : "records"
                    self.siteInfoPopover?.setFeedback("Cleared \(count) data \(noun) for \(host).")
                }
            }
        }
    }

    @objc private func toggleSiteShield() {
        guard let tab = store.activeTab,
              !tab.urlString.hasPrefix("kestrel://"),
              let hostName = URL(string: tab.urlString)?.host,
              !hostName.isEmpty else { return }
        let enabled = store.toggleShieldForHost(hostName)
        hosts[tab.id]?.applyShieldRules(enabled: enabled, ruleLists: store.compiledRuleLists, version: store.compiledRuleListsVersion)
        hosts[tab.id]?.webView.reload()
        refreshAll()
    }

    @objc func toggleLockdown() {
        store.toggleLockdownOnActiveTab()
        if let tab = store.activeTab {
            if let removed = hosts.removeValue(forKey: tab.id) {
                removed.teardown()
            }
            if attachedConsoleTabID == tab.id {
                attachedConsoleTabID = nil
            }
            lastRenderedTabIDs = []
        }
        refreshAll()
    }

    @objc private func showMoreMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let isInternal = store.activeTab?.urlString.hasPrefix("kestrel://") ?? false
        let isLockdown = store.activeTab?.isLockdown ?? false

        let newTabItem = NSMenuItem(title: store.isPrivate ? "New Private Tab" : "New Tab", action: #selector(menuNewTab), keyEquivalent: "t")
        menu.addItem(newTabItem)
        let privateWinItem = NSMenuItem(title: "New Private Window", action: #selector(menuNewPrivateWindow), keyEquivalent: "n")
        privateWinItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(privateWinItem)

        let splitLabel: String = {
            switch store.splitLayout {
            case .single: return "Split View (Side-by-Side)"
            case .dual: return "Split View (4 Panes)"
            case .quad: return "Exit Split View"
            }
        }()
        menu.addItem(NSMenuItem(title: splitLabel, action: #selector(cycleSplitView), keyEquivalent: "d"))

        if !isInternal {
            menu.addItem(.separator())
            let readerItem = NSMenuItem(
                title: store.activeTab.flatMap({ readerOriginalURLByTab[$0.id] }) != nil ? "Exit Reader Mode" : "Reader Mode",
                action: #selector(toggleReaderMode),
                keyEquivalent: ""
            )
            menu.addItem(readerItem)
            menu.addItem(NSMenuItem(title: "Save to Reading List", action: #selector(saveActiveTabToReadingList), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Translate Page (On-Device)", action: #selector(translateActivePage), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Picture in Picture", action: #selector(togglePictureInPicture), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Edit Text on Page", action: #selector(toggleEditPageText), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Check Wayback Machine", action: #selector(openInWaybackMachine), keyEquivalent: ""))
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "Copy Page as Markdown", action: #selector(exportCopyMarkdown), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Save Screenshot (PNG)…", action: #selector(exportScreenshotPNG), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Export Page as PDF…", action: #selector(exportPDF), keyEquivalent: ""))
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "Hide Page Element…", action: #selector(toggleZapper), keyEquivalent: ""))
            menu.addItem(NSMenuItem(
                title: isLockdown ? "Resume JavaScript on This Tab" : "Pause JavaScript on This Tab",
                action: #selector(toggleLockdown),
                keyEquivalent: ""
            ))
        }
        menu.addItem(.separator())
        let floatItem = NSMenuItem(title: "Float on Top", action: #selector(toggleFloatOnTop), keyEquivalent: "")
        floatItem.state = isFloatingOnTop ? .on : .off
        menu.addItem(floatItem)
        let focusItem = NSMenuItem(title: "Focus Mode", action: #selector(toggleFocusMode), keyEquivalent: "")
        focusItem.state = isFocusMode ? .on : .off
        menu.addItem(focusItem)
        let compactItem = NSMenuItem(title: "Compact Mode", action: #selector(toggleCompactMode), keyEquivalent: "")
        compactItem.state = isCompactMode ? .on : .off
        menu.addItem(compactItem)
        menu.addItem(NSMenuItem(title: "Reading List…", action: #selector(showReadingListPopover), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Local PDF…", action: #selector(promptOpenLocalPDF), keyEquivalent: ""))

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: isDevToolsOpen ? "Close Developer Tools" : "Developer Tools", action: #selector(menuToggleDevTools), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Inspect Element…", action: #selector(menuToggleElementPicker), keyEquivalent: ""))
        if !isInternal {
            menu.addItem(NSMenuItem(title: "View Page Source", action: #selector(menuViewPageSource), keyEquivalent: ""))
        }
        menu.addItem(.separator())
        if !isInternal {
            let bmItem = NSMenuItem(
                title: store.bookmarksStore.isBookmarked(url: store.activeTab?.urlString ?? "") ? "Edit Bookmark…" : "Bookmark This Page…",
                action: #selector(menuToggleBookmark),
                keyEquivalent: ""
            )
            menu.addItem(bmItem)
        }
        menu.addItem(NSMenuItem(title: "Bookmarks", action: #selector(menuOpenBookmarks), keyEquivalent: ""))
        if !store.isPrivate {
            menu.addItem(NSMenuItem(title: "History", action: #selector(menuOpenHistory), keyEquivalent: ""))
        }
        menu.addItem(NSMenuItem(title: "Downloads", action: #selector(menuOpenDownloads), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Privacy & Shields", action: #selector(menuOpenShields), keyEquivalent: ""))
        if !store.isPrivate {
            menu.addItem(NSMenuItem(title: "Import Bookmarks…", action: #selector(menuOpenImport), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Automation & Agents", action: #selector(toggleAgentDrawer), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ","))
        }
        menu.items.forEach { $0.target = self }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func menuNewTab() { store.openTab(urlString: "kestrel://start"); focusAddressBar() }
    @objc private func menuNewPrivateWindow() { onNewPrivateWindow?() }
    @objc private func menuToggleBookmark() { toggleBookmarkOnActiveTab() }
    @objc private func menuOpenBookmarks() { openOrFocusDashboard(url: "kestrel://start#bookmarks") }
    @objc private func menuOpenHistory() { openOrFocusDashboard(url: "kestrel://start#history") }
    @objc private func menuOpenDownloads() { openOrFocusDashboard(url: "kestrel://start#downloads") }
    @objc private func menuOpenShields() { openOrFocusDashboard(url: "kestrel://start#shields") }
    @objc private func menuOpenImport() { openOrFocusDashboard(url: "kestrel://start#import") }
    @objc private func menuOpenSettings() { openOrFocusDashboard(url: "kestrel://start#profiles") }
    @objc private func menuToggleDevTools() { toggleDevTools() }
    @objc private func menuToggleElementPicker() { toggleElementPicker() }
    @objc private func menuViewPageSource() { viewActivePageSource() }

    @objc private func cycleSplitView() { store.cycleSplitLayout() }

    func windowDidBecomeKey(_ notification: Notification) {
        if !store.isPrivate && !store.forceEphemeralStores {
            extensionHost.attach(window: window)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        suggestionsController.dismiss()
    }

    func windowDidResize(_ notification: Notification) {
        suggestionsController.dismiss()
        guard !fullscreenState.isElementFullscreenActive else { return }
        guard isSidebarOpen, let winW = window?.contentView?.bounds.width else { return }
        let reserved: CGFloat = isDrawerOpen ? drawerWidthConstraint.constant : 0
        let maxW = SidebarResizePolicy.effectiveMaxWidth(windowWidth: winW, reservedTrailingWidth: reserved)
        if sidebarWidthConstraint.constant > maxW {
            sidebarWidthConstraint.constant = maxW
            sidebar.updateLayoutDensity(width: maxW)
        }
    }

    private func handleSidebarResizeDrag(proposedWidth: CGFloat) {
        let winW = window?.contentView?.bounds.width ?? 1320
        let reserved: CGFloat = isDrawerOpen ? drawerWidthConstraint.constant : 0
        switch SidebarResizePolicy.resolveDrag(
            proposedWidth: proposedWidth,
            windowWidth: winW,
            reservedTrailingWidth: reserved
        ) {
        case .collapsed:
            guard isSidebarOpen else { return }
            isSidebarOpen = false
            sidebarWidthConstraint.constant = 0
            leftStackLeadingConstraint.constant = Self.trafficLightSafeInset(sidebarOpen: false)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                window?.contentView?.layoutSubtreeIfNeeded()
            }
        case .expanded(let width):
            isSidebarOpen = true
            expandedSidebarWidth = width
            sidebarResizeHandle.isHidden = false
            sidebarWidthConstraint.constant = width
            leftStackLeadingConstraint.constant = Self.trafficLightSafeInset(sidebarOpen: true)
            sidebar.updateLayoutDensity(width: width)
        }
    }

    private func persistSidebarWidth() {
        sidebarResizeHandle.isHidden = !isSidebarOpen
        UserDefaults.standard.set(Double(expandedSidebarWidth), forKey: SidebarResizePolicy.persistenceKey)
    }

    func resetSidebarWidth() {
        isSidebarOpen = true
        expandedSidebarWidth = SidebarResizePolicy.defaultWidth
        sidebarResizeHandle.isHidden = false
        sidebarWidthConstraint.constant = expandedSidebarWidth
        leftStackLeadingConstraint.constant = Self.trafficLightSafeInset(sidebarOpen: true)
        sidebar.updateLayoutDensity(width: expandedSidebarWidth)
        persistSidebarWidth()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    @objc func toggleSidebar() {
        guard !fullscreenState.isElementFullscreenActive else { return }
        isSidebarOpen.toggle()
        if isSidebarOpen {
            let winW = window?.contentView?.bounds.width ?? 1320
            let reserved: CGFloat = isDrawerOpen ? drawerWidthConstraint.constant : 0
            let maxW = SidebarResizePolicy.effectiveMaxWidth(windowWidth: winW, reservedTrailingWidth: reserved)
            expandedSidebarWidth = max(SidebarResizePolicy.minWidth, min(maxW, expandedSidebarWidth))
            sidebar.updateLayoutDensity(width: expandedSidebarWidth)
        }
        sidebarResizeHandle.isHidden = !isSidebarOpen
        sidebarWidthConstraint.constant = isSidebarOpen ? expandedSidebarWidth : 0
        leftStackLeadingConstraint.constant = Self.toolbarLeadingInset(
            sidebarOpen: isSidebarOpen,
            isWindowFullScreen: fullscreenState.isWindowFullScreen
        )
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    @objc func toggleAgentDrawer() {
        guard !fullscreenState.isElementFullscreenActive else { return }
        isDrawerOpen.toggle()
        if isDrawerOpen { agentDrawer.isHidden = false }
        drawerWidthConstraint.constant = isDrawerOpen ? 316 : 0
        refreshAll()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            window?.contentView?.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isDrawerOpen else { return }
                self.agentDrawer.isHidden = true
            }
        })
    }

    func adjustZoom(delta: CGFloat) {
        guard let tab = store.activeTab,
              !tab.urlString.hasPrefix("kestrel://"),
              let wv = activeWebView() else { return }
        let rawNext = BrowserStore.clampedZoom(Double(wv.pageZoom + delta))
        let next = abs(rawNext - 1.0) < 0.01 ? 1.0 : rawNext
        wv.pageZoom = next
        let host = wv.url?.host ?? URL(string: tab.urlString)?.host
        store.setZoomLevel(next, forHost: host)
        omnibox.setZoomLevel(next, isInternal: false)
    }

    func resetZoom() {
        guard let tab = store.activeTab else { return }
        if let wv = activeWebView() {
            wv.pageZoom = 1.0
        }
        let isInternal = tab.urlString.hasPrefix("kestrel://")
        let host = activeWebView()?.url?.host ?? URL(string: tab.urlString)?.host
        if !isInternal {
            store.setZoomLevel(1.0, forHost: host)
        }
        omnibox.setZoomLevel(1.0, isInternal: isInternal)
    }

    func promptFindInPage() {
        findBar.isHidden = false
        findBar.focusInput()
    }

    private func resetFindState() {
        findQueryGeneration &+= 1
        findStepGeneration &+= 1
        findLastQuery = ""
        findLastCaseSensitive = false
        findLastTabID = nil
        findMatchIndex = 0
        findMatchTotal = 0
        findMatchFound = false
        findMatchCompleted = false
        findBar.updateStatus("")
    }

    private func handleFindQueryChanged(query: String, forward: Bool, caseSensitive: Bool) {
        guard !query.isEmpty else {
            resetFindState()
            return
        }
        guard let tabID = store.activeTabID, let wv = activeWebView() else { return }
        let isNewQuery = (query != findLastQuery) || (caseSensitive != findLastCaseSensitive) || (tabID != findLastTabID)
        if isNewQuery {
            findQueryGeneration &+= 1
            findLastQuery = query
            findLastCaseSensitive = caseSensitive
            findLastTabID = tabID
            findMatchIndex = 0
            findMatchTotal = 0
            findMatchFound = false
            findMatchCompleted = false

            let queryGen = findQueryGeneration
            let countJS = KestrelWebScripts.countFindMatchesJS(query: query, caseSensitive: caseSensitive)
            wv.evaluateJavaScript(countJS) { [weak self] val, _ in
                Task { @MainActor in
                    guard let self, queryGen == self.findQueryGeneration else { return }
                    let rawCount = (val as? Int) ?? ((val as? NSNumber)?.intValue ?? 0)
                    self.findMatchTotal = min(1000, max(0, rawCount))
                    if self.findMatchCompleted {
                        self.findBar.updateStatus(
                            FindBarView.formatMatchStatus(
                                found: self.findMatchFound,
                                current: self.findMatchIndex,
                                total: self.findMatchTotal
                            )
                        )
                    }
                }
            }
        }

        findStepGeneration &+= 1
        let stepGen = findStepGeneration
        let cfg = WKFindConfiguration()
        cfg.backwards = !forward
        cfg.caseSensitive = caseSensitive
        cfg.wraps = true
        wv.find(query, configuration: cfg) { [weak self] res in
            Task { @MainActor in
                guard let self, stepGen == self.findStepGeneration else { return }
                self.findMatchFound = res.matchFound
                self.findMatchCompleted = true
                if res.matchFound {
                    if isNewQuery {
                        self.findMatchIndex = 1
                    } else {
                        let effectiveTotal = self.findMatchTotal > 999 ? 999 : self.findMatchTotal
                        if effectiveTotal > 0 {
                            if forward {
                                self.findMatchIndex = (self.findMatchIndex % effectiveTotal) + 1
                            } else {
                                self.findMatchIndex = self.findMatchIndex <= 1 ? effectiveTotal : self.findMatchIndex - 1
                            }
                        } else {
                            self.findMatchIndex = 1
                        }
                    }
                } else {
                    self.findMatchIndex = 0
                }
                self.findBar.updateStatus(
                    FindBarView.formatMatchStatus(
                        found: self.findMatchFound,
                        current: self.findMatchIndex,
                        total: self.findMatchTotal
                    )
                )
            }
        }
    }

    @objc func printActivePage() {
        guard let wv = activeWebView(), let window else { return }
        let printInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo.shared
        printInfo.horizontalPagination = .fit
        printInfo.verticalPagination = .automatic
        printInfo.isHorizontallyCentered = true
        let printOp = wv.printOperation(with: printInfo)
        // CRITICAL macOS WebKit quirk: without setting view frame to webView.bounds
        // and running modally, printOp.run() yields blank pages.
        printOp.view?.frame = wv.bounds
        printOp.showsPrintPanel = true
        printOp.showsProgressPanel = true
        printOp.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    func focusAddressBar() {
        omnibox.focusAndSelectAll()
    }

    private func updateOmniboxSuggestions(query: String) {
        let ranked = OmniboxSuggestionRanker.build(
            query: query,
            tabs: store.tabs,
            activeTabID: store.activeTabID,
            bookmarks: store.bookmarksStore.items,
            history: store.isPrivate ? [] : store.historyStore.items,
            maxTotal: 8,
            searchEngine: store.searchEngine
        )
        suggestionsController.update(suggestions: ranked, anchorView: omnibox)
    }

    private func acceptOmniboxSuggestion(_ suggestion: OmniboxSuggestion) {
        suggestionsController.dismiss()
        if let tabID = suggestion.targetTabID,
           let targetTab = store.tabs.first(where: { $0.id == tabID }) {
            if store.activeSpaceID != targetTab.spaceID {
                store.switchSpace(id: targetTab.spaceID)
            }
            store.activeTabID = targetTab.id
            refreshAll()
            window?.makeFirstResponder(host(for: targetTab).webView)
            return
        }
        guard let tab = store.activeTab else { return }
        host(for: tab).load(urlString: suggestion.url)
        window?.makeFirstResponder(host(for: tab).webView)
    }

    func closeActiveTab() {
        if let id = store.activeTabID {
            store.closeTab(id: id)
        }
    }

    func tabDidUpdate(tabID: UUID) { if tabID == store.activeTabID { refreshAll() } }
    func tabProgressChanged(tabID: UUID, progress: Double) {
        if tabID == store.activeTabID {
            omnibox.setProgress(progress)
            updateLoadingIndicator(progress: progress)
            if let wv = hosts[tabID]?.webView {
                backBtn.isEnabled = wv.canGoBack
                fwdBtn.isEnabled = wv.canGoForward
            }
        }
    }
    func requestOpenNewTab(url: String) { store.openTab(urlString: url) }
    func requestOpenChildTab(url: String, parentID: UUID) {
        let parentTab = store.tabs.first(where: { $0.id == parentID })
        store.openTab(urlString: url, spaceID: parentTab?.spaceID, parentID: parentID, browserContextID: parentTab?.browserContextID)
    }
    func requestOpenBackgroundTab(url: String, parentID: UUID) {
        let parentTab = store.tabs.first(where: { $0.id == parentID })
        store.openTab(urlString: url, spaceID: parentTab?.spaceID, parentID: parentID, activate: false, browserContextID: parentTab?.browserContextID)
    }
    func requestCreatePopupWebView(configuration: WKWebViewConfiguration, url: String, parentID: UUID) -> WKWebView? {
        // Defer onChange until popupHost is registered so refreshAll() does not allocate and
        // load a throwaway TabWebViewHost for the same tab ID.
        let parentTab = store.tabs.first(where: { $0.id == parentID })
        let tab = store.openTab(urlString: url, spaceID: parentTab?.spaceID, parentID: parentID, notify: false, browserContextID: parentTab?.browserContextID)
        let space = store.spaces.first(where: { $0.id == tab.spaceID }) ?? store.activeSpace
        let popupHost = TabWebViewHost(
            tab: tab,
            space: space,
            store: store,
            existingConfig: configuration,
            webExtensionController: (!store.isPrivate && !store.forceEphemeralStores && tab.browserContextID == nil) ? extensionHost.sharedController : nil,
            actionHandler: self
        )
        hosts[tab.id] = popupHost
        refreshAll()
        return popupHost.webView
    }
    func selectTabAtIndex(_ idx: Int) { store.selectTabAtIndex(idx) }
    func requestPeek(url: URL) {
        let space = store.activeSpace
        let activeLockdown = store.activeTab?.isLockdown ?? false
        let ctrl = PeekOverlayController(url: url, dataStore: store.dataStore(for: space), ruleLists: store.compiledRuleLists, isLockdown: activeLockdown)
        ctrl.onOpenInTab = { [weak self] u in self?.store.openTab(urlString: u) }
        ctrl.onOpenInSplit = { [weak self] u in
            guard let self else { return }
            self.store.openTab(urlString: u)
            if self.store.splitLayout == .single {
                self.store.cycleSplitLayout()
            }
        }
        peekController?.close()
        peekController = ctrl
        ctrl.showCentered(over: window)
    }
    func requestLoadExtension(completion: @escaping @MainActor (String) -> Void) {
        guard !store.isPrivate else {
            completion("Switch to a normal window to install extensions.")
            return
        }
        extensionHost.promptAndLoadUnpacked(over: window, completion: completion)
    }
    func requestSetExtensionEnabled(path: String, enabled: Bool, completion: @escaping @MainActor (String, Bool) -> Void) {
        guard !store.isPrivate else {
            completion("Switch to a normal window to manage extensions.", false)
            return
        }
        extensionHost.setExtensionEnabled(enabled, path: path, completion: completion)
    }
    func requestRemoveExtension(path: String) -> (message: String, ok: Bool) {
        guard !store.isPrivate else {
            return ("Switch to a normal window to manage extensions.", false)
        }
        return extensionHost.removeExtension(path: path)
    }
    func pushExtensionsToInternalPages() {
        for host in hosts.values where host.webView.url?.absoluteString.hasPrefix("kestrel://") == true {
            host.pushExtensionsToInternalPage()
        }
    }
    func requestRunBatch(urls: [String], profile: String, completion: @escaping @MainActor ([String: Any]) -> Void) {
        agentEngine.runBatchWithVisualFallback(urls: urls, profile: profile, completion: completion)
    }
    func requestExportVault(plaintextJSON: String, completion: @escaping @MainActor (String, Bool) -> Void) {
        guard let window else {
            completion("No active window for save dialog.", false)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "kestrel-vault.json"
        panel.allowedContentTypes = [.json]
        panel.beginSheetModal(for: window) { response in
            Task { @MainActor in
                guard response == .OK, let dest = panel.url else {
                    completion("Vault export cancelled.", false)
                    return
                }
                do {
                    try plaintextJSON.write(to: dest, atomically: true, encoding: .utf8)
                    completion("AES-256-GCM vault saved to \(dest.lastPathComponent) (zero plaintext).", true)
                } catch {
                    completion("Vault export failed: \(error.localizedDescription)", false)
                }
            }
        }
    }
    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    func suggestNativeApp(appName: String, url: URL) {
        let alert = NSAlert()
        alert.messageText = "\(appName) uses Widevine DRM"
        alert.informativeText = "Apple WKWebView does not support Google Widevine VMP. Open \(url.host ?? "this site") in the native \(appName) app if playback stops."
        alert.addButton(withTitle: "Stay in Kestrel")
        alert.addButton(withTitle: "Open in \(appName)")
        if let window {
            alert.beginSheetModal(for: window) { resp in
                if resp == .alertSecondButtonReturn {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
    private static let mutedPasskeyHostsKey = "KestrelMutedPasskeyFallbackHosts"
    private var sessionMutedPasskeyHosts: Set<String> = []

    func suggestPasskeyFallback(url: URL, operation: String) {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return }
        if sessionMutedPasskeyHosts.contains(host) { return }
        if !store.isPrivate,
           let saved = UserDefaults.standard.stringArray(forKey: Self.mutedPasskeyHostsKey),
           saved.contains(host) {
            return
        }
        let verb = operation == "create" ? "create a passkey" : "sign in with a passkey"
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Passkeys aren’t available in this Kestrel build"
        alert.informativeText = "macOS restricts in-app WebAuthn prompts to \(verb) on \(host) unless Kestrel is signed with Apple’s approved web-browser passkey entitlement.\n\nChoose another sign-in method (such as your password), or open this page in your default browser to continue with a passkey."
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don’t show again for \(host)"
        alert.addButton(withTitle: "Stay in Kestrel")
        alert.addButton(withTitle: "Open in Default Browser")
        if let window {
            alert.beginSheetModal(for: window) { [weak self] resp in
                if alert.suppressionButton?.state == .on {
                    self?.sessionMutedPasskeyHosts.insert(host)
                    if self?.store.isPrivate == false {
                        var current = Set(UserDefaults.standard.stringArray(forKey: Self.mutedPasskeyHostsKey) ?? [])
                        current.insert(host)
                        UserDefaults.standard.set(Array(current).sorted(), forKey: Self.mutedPasskeyHostsKey)
                    }
                }
                if resp == .alertSecondButtonReturn {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
    func activeAgentCount() -> Int { agentEngine.activeTaskCount }
    func triggerKillSwitch() { agentEngine.killAll(); refreshAll() }

    // MARK: - Chrome/Brave-style Single-Window Element Fullscreen

    private func applyElementFullscreenChromeHidden(_ hidden: Bool, restore snapshot: ElementFullscreenSnapshot? = nil) {
        guard let root = window?.contentView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if hidden {
            window?.backgroundColor = .black
            root.layer?.backgroundColor = NSColor.black.cgColor
            webContainer.layer?.backgroundColor = NSColor.black.cgColor
            if let ownerID = fullscreenState.owningTabID, let wv = hosts[ownerID]?.webView {
                wv.underPageBackgroundColor = .black
                wv.layer?.backgroundColor = NSColor.black.cgColor
            }
            sidebar.isHidden = true
            sidebarResizeHandle.isHidden = true
            toolbar.isHidden = true
            topRule.isHidden = true
            findBar.isHidden = true
            agentDrawer.isHidden = true
            devToolsView?.isHidden = true

            webContainerTopConstraint.isActive = false
            webContainerLeadingConstraint.isActive = false
            webContainerTrailingConstraint.isActive = false
            webContainerBottomConstraint?.isActive = false
            NSLayoutConstraint.activate(fsEdgeConstraints)
        } else {
            NSLayoutConstraint.deactivate(fsEdgeConstraints)
            webContainerTopConstraint.isActive = true
            webContainerLeadingConstraint.isActive = true
            webContainerTrailingConstraint.isActive = true
            webContainerBottomConstraint?.isActive = true

            let sidebarOpen = snapshot?.wasSidebarOpen ?? isSidebarOpen
            let drawerOpen = snapshot?.wasDrawerOpen ?? isDrawerOpen
            let devToolsOpen = snapshot?.wasDevToolsOpen ?? isDevToolsOpen
            let findBarVisible = snapshot?.wasFindBarVisible ?? false

            sidebar.isHidden = false
            sidebarResizeHandle.isHidden = !sidebarOpen
            toolbar.isHidden = false
            topRule.isHidden = false
            findBar.isHidden = !findBarVisible
            agentDrawer.isHidden = !drawerOpen
            devToolsView?.isHidden = !devToolsOpen

            window?.backgroundColor = KestrelTheme.ground
            root.layer?.backgroundColor = KestrelTheme.ground.cgColor
            webContainer.layer?.backgroundColor = KestrelTheme.ground.cgColor
            toolbar.layer?.backgroundColor = KestrelTheme.ground.cgColor
            leftStackLeadingConstraint.constant = Self.toolbarLeadingInset(
                sidebarOpen: sidebarOpen,
                isWindowFullScreen: fullscreenState.isWindowFullScreen
            )
            if let tabID = snapshot?.tabID ?? store.activeTabID, let wv = hosts[tabID]?.webView {
                wv.underPageBackgroundColor = KestrelTheme.ground
                wv.layer?.backgroundColor = nil
            }
        }

        root.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    private func executeWindowFullScreenAction(_ action: WindowFullScreenAction) {
        guard let window else { return }
        switch action {
        case .none:
            break
        case .enter:
            if !window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            }
        case .exit:
            if window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            }
        }
    }

    func requestEnterElementFullscreen(tabID: UUID) -> Bool {
        guard let window, store.activeTabID == tabID else { return false }
        let currentlyWindowFS = window.styleMask.contains(.fullScreen)
        fullscreenState.syncWindowFullScreen(currentlyWindowFS)

        let snapshot = ElementFullscreenSnapshot(
            tabID: tabID,
            wasWindowFullScreen: currentlyWindowFS,
            wasSidebarOpen: isSidebarOpen,
            wasDrawerOpen: isDrawerOpen,
            wasDevToolsOpen: isDevToolsOpen,
            wasFindBarVisible: !findBar.isHidden
        )
        let result = fullscreenState.beginElementFullscreen(snapshot)
        guard result.accepted else { return false }

        applyElementFullscreenChromeHidden(true)
        renderActiveWebViews()
        executeWindowFullScreenAction(result.windowAction)
        hosts[tabID]?.notifyFullscreenResizeInJS()
        return true
    }

    func requestExitElementFullscreen(tabID: UUID) {
        let result = fullscreenState.requestExitElementFullscreen(for: tabID)
        guard let snap = result.snapshot else {
            hosts[tabID]?.exitElementFullscreenInJS()
            return
        }
        if result.shouldApplyDOMAndChromeNow {
            applyElementFullscreenChromeHidden(false, restore: snap)
            renderActiveWebViews()
            hosts[snap.tabID]?.exitElementFullscreenInJS()
        } else {
            executeWindowFullScreenAction(result.windowAction)
        }
    }

    func tabDidCommitMainFrameNavigation(tabID: UUID) {
        agentEngine.clearCDPQueuedFiles(for: tabID)
        if fullscreenState.owningTabID == tabID {
            requestExitElementFullscreen(tabID: tabID)
        }
        hosts[tabID]?.resetActiveMediaFrames()
        store.setTabMediaState(id: tabID, isPlaying: false)
    }

    func tabNativeFullscreenStateChanged(tabID: UUID, state: WKWebView.FullscreenState) {
        guard tabID == store.activeTabID, let wv = hosts[tabID]?.webView else { return }
        switch state {
        case .enteringFullscreen, .inFullscreen:
            wv.underPageBackgroundColor = .black
            webContainer.layer?.backgroundColor = NSColor.black.cgColor
        case .exitingFullscreen, .notInFullscreen:
            if !fullscreenState.isElementFullscreenActive {
                wv.underPageBackgroundColor = KestrelTheme.ground
                webContainer.layer?.backgroundColor = KestrelTheme.ground.cgColor
            }
        @unknown default:
            break
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        fullscreenState.windowWillEnterFullScreen()
        leftStackLeadingConstraint.constant = Self.toolbarLeadingInset(
            sidebarOpen: isSidebarOpen,
            isWindowFullScreen: true
        )
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        let action = fullscreenState.windowDidEnterFullScreen()
        if let ownerID = fullscreenState.owningTabID {
            hosts[ownerID]?.notifyFullscreenResizeInJS()
        }
        executeWindowFullScreenAction(action)
    }

    func interceptCDPDialog(
        tabID: UUID,
        type: String,
        message: String,
        defaultPrompt: String?,
        url: String,
        completion: @escaping @MainActor @Sendable (Bool, String?) -> Void
    ) -> Bool {
        agentEngine.interceptCDPDialog(
            tabID: tabID,
            type: type,
            message: message,
            defaultPrompt: defaultPrompt,
            url: url,
            completion: completion
        )
    }

    func consumeCDPQueuedFiles(tabID: UUID) -> [URL]? {
        agentEngine.consumeCDPQueuedFiles(tabID: tabID)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        fullscreenState.windowWillExitFullScreen()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        let result = fullscreenState.windowDidExitFullScreen()
        if let snap = result.restoreSnapshot {
            applyElementFullscreenChromeHidden(false, restore: snap)
            renderActiveWebViews()
            if result.shouldNotifyJSExit {
                hosts[snap.tabID]?.exitElementFullscreenInJS()
            }
        } else {
            leftStackLeadingConstraint.constant = Self.toolbarLeadingInset(
                sidebarOpen: isSidebarOpen,
                isWindowFullScreen: false
            )
            if result.shouldNotifyJSExit, let activeID = store.activeTabID {
                hosts[activeID]?.exitElementFullscreenInJS()
            }
        }
        executeWindowFullScreenAction(result.windowAction)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        let result = fullscreenState.windowDidFailToEnterFullScreen()
        if let snap = result.restoreSnapshot {
            applyElementFullscreenChromeHidden(false, restore: snap)
            renderActiveWebViews()
            if result.shouldNotifyJSExit {
                hosts[snap.tabID]?.exitElementFullscreenInJS()
            }
        }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        let result = fullscreenState.windowDidFailToExitFullScreen()
        if let snap = result.restoreSnapshot {
            applyElementFullscreenChromeHidden(false, restore: snap)
            renderActiveWebViews()
            if result.shouldNotifyJSExit {
                hosts[snap.tabID]?.exitElementFullscreenInJS()
            }
        }
    }
}
