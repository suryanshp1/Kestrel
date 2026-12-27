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

    let store: BrowserStore
    private let agentEngine: AgentEngine
    var onWindowClosed: ((MainWindowController) -> Void)?
    var onNewPrivateWindow: (() -> Void)?
    private let extensionHost = ExtensionHost()
    private let sidebar: SidebarView
    private let sidebarResizeHandle = SidebarResizeHandleView()
    private let agentDrawer: AgentDrawerView
    private let toolbar = NSView()
    private var sidebarWidthConstraint: NSLayoutConstraint!
    private var leftStackLeadingConstraint: NSLayoutConstraint!
    private var drawerWidthConstraint: NSLayoutConstraint!
    private var expandedSidebarWidth: CGFloat = SidebarResizePolicy.clampPersistedWidth(
        UserDefaults.standard.double(forKey: SidebarResizePolicy.persistenceKey)
    )
    private var isSidebarOpen = true
    private var isDrawerOpen = false

    private let omnibox = OmniboxView()
    private let findBar = FindBarView()
    private let webContainer = NSView()
    private let backBtn = HoverPillButton()
    private let fwdBtn = HoverPillButton()
    private let reloadBtn = HoverPillButton()
    private let moreBtn = HoverPillButton()
    private let drawerBtn = NSButton()
    private var isActivePageLoading = false
    private var devToolsView: DevToolsView?
    private var devToolsHeightConstraint: NSLayoutConstraint?
    private var webContainerBottomConstraint: NSLayoutConstraint?
    private var isDevToolsOpen = false
    private var devToolsHeight: CGFloat = 272
    private var attachedConsoleTabID: UUID?
    private var sourceWindow: NSWindow?
    private var hosts: [UUID: TabWebViewHost] = [:]
    private var lastRenderedLayout: SplitLayout?
    private var lastRenderedTabIDs: [UUID] = []
    private var palette: CommandPaletteController?
    private var peekController: PeekOverlayController?
    private var appearanceObservation: NSKeyValueObservation?

    init(store: BrowserStore, agentEngine: AgentEngine) {
        self.store = store
        self.agentEngine = agentEngine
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
        if store.isPrivate {
            win.cascadeTopLeft(from: NSPoint(x: 120, y: 860))
        } else {
            win.center()
        }

        super.init(window: win)
        win.delegate = self
        buildLayout()
        wireCallbacks()
        appearanceObservation = win.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.refreshAppearance() }
        }
        refreshAll()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func windowWillClose(_ notification: Notification) {
        if store.isPrivate {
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
        window?.backgroundColor = KestrelTheme.ground
        window?.contentView?.layer?.backgroundColor = KestrelTheme.ground.cgColor
        toolbar.layer?.backgroundColor = KestrelTheme.ground.cgColor
    }

    private func buildLayout() {
        guard let root = window?.contentView else { return }
        root.wantsLayer = true
        root.layer?.backgroundColor = KestrelTheme.ground.cgColor

        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = KestrelTheme.ground.cgColor
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        let topRule = NSBox()
        topRule.boxType = .separator
        topRule.translatesAutoresizingMaskIntoConstraints = false

        let sidebarBtn = makeIconButton(symbol: "sidebar.left", tip: "Toggle Sidebar (⌘⇧S)", action: #selector(toggleSidebar))
        configureIconButton(backBtn, symbol: "chevron.left", tip: "Back (⌘[)", action: #selector(goBack))
        configureIconButton(fwdBtn, symbol: "chevron.right", tip: "Forward (⌘])", action: #selector(goForward))
        configureIconButton(reloadBtn, symbol: "arrow.clockwise", tip: "Reload (⌘R)", action: #selector(reloadOrStop))

        omnibox.translatesAutoresizingMaskIntoConstraints = false
        omnibox.onSubmit = { [weak self] val in
            guard let self, let tab = self.store.activeTab else { return }
            self.host(for: tab).load(urlString: val)
            self.window?.makeFirstResponder(self.host(for: tab).webView)
        }
        omnibox.onCancel = { [weak self] in
            guard let self, let tab = self.store.activeTab else { return }
            self.window?.makeFirstResponder(self.host(for: tab).webView)
        }
        omnibox.onShieldClicked = { [weak self] in self?.toggleSiteShield() }
        omnibox.onExportClicked = { [weak self] anchor in self?.showExportMenu(relativeTo: anchor) }

        drawerBtn.title = "Stop agents"
        drawerBtn.bezelStyle = .rounded
        drawerBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        drawerBtn.toolTip = "Show running agent tasks (⌘⇧A)"
        drawerBtn.target = self
        drawerBtn.action = #selector(toggleAgentDrawer)
        drawerBtn.isHidden = true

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

        let rightStack = NSStackView(views: [drawerBtn, moreBtn])
        rightStack.spacing = 6
        rightStack.alignment = .centerY
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        toolbar.addSubview(leftStack)
        toolbar.addSubview(omnibox)
        toolbar.addSubview(rightStack)

        sidebar.translatesAutoresizingMaskIntoConstraints = false
        webContainer.translatesAutoresizingMaskIntoConstraints = false
        agentDrawer.translatesAutoresizingMaskIntoConstraints = false
        agentDrawer.isHidden = true
        findBar.isHidden = true
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.onQueryChanged = { [weak self] query, forward, caseSens in
            guard let self, let wv = self.activeWebView() else { return }
            let cfg = WKFindConfiguration()
            cfg.backwards = !forward
            cfg.caseSensitive = caseSens
            cfg.wraps = true
            wv.find(query, configuration: cfg) { res in
                self.findBar.updateStatus(res.matchFound ? "Match" : "No match")
            }
        }
        findBar.onDismiss = { [weak self] in
            guard let self else { return }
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
        let webBottom = webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        webContainerBottomConstraint = webBottom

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
            toolbar.heightAnchor.constraint(equalToConstant: 46),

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

            webContainer.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            webContainer.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: agentDrawer.leadingAnchor),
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
        sidebar.onNewTab = { [weak self] in
            self?.store.openTab(urlString: "kestrel://start")
            self?.focusAddressBar()
        }
        sidebar.onNewSpace = { [weak self] in self?.promptNewSpace() }
        sidebar.onEditSpace = { [weak self] sp in self?.requestEditSpaceIdentity(space: sp) }
        sidebar.onSwitchSpace = { [weak self] sid in self?.store.switchSpace(id: sid) }
        sidebar.onOpenDashboard = { [weak self] url in self?.openOrFocusDashboard(url: url) }
        agentDrawer.onKillAll = { [weak self] in self?.triggerKillSwitch() }
        agentDrawer.onExportAudit = { [weak self] in self?.exportAuditLog() }
        agentDrawer.onVerifyAudit = { [weak self] in self?.verifyAuditChain() }
    }

    private func handleStoreDirty(_ flags: StoreDirtyFlags) {
        if flags.contains(.tabs) || flags.contains(.space) {
            refreshAll()
            return
        }
        if flags.contains(.shield) || flags.contains(.agents) {
            updateToolbarBadges()
        }
        if isDrawerOpen && (flags.contains(.agents) || flags.contains(.logs) || flags.contains(.handoff)) {
            agentDrawer.reload()
        }
        if isDevToolsOpen && flags.contains(.logs), let tab = store.activeTab {
            let scopedLogs = store.consoleLog.filter { $0.tabID == nil || $0.tabID == tab.id }
            devToolsView?.updateConsoleLogs(scopedLogs)
        }
    }

    private func updateToolbarBadges() {
        if let tab = store.activeTab {
            let isInternal = tab.urlString.hasPrefix("kestrel://")
            let hostName = URL(string: tab.urlString)?.host
            let enabled = store.isShieldEnabled(for: hostName)
            omnibox.setShieldState(enabled: enabled, blockedCount: store.latestShieldStats.blocked_requests, isInternal: isInternal)
        }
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
                if let scrollY, let idx = self?.store.tabs.firstIndex(where: { $0.id == tabID }) {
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

    private func host(for tab: BrowserTabModel) -> TabWebViewHost {
        if let existing = hosts[tab.id] { return existing }
        let space = store.spaces.first(where: { $0.id == tab.spaceID }) ?? store.activeSpace
        let created = TabWebViewHost(
            tab: tab,
            space: space,
            store: store,
            webExtensionController: extensionHost.sharedController,
            actionHandler: self
        )
        hosts[tab.id] = created
        created.load(urlString: tab.urlString)
        return created
    }

    func refreshAll() {
        sidebar.reload()
        if isDrawerOpen {
            agentDrawer.reload()
        }
        renderActiveWebViews()
        syncDevToolsForActiveTab()

        if let tab = store.activeTab {
            let isInternal = tab.urlString.hasPrefix("kestrel://")
            if !omnibox.isFocused {
                omnibox.setURL(tab.urlString, isInternal: isInternal)
            }
            moreBtn.contentTintColor = tab.isLockdown ? KestrelTheme.danger : KestrelTheme.inkMuted
            syncNavigationControls(for: hosts[tab.id]?.webView)
        } else {
            backBtn.isEnabled = false
            fwdBtn.isEnabled = false
            updateLoadingIndicator(progress: 0)
        }
        updateToolbarBadges()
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

        if store.splitLayout == .quad && store.splitTabIDs.count >= 4 {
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
        if desiredLayout == lastRenderedLayout && desiredIDs == lastRenderedTabIDs {
            return desiredLayout
        }
        lastRenderedLayout = desiredLayout
        lastRenderedTabIDs = desiredIDs

        webContainer.subviews.forEach { $0.removeFromSuperview() }

        let tabModels = desiredIDs.compactMap { id in store.tabs.first(where: { $0.id == id }) }
        let views = tabModels.map { tab -> NSView in
            let wv = host(for: tab).webView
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
        if let tab = store.activeTab {
            if force { hosts[tab.id]?.webView.reloadFromOrigin() }
            else { hosts[tab.id]?.webView.reload() }
        }
    }
    @objc private func goBack() { navigateBack() }
    @objc private func goForward() { navigateForward() }
    @objc private func reloadOrStop() {
        guard let tab = store.activeTab, let wv = hosts[tab.id]?.webView else { return }
        if isActivePageLoading {
            wv.stopLoading()
            updateLoadingIndicator(progress: 1.0)
        } else {
            wv.reload()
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
    @objc private func toggleZapper() { if let tab = store.activeTab { hosts[tab.id]?.webView.evaluateJavaScript(KestrelWebScripts.elementZapperJS) } }

    @objc private func toggleSiteShield() {
        guard let tab = store.activeTab,
              !tab.urlString.hasPrefix("kestrel://"),
              let hostName = URL(string: tab.urlString)?.host,
              !hostName.isEmpty else { return }
        let enabled = store.toggleShieldForHost(hostName)
        hosts[tab.id]?.applyShieldRules(enabled: enabled, ruleLists: store.compiledRuleLists)
        hosts[tab.id]?.webView.reload()
        refreshAll()
    }

    @objc private func toggleLockdown() {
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
        menu.addItem(NSMenuItem(title: isDevToolsOpen ? "Close Developer Tools" : "Developer Tools", action: #selector(menuToggleDevTools), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Inspect Element…", action: #selector(menuToggleElementPicker), keyEquivalent: ""))
        if !isInternal {
            menu.addItem(NSMenuItem(title: "View Page Source", action: #selector(menuViewPageSource), keyEquivalent: ""))
        }
        menu.addItem(.separator())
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
    @objc private func menuOpenShields() { openOrFocusDashboard(url: "kestrel://start#shields") }
    @objc private func menuOpenImport() { openOrFocusDashboard(url: "kestrel://start#import") }
    @objc private func menuOpenSettings() { openOrFocusDashboard(url: "kestrel://start#profiles") }
    @objc private func menuToggleDevTools() { toggleDevTools() }
    @objc private func menuToggleElementPicker() { toggleElementPicker() }
    @objc private func menuViewPageSource() { viewActivePageSource() }

    @objc private func cycleSplitView() { store.cycleSplitLayout() }

    func windowDidResize(_ notification: Notification) {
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
        leftStackLeadingConstraint.constant = Self.trafficLightSafeInset(sidebarOpen: isSidebarOpen)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    @objc func toggleAgentDrawer() {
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
        guard let wv = activeWebView() else { return }
        wv.pageZoom = min(3.0, max(0.5, wv.pageZoom + delta))
    }

    func resetZoom() {
        activeWebView()?.pageZoom = 1.0
    }

    func promptFindInPage() {
        findBar.isHidden = false
        findBar.focusInput()
    }

    private func showExportMenu(relativeTo view: NSView) {
        let menu = NSMenu()
        let items: [(String, Selector)] = [
            ("Copy Page as Markdown", #selector(exportCopyMarkdown)),
            ("Copy All Links (JSON)", #selector(exportCopyLinks)),
            ("Save Screenshot (PNG)…", #selector(exportScreenshotPNG)),
            ("Export Page as PDF…", #selector(exportPDF)),
        ]
        for (title, sel) in items {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    @objc private func exportCopyMarkdown() {
        guard let wv = activeWebView() else { return }
        Task { @MainActor in
            let md = (try? await wv.evaluateJavaScript(KestrelWebScripts.extractMarkdownJS)) as? String ?? ""
            copyToPasteboard(md)
            store.recordEvent(actor: "export", action: "copy_markdown", target: store.activeTab?.urlString ?? "", status: "ok", detail: "Copied \(md.count) chars of structured Markdown", tokens: max(1, md.count / 4), owasp: nil)
        }
    }

    @objc private func exportCopyLinks() {
        guard let wv = activeWebView() else { return }
        Task { @MainActor in
            let json = (try? await wv.evaluateJavaScript(KestrelWebScripts.extractLinksJS)) as? String ?? "[]"
            copyToPasteboard(json)
            store.recordEvent(actor: "export", action: "copy_links", target: store.activeTab?.urlString ?? "", status: "ok", detail: "Copied extracted links JSON", tokens: 0, owasp: nil)
        }
    }

    @objc private func exportScreenshotPNG() {
        guard let wv = activeWebView(), let window else { return }
        wv.takeSnapshot(with: nil) { [weak self] img, _ in
            guard let img, let tiff = img.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "kestrel-capture.png"
            panel.beginSheetModal(for: window) { resp in
                guard resp == .OK, let dest = panel.url else { return }
                try? png.write(to: dest)
                Task { @MainActor in
                    self?.store.recordEvent(actor: "export", action: "save_png", target: dest.lastPathComponent, status: "ok", detail: "Saved \(png.count) B screenshot", tokens: 0, owasp: nil)
                }
            }
        }
    }

    @objc private func exportPDF() {
        guard let wv = activeWebView(), let window else { return }
        wv.createPDF { [weak self] result in
            guard case .success(let data) = result else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "kestrel-page.pdf"
            panel.beginSheetModal(for: window) { resp in
                guard resp == .OK, let dest = panel.url else { return }
                try? data.write(to: dest)
                Task { @MainActor in
                    self?.store.recordEvent(actor: "export", action: "save_pdf", target: dest.lastPathComponent, status: "ok", detail: "Saved \(data.count) B PDF", tokens: 0, owasp: nil)
                }
            }
        }
    }

    func openOrFocusDashboard(url: String) {
        if let existing = store.tabsInActiveSpace.first(where: { $0.urlString == url }) {
            store.activeTabID = existing.id
            refreshAll()
            return
        }
        store.openTab(urlString: url)
    }

    private func promptNewSpace() {
        IdentityEditorPresenter.present(existing: nil, over: window) { [weak self] res in
            guard let res else { return }
            self?.store.createSpace(
                name: res.name, ephemeral: res.isEphemeral, policy: res.policy,
                proxyTemplate: res.proxyTemplate, userAgentOverride: res.userAgentOverride,
                timezone: res.timezone, allowPrivateNetwork: res.allowPrivateNetwork
            )
        }
    }

    func requestEditSpaceIdentity(space: SpaceModel) {
        IdentityEditorPresenter.present(existing: space, over: window) { [weak self] res in
            guard let res else { return }
            self?.store.updateSpaceIdentity(
                id: space.id, name: res.name, policy: res.policy,
                proxyTemplate: res.proxyTemplate, userAgentOverride: res.userAgentOverride,
                timezone: res.timezone, allowPrivateNetwork: res.allowPrivateNetwork
            )
        }
    }

    func extensionCatalogPayload() -> [[String: Any]] {
        extensionHost.extensions.map { ext in
            [
                "name": ext.name,
                "mv": ext.manifestVersion,
                "status": ext.compatible ? (ext.isEnabled ? "Loaded" : "Verified") : "Unsupported",
                "detail": ext.warnings.isEmpty ? "WKWebExtension compatible on macOS 15.4+." : ext.warnings.joined(separator: " ")
            ]
        }
    }

    @objc func showCommandPalette() {
        let items: [CommandPaletteController.ActionItem] = [
            .init(title: "New tab", subtitle: "Open clean start page", shortcut: "⌘T", category: "Tab", symbolName: "plus.square", run: { [weak self] in self?.store.openTab(); self?.focusAddressBar() }),
            .init(title: "Guided Tour", subtitle: "Quick walkthrough of Shields, Profiles & shortcuts", shortcut: "", category: "Help", symbolName: "sparkles", run: { [weak self] in self?.presentGuidedTourIfNeeded(force: true) }),
            .init(title: "New Private Window", subtitle: "Incognito browsing — nothing saved to disk", shortcut: "⌘⇧N", category: "Privacy", symbolName: "eye.slash", run: { [weak self] in self?.onNewPrivateWindow?() }),
            .init(title: "New Profile", subtitle: "Separate cookies, proxy & safety rules (Space Identity)", shortcut: "", category: "Profile", symbolName: "person.crop.circle.badge.plus", run: { [weak self] in self?.promptNewSpace() }),
            .init(title: "Focus address bar", subtitle: "Search or enter website", shortcut: "⌘L", category: "Nav", symbolName: "link", run: { [weak self] in self?.focusAddressBar() }),
            .init(title: "Find in page", subtitle: "Inline search", shortcut: "⌘F", category: "Page", symbolName: "magnifyingglass", run: { [weak self] in self?.promptFindInPage() }),
            .init(title: "Copy Page as Markdown", subtitle: "Structured DOM-to-Markdown", shortcut: "", category: "Export", symbolName: "doc.text", run: { [weak self] in self?.exportCopyMarkdown() }),
            .init(title: "Export Page as PDF", subtitle: "Vector PDF via WKWebView", shortcut: "", category: "Export", symbolName: "doc.richtext", run: { [weak self] in self?.exportPDF() }),
            .init(title: "Save Screenshot (PNG)", subtitle: "Capture current viewport", shortcut: "", category: "Export", symbolName: "camera", run: { [weak self] in self?.exportScreenshotPNG() }),
            .init(title: "Toggle sidebar", subtitle: "Show or hide vertical tab bar", shortcut: "⌘⇧S", category: "View", symbolName: "sidebar.left", run: { [weak self] in self?.toggleSidebar() }),
            .init(title: "Reset sidebar width", subtitle: "Restore default \(Int(SidebarResizePolicy.defaultWidth))pt rail width", shortcut: "", category: "View", symbolName: "arrow.left.and.right", run: { [weak self] in self?.resetSidebarWidth() }),
            .init(title: "Privacy & Shields", subtitle: "Filter lists, exceptions & adblock", shortcut: "", category: "Shield", symbolName: "shield.lefthalf.filled", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#shields") }),
            .init(title: "Profiles & Settings", subtitle: "Manage Profiles & memory saving (Spaces)", shortcut: "", category: "Settings", symbolName: "gearshape", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#profiles") }),
            .init(title: "Automation & Safety", subtitle: "Agents, CaMeL, MCP, AI & encrypted backup", shortcut: "", category: "Automation", symbolName: "slider.horizontal.3", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#automation") }),
            .init(title: "Open WebMCP Demo", subtitle: "Test registerTool & live invoke", shortcut: "", category: "Developer", symbolName: "wrench.and.screwdriver", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://webmcp-demo") }),
            .init(title: "Extensions", subtitle: "Audit & load WKWebExtension", shortcut: "", category: "Ext", symbolName: "puzzlepiece.extension", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#extensions") }),
            .init(title: "Import bookmarks", subtitle: "Offline Arc, Chrome, Brave, Safari & Zen", shortcut: "", category: "Import", symbolName: "tray.and.arrow.down", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#import") }),
            .init(title: "Split view (1 / 2 / 4 panes)", subtitle: "Resizable side-by-side tabs", shortcut: "⌘D", category: "View", symbolName: "square.split.2x1", run: { [weak self] in self?.store.cycleSplitLayout() }),
            .init(title: "Hide page element", subtitle: "Element Zapper — click to hide and save rule", shortcut: "", category: "Shield", symbolName: "wand.and.rays", run: { [weak self] in self?.toggleZapper() }),
            .init(title: "Pause idle tabs", subtitle: "Reclaim memory from unused tabs", shortcut: "", category: "Perf", symbolName: "moon.zzz", run: { [weak self] in self?.store.hibernateIdleTabs(olderThan: 0) }),
            .init(title: "Toggle Agent Activity Drawer", subtitle: "Live preview, Network & Workers", shortcut: "⌘⇧A", category: "Automation", symbolName: "sidebar.right", run: { [weak self] in self?.toggleAgentDrawer() }),
            .init(title: "Toggle Developer Tools", subtitle: "Elements, Console, Network & Storage", shortcut: "⌘⌥I", category: "Developer", symbolName: "hammer", run: { [weak self] in self?.toggleDevTools() }),
            .init(title: "Inspect Element", subtitle: "Pick any element to inspect box model & styles", shortcut: "⌘⌥C", category: "Developer", symbolName: "scope", run: { [weak self] in self?.toggleElementPicker() }),
            .init(title: "JavaScript Console", subtitle: "Live logs & REPL evaluator", shortcut: "⌘⌥J", category: "Developer", symbolName: "terminal", run: { [weak self] in self?.openDevTools(tab: .console) }),
            .init(title: "View Page Source", subtitle: "Read raw HTML source (lightweight viewer)", shortcut: "⌘⌥U", category: "Developer", symbolName: "chevron.left.forwardslash.chevron.right", run: { [weak self] in self?.viewActivePageSource() }),
            .init(title: "Pause JavaScript on this tab", subtitle: "Strict Lockdown Mode (disable JS & JIT)", shortcut: "", category: "Security", symbolName: "lock.shield", run: { [weak self] in self?.toggleLockdown() }),
            .init(title: "Stop all agents", subtitle: "Global Kill Switch", shortcut: "⌘⇧⎋", category: "Security", symbolName: "stop.circle", run: { [weak self] in self?.triggerKillSwitch() }),
        ]
        var allItems = items
        for sp in store.spaces {
            allItems.append(.init(title: "Switch to \(sp.name)", subtitle: "Profile (\(sp.policy.displayName))", shortcut: "", category: "Profile", symbolName: "person.crop.circle", run: { [weak self] in self?.store.switchSpace(id: sp.id) }))
        }
        for tab in store.tabs {
            allItems.append(.init(title: tab.title, subtitle: tab.urlString, shortcut: "", category: "Tab", symbolName: "globe", run: { [weak self] in
                self?.store.activeSpaceID = tab.spaceID
                self?.store.activeTabID = tab.id
                self?.refreshAll()
            }))
        }
        palette = CommandPaletteController(items: allItems) { [weak self] query in
            self?.store.openTab(urlString: query)
        }
        palette?.showCentered(over: window)
    }

    func presentGuidedTourIfNeeded(force: Bool = false) {
        if !force {
            guard store.shouldShowOnboardingOnLaunch else { return }
        }
        guard !GuidedTourSheetPresenter.isPresented else { return }
        if !store.isPrivate {
            store.ensureEmptyActiveTab()
            refreshAll()
        }
        GuidedTourSheetPresenter.present(over: window) { [weak self] _ in
            guard let self else { return }
            self.store.markOnboardingCompleted()
            if !self.store.isPrivate {
                self.store.ensureEmptyActiveTab()
            }
            self.refreshAll()
            self.focusAddressBar()
        }
    }

    func focusAddressBar() {
        omnibox.focusAndSelectAll()
    }

    func closeActiveTab() {
        if let id = store.activeTabID {
            store.closeTab(id: id)
        }
    }

    private func verifyAuditChain() {
        let v = KestrelCoreBridge.auditVerify()
        store.recordEvent(
            actor: "audit", action: "verify_chain", target: "\(v.entry_count) entries",
            status: v.valid ? "ok" : "blocked",
            detail: v.valid ? "SHA-256 chain valid" : "Chain broken at \(v.broken_at_id ?? "unknown")",
            tokens: 0, owasp: "ASI10"
        )
    }

    private func exportAuditLog() {
        guard let window else { return }
        let src = URL(fileURLWithPath: KestrelCoreBridge.auditLogPath())
        guard FileManager.default.fileExists(atPath: src.path) else {
            let alert = NSAlert()
            alert.messageText = "No audit log found"
            alert.informativeText = "No session audit entries have been written yet."
            alert.beginSheetModal(for: window)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "kestrel-audit.jsonl"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let dest = panel.url else { return }
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: src, to: dest)
                Task { @MainActor in
                    self?.store.recordEvent(actor: "audit", action: "export_log", target: dest.lastPathComponent, status: "ok", detail: "Exported audit JSONL", tokens: 0, owasp: nil)
                }
            } catch {
                Task { @MainActor in
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Export failed"
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: window)
                }
            }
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
    func requestOpenChildTab(url: String, parentID: UUID) { store.openTab(urlString: url, parentID: parentID) }
    func requestCreatePopupWebView(configuration: WKWebViewConfiguration, url: String, parentID: UUID) -> WKWebView? {
        let tab = store.openTab(urlString: url, parentID: parentID)
        let space = store.spaces.first(where: { $0.id == tab.spaceID }) ?? store.activeSpace
        let popupHost = TabWebViewHost(
            tab: tab,
            space: space,
            store: store,
            existingConfig: configuration,
            webExtensionController: extensionHost.sharedController,
            actionHandler: self
        )
        hosts[tab.id] = popupHost
        refreshAll()
        return popupHost.webView
    }
    func selectTabAtIndex(_ idx: Int) { store.selectTabAtIndex(idx) }
    func requestPeek(url: URL) {
        let space = store.activeSpace
        let ctrl = PeekOverlayController(url: url, dataStore: store.dataStore(for: space), ruleLists: store.compiledRuleLists)
        ctrl.onOpenInTab = { [weak self] u in self?.store.openTab(urlString: u) }
        ctrl.onOpenInSplit = { [weak self] u in
            guard let self else { return }
            self.store.openTab(urlString: u)
            if self.store.splitLayout == .single {
                self.store.cycleSplitLayout()
            }
        }
        peekController = ctrl
        ctrl.showCentered(over: window)
    }
    func requestLoadExtension(completion: @escaping @MainActor (String) -> Void) {
        extensionHost.promptAndLoadUnpacked(over: window, completion: completion)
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
    func activeAgentCount() -> Int { agentEngine.activeTaskCount }
    func triggerKillSwitch() { agentEngine.killAll(); refreshAll() }

    // MARK: - Lightweight Native DevTools (Lazy, zero-cost when closed)

    private func ensureDevToolsView() -> DevToolsView {
        if let existing = devToolsView { return existing }
        guard let root = window?.contentView else {
            return DevToolsView()
        }
        let dt = DevToolsView()
        dt.translatesAutoresizingMaskIntoConstraints = false
        dt.isHidden = true
        root.addSubview(dt)

        webContainerBottomConstraint?.isActive = false
        let newWebBottom = webContainer.bottomAnchor.constraint(equalTo: dt.topAnchor)
        webContainerBottomConstraint = newWebBottom
        let hConstraint = dt.heightAnchor.constraint(equalToConstant: 0)
        devToolsHeightConstraint = hConstraint

        NSLayoutConstraint.activate([
            newWebBottom,
            dt.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            dt.trailingAnchor.constraint(equalTo: agentDrawer.leadingAnchor),
            dt.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            hConstraint,
        ])

        dt.onClose = { [weak self] in self?.closeDevTools() }
        dt.onResizeDelta = { [weak self] dy in self?.resizeDevTools(by: dy) }
        dt.onTabChanged = { [weak self] tab in
            guard let self, self.isDevToolsOpen else { return }
            self.refreshDevToolsPanel(for: tab)
        }
        dt.onTogglePicker = { [weak self] in self?.toggleElementPicker() }
        dt.onSelectNodeID = { [weak self] nodeId, allStyles in
            guard let self, let tab = self.store.activeTab else { return }
            let h = self.host(for: tab)
            h.highlightNode(nodeId)
            Task { @MainActor in
                if let el = await h.inspectElement(nodeId: nodeId, includeAllStyles: allStyles) {
                    self.devToolsView?.updateInspectedElement(el)
                }
            }
        }
        dt.onScrollNodeIntoView = { [weak self] nodeId in
            guard let self, let tab = self.store.activeTab else { return }
            self.host(for: tab).scrollNodeIntoView(nodeId)
        }
        dt.onHideNode = { [weak self] nodeId in
            guard let self, let tab = self.store.activeTab else { return }
            let h = self.host(for: tab)
            Task { @MainActor in
                _ = await h.hideNode(nodeId)
                if let el = await h.inspectElement(includeAllStyles: self.devToolsView?.wantsAllComputedStyles ?? false) {
                    self.devToolsView?.updateInspectedElement(el)
                }
            }
        }
        dt.onEvalConsole = { [weak self] expr in
            guard let self, let tab = self.store.activeTab else { return }
            let h = self.host(for: tab)
            Task { @MainActor in
                let res = await h.evalConsoleExpression(expr)
                self.devToolsView?.appendReplEntry(
                    level: res.isError ? "error" : "result",
                    message: res.value,
                    source: "eval"
                )
            }
        }
        dt.onClearConsole = { [weak self] in
            guard let self else { return }
            self.store.clearConsoleLogs(for: self.store.activeTabID)
        }
        dt.onRefreshNetwork = { [weak self] in self?.refreshDevToolsNetwork() }
        dt.onRefreshPage = { [weak self] in self?.refreshDevToolsPage() }
        dt.onViewSource = { [weak self] in self?.viewActivePageSource() }
        dt.onCopyText = { [weak self] txt in self?.copyToPasteboard(txt) }

        devToolsView = dt
        return dt
    }

    func toggleDevTools(tab: DevToolsTab? = nil) {
        if isDevToolsOpen {
            if let tab, devToolsView?.activeTab != tab {
                openDevTools(tab: tab)
            } else {
                closeDevTools()
            }
        } else {
            openDevTools(tab: tab ?? devToolsView?.activeTab ?? .elements)
        }
    }

    func openDevTools(tab: DevToolsTab = .elements, inspectPoint: (Int, Int)? = nil) {
        let dt = ensureDevToolsView()
        let wasClosed = !isDevToolsOpen
        isDevToolsOpen = true
        dt.isHidden = false
        let maxH = max(220, (window?.contentView?.bounds.height ?? 800) * 0.65)
        devToolsHeight = min(max(160, devToolsHeight), maxH)
        devToolsHeightConstraint?.constant = devToolsHeight

        if tab == .console {
            dt.focusConsoleInput()
        } else {
            dt.selectTab(tab)
        }
        syncDevToolsForActiveTab()

        if wasClosed {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                window?.contentView?.layoutSubtreeIfNeeded()
            }
        }

        if let pt = inspectPoint, let active = store.activeTab {
            let h = host(for: active)
            h.stopElementPicker()
            dt.setPickerActive(false)
            Task { @MainActor in
                if let el = await h.inspectElement(x: pt.0, y: pt.1, includeAllStyles: dt.wantsAllComputedStyles) {
                    dt.updateInspectedElement(el)
                    if let nid = el.nodeId { h.highlightNode(nid) }
                }
            }
        } else {
            refreshDevToolsPanel(for: tab)
        }
    }

    func closeDevTools() {
        guard isDevToolsOpen else { return }
        isDevToolsOpen = false
        if let prevID = attachedConsoleTabID {
            hosts[prevID]?.detachVerboseConsoleHook()
            hosts[prevID]?.stopElementPicker()
            attachedConsoleTabID = nil
        }
        devToolsView?.setPickerActive(false)
        devToolsHeightConstraint?.constant = 0
        devToolsView?.isHidden = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        if let tab = store.activeTab {
            window?.makeFirstResponder(host(for: tab).webView)
        }
    }

    func toggleElementPicker() {
        guard let tab = store.activeTab else { return }
        if !isDevToolsOpen {
            openDevTools(tab: .elements)
        } else {
            devToolsView?.selectTab(.elements)
        }
        let h = host(for: tab)
        let shouldStart = !(devToolsView?.isPicking ?? false)
        if shouldStart {
            h.startElementPicker()
            devToolsView?.setPickerActive(true)
        } else {
            h.stopElementPicker()
            devToolsView?.setPickerActive(false)
        }
    }

    private func resizeDevTools(by deltaY: CGFloat) {
        guard isDevToolsOpen else { return }
        let maxH = max(220, (window?.contentView?.bounds.height ?? 800) * 0.65)
        devToolsHeight = min(maxH, max(160, devToolsHeight + deltaY))
        devToolsHeightConstraint?.constant = devToolsHeight
    }

    private func syncDevToolsForActiveTab() {
        guard isDevToolsOpen, let dt = devToolsView else { return }
        guard let tab = store.activeTab else { return }

        if attachedConsoleTabID != tab.id {
            if let old = attachedConsoleTabID {
                hosts[old]?.detachVerboseConsoleHook()
                hosts[old]?.stopElementPicker()
            }
            if !tab.isLockdown && !tab.urlString.hasPrefix("kestrel://") {
                host(for: tab).attachVerboseConsoleHook()
            }
            attachedConsoleTabID = tab.id
            dt.setPickerActive(false)
        }

        dt.updateLockdownState(tab.isLockdown)
        let scopedLogs = store.consoleLog.filter { $0.tabID == nil || $0.tabID == tab.id }
        dt.updateConsoleLogs(scopedLogs)
    }

    private func refreshDevToolsPanel(for tab: DevToolsTab) {
        guard let active = store.activeTab, let dt = devToolsView else { return }
        switch tab {
        case .elements:
            let h = host(for: active)
            Task { @MainActor in
                if let el = await h.inspectElement(includeAllStyles: dt.wantsAllComputedStyles) {
                    dt.updateInspectedElement(el)
                }
            }
        case .console:
            let scoped = store.consoleLog.filter { $0.tabID == nil || $0.tabID == active.id }
            dt.updateConsoleLogs(scoped)
        case .network:
            refreshDevToolsNetwork()
        case .page:
            refreshDevToolsPage()
        }
    }

    private func refreshDevToolsNetwork() {
        guard let active = store.activeTab, let dt = devToolsView else { return }
        let h = host(for: active)
        Task { @MainActor in
            let resources = await h.fetchResourceSnapshot()
            let merged = DevToolsFormat.mergeNetworkEntries(
                resources: resources,
                shieldBlocks: self.store.shieldBlockLog,
                liveEvents: self.store.networkLog
            )
            dt.updateNetworkEntries(merged)
        }
    }

    private func refreshDevToolsPage() {
        guard let active = store.activeTab, let dt = devToolsView else { return }
        let h = host(for: active)
        let hostName = URL(string: active.urlString)?.host
        let shieldDisabled = !store.isShieldEnabled(for: hostName)
        let blockedTotal = store.latestShieldStats.blocked_requests
        let tools = active.webMCPTools
        Task { @MainActor in
            let snap = await h.fetchPageSnapshot()
            dt.updatePageSnapshot(snap, webMCPTools: tools, shieldDisabled: shieldDisabled, blockedCount: blockedTotal)
        }
    }

    func viewActivePageSource() {
        guard let active = store.activeTab else { return }
        requestViewPageSource(tabID: active.id)
    }

    func requestInspectElement(tabID: UUID, x: Int, y: Int) {
        if store.activeTabID != tabID {
            store.activeTabID = tabID
        }
        openDevTools(tab: .elements, inspectPoint: (x, y))
    }

    func devtoolsPickerCancelled(tabID: UUID) {
        devToolsView?.setPickerActive(false)
    }

    func requestViewPageSource(tabID: UUID) {
        guard let tab = store.tabs.first(where: { $0.id == tabID }) else { return }
        let h = host(for: tab)
        Task { @MainActor in
            let html = await h.fetchViewSourceHTML()
            let tv = NSTextView()
            tv.isEditable = false
            tv.isSelectable = true
            tv.usesFindBar = true
            tv.font = KestrelTheme.monoFont(size: 11.2)
            tv.backgroundColor = KestrelTheme.surface
            tv.textColor = KestrelTheme.ink
            tv.textContainerInset = NSSize(width: 12, height: 10)
            tv.string = html.isEmpty ? "<!-- Empty document -->" : html
            tv.isVerticallyResizable = true
            tv.isHorizontallyResizable = true
            tv.autoresizingMask = [.width]

            let scroll = NSScrollView()
            scroll.documentView = tv
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true

            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 880, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "Source — \(tab.title)"
            win.contentView = scroll
            win.center()
            win.isReleasedWhenClosed = false
            win.makeKeyAndOrderFront(nil)
            self.sourceWindow = win
        }
    }
}
