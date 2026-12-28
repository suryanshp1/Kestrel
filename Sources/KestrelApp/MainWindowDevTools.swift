import AppKit

/// Extracted lazy DevTools panel controller & lightweight View Source viewer for `MainWindowController`.
@MainActor
extension MainWindowController {
    func ensureDevToolsView() -> DevToolsView {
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
            dt.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            dt.trailingAnchor.constraint(equalTo: agentDrawer.leadingAnchor),
            dt.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            hConstraint,
        ])
        newWebBottom.isActive = !isElementFullscreenActive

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
        dt.onDeleteCookie = { [weak self] ck in
            guard let self, let tab = self.store.activeTab else { return }
            let h = self.host(for: tab)
            Task { @MainActor in
                _ = await h.deleteCookie(name: ck.name, domain: ck.domain, path: ck.path)
                self.refreshDevToolsPage()
            }
        }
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
        if isElementFullscreenActive, let activeID = store.activeTabID {
            requestExitElementFullscreen(tabID: activeID)
        }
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

    func resizeDevTools(by deltaY: CGFloat) {
        guard isDevToolsOpen else { return }
        let maxH = max(220, (window?.contentView?.bounds.height ?? 800) * 0.65)
        devToolsHeight = min(maxH, max(160, devToolsHeight + deltaY))
        devToolsHeightConstraint?.constant = devToolsHeight
    }

    func syncDevToolsForActiveTab() {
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

    func refreshDevToolsPanel(for tab: DevToolsTab) {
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

    func refreshDevToolsNetwork() {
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

    func refreshDevToolsPage() {
        guard let active = store.activeTab, let dt = devToolsView else { return }
        let h = host(for: active)
        let hostName = URL(string: active.urlString)?.host
        let shieldDisabled = !store.isShieldEnabled(for: hostName)
        let blockedTotal = store.latestShieldStats.blocked_requests
        let tools = active.webMCPTools
        Task { @MainActor in
            async let snap = h.fetchPageSnapshot()
            async let cookies = h.fetchCookiesForCurrentHost()
            let (pageSnap, cookieList) = await (snap, cookies)
            dt.updatePageSnapshot(pageSnap, webMCPTools: tools, shieldDisabled: shieldDisabled, blockedCount: blockedTotal)
            dt.updatePageInspectorData(headers: h.lastMainFrameResponseHeaders, cookies: cookieList)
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
