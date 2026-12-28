import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    enum ExternalURLDecision: Equatable, Sendable {
        case open(normalizedURL: String)
        case reject(reason: String)
    }

    private nonisolated static let allowedInternalHosts: Set<String> = ["start", "webmcp-demo"]
    private nonisolated static let allowedStartFragments: Set<String> = [
        "home", "shields", "bookmarks", "history", "downloads", "profiles",
        "spaces", "data", "privacy", "storage", "extensions", "import",
        "automation", "agents", "settings"
    ]

    nonisolated static func containsControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    nonisolated static func classifyExternalOpenURL(_ url: URL) -> ExternalURLDecision {
        let untrimmed = url.absoluteString
        guard !containsControlCharacters(untrimmed) else {
            return .reject(reason: "Control characters are not allowed in external URLs")
        }
        let raw = untrimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return .reject(reason: "Empty external URL")
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            return .reject(reason: "Malformed external URL")
        }
        if components.user != nil || components.password != nil || url.user != nil || url.password != nil {
            return .reject(reason: "Blocked userinfo@ authority component")
        }
        if let schemeRange = raw.range(of: "://") {
            let afterScheme = raw[schemeRange.upperBound...]
            let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
            if afterScheme[..<authorityEnd].contains("@") {
                return .reject(reason: "Blocked userinfo@ authority component")
            }
        }

        switch scheme {
        case "http", "https":
            guard let validated = BookmarksStore.validateHTTPURL(raw) else {
                return .reject(reason: "Invalid HTTP(S) URL or empty host")
            }
            let guardResult = KestrelCoreBridge.validateURL(validated.normalized, profile: "human")
            guard guardResult.allowed, let normalized = guardResult.normalized_url,
                  !containsControlCharacters(normalized) else {
                return .reject(reason: guardResult.reason ?? "Rejected by URL guard")
            }
            return .open(normalizedURL: normalized)

        case "kestrel":
            guard let host = components.host?.lowercased(), Self.allowedInternalHosts.contains(host) else {
                return .reject(reason: "Unknown internal kestrel:// route")
            }
            guard components.port == nil,
                  components.path.isEmpty || components.path == "/",
                  components.query == nil else {
                return .reject(reason: "Invalid internal kestrel:// path or query")
            }
            let candidate: String
            if let fragment = components.fragment, !fragment.isEmpty {
                let lowerFragment = fragment.lowercased()
                guard host == "start", Self.allowedStartFragments.contains(lowerFragment) else {
                    return .reject(reason: "Unknown internal kestrel:// fragment")
                }
                candidate = "kestrel://start#\(lowerFragment)"
            } else {
                candidate = "kestrel://\(host)"
            }
            let guardResult = KestrelCoreBridge.validateURL(candidate, profile: "human")
            guard guardResult.allowed, let normalized = guardResult.normalized_url else {
                return .reject(reason: guardResult.reason ?? "Rejected by URL guard")
            }
            return .open(normalizedURL: normalized)

        default:
            return .reject(reason: "Unsupported URL scheme '\(scheme)'")
        }
    }

    nonisolated static func matchesBundleURL(_ handlerURL: URL?, bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        guard let handlerURL else { return false }
        let lhs = handlerURL.standardizedFileURL.resolvingSymlinksInPath().path
        let rhs = bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        return lhs == rhs
    }

    static func isDefaultBrowser() -> Bool {
        guard let httpProbe = URL(string: "http://example.com"),
              let httpsProbe = URL(string: "https://example.com") else { return false }
        let ws = NSWorkspace.shared
        return matchesBundleURL(ws.urlForApplication(toOpen: httpProbe))
            && matchesBundleURL(ws.urlForApplication(toOpen: httpsProbe))
    }

    static func setDefaultBrowser(completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        let appURL = Bundle.main.bundleURL
        NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: "http") { httpError in
            if let httpError {
                Task { @MainActor in completion(.failure(httpError)) }
                return
            }
            NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: "https") { httpsError in
                Task { @MainActor in
                    if let httpsError {
                        completion(.failure(httpsError))
                    } else {
                        completion(.success(()))
                    }
                }
            }
        }
    }

    nonisolated static func tabCycleDelta(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Int? {
        guard keyCode == 48 else { return nil }
        let mods = modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods.contains(.control),
              !mods.contains(.command),
              !mods.contains(.option) else { return nil }
        return mods.contains(.shift) ? -1 : 1
    }

    private var store: BrowserStore!
    private var agentEngine: AgentEngine!
    private var extensionHost: ExtensionHost!
    private var mainWindow: MainWindowController!
    private var secondaryWindows: [MainWindowController] = []
    private var privateWindows: [MainWindowController] = []
    private var pendingOpenURLs: [URL] = []
    private var statusItem: NSStatusItem?
    private var keyEventMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let t0 = DispatchTime.now()
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = KestrelTheme.currentAppearance.nsAppearance

        store = BrowserStore()
        agentEngine = AgentEngine(store: store)
        extensionHost = ExtensionHost(persistenceURL: ExtensionHost.defaultPersistenceURL())
        extensionHost.onExtensionsChanged = { [weak self] in
            guard let self else { return }
            self.mainWindow?.pushExtensionsToInternalPages()
            for sw in self.secondaryWindows {
                sw.pushExtensionsToInternalPages()
            }
        }
        mainWindow = MainWindowController(store: store, agentEngine: agentEngine, extensionHost: extensionHost)
        mainWindow.onNewPrivateWindow = { [weak self] in self?.newPrivateWindow() }
        agentEngine.attach(windowController: mainWindow)
        extensionHost.loadPersistedExtensionsIfNeeded()
        setupMenuBar()
        setupStatusBarIndicator()
        installKeyEventMonitor()
        agentEngine.onActiveTaskCountChanged = { [weak self] count in
            self?.updateStatusBarIndicator(activeCount: count)
            self?.mainWindow.refreshAll()
        }

        mainWindow.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !pendingOpenURLs.isEmpty {
            let queued = pendingOpenURLs
            pendingOpenURLs.removeAll()
            handleOpenURLs(queued)
        }
        mainWindow.presentGuidedTourIfNeeded()

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000.0
        store.recordEvent(
            actor: "system", action: "cold_launch", target: "Kestrel.app",
            status: "ok", detail: String(format: "Interactive window ready in %.1f ms (zero telemetry)", elapsedMs),
            tokens: 0, owasp: nil
        )
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard mainWindow != nil else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        handleOpenURLs(urls)
    }

    nonisolated static func shouldOpenExternalInPeek(preferenceEnabled: Bool, shiftHeld: Bool, url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        return preferenceEnabled || shiftHeld
    }

    private func handleOpenURLs(_ urls: [URL]) {
        guard let mainWindow, let store else { return }
        var openedAny = false
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        for url in urls {
            if url.isFileURL && url.pathExtension.lowercased() == "pdf" {
                mainWindow.openLocalPDF(url: url)
                openedAny = true
                continue
            }
            switch Self.classifyExternalOpenURL(url) {
            case .open(let normalizedURL):
                if let parsed = URL(string: normalizedURL),
                   Self.shouldOpenExternalInPeek(
                    preferenceEnabled: store.externalLinksOpenInPeek,
                    shiftHeld: shiftHeld,
                    url: parsed
                   ) {
                    mainWindow.requestPeek(url: parsed)
                } else {
                    _ = store.openTab(urlString: normalizedURL)
                }
                openedAny = true
                store.recordEvent(
                    actor: "system",
                    action: "external_open",
                    target: normalizedURL,
                    status: "ok",
                    detail: "Opened external link",
                    tokens: 0,
                    owasp: nil
                )
            case .reject(let reason):
                store.recordEvent(
                    actor: "security",
                    action: "external_open_blocked",
                    target: String(url.absoluteString.prefix(240)),
                    status: "blocked",
                    detail: reason,
                    tokens: 0,
                    owasp: "ASI05"
                )
            }
        }
        if openedAny {
            mainWindow.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            mainWindow?.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }
        for sw in secondaryWindows { sw.store.shutdown() }
        secondaryWindows.removeAll()
        for pw in privateWindows { pw.store.shutdown() }
        privateWindows.removeAll()
        store.shutdown()
        KestrelCoreBridge.stopProxy()
        let dir = KestrelPaths.appSupportDirectory
        unlink(dir.appendingPathComponent("mcp.sock").path)
        unlink(dir.appendingPathComponent("mcp.token").path)
    }

    private func setupStatusBarIndicator() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Kestrel") {
            img.isTemplate = true
            item.button?.image = img
        } else {
            item.button?.title = "K"
        }
        item.button?.toolTip = "Kestrel"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Kestrel", action: #selector(showMain), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open WebMCP Demo", action: #selector(openWebMCP), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Kill all agents", action: #selector(killAll), keyEquivalent: ""))
        item.menu = menu
        statusItem = item
    }

    private func updateStatusBarIndicator(activeCount: Int) {
        guard let btn = statusItem?.button else { return }
        if activeCount > 0 {
            btn.title = " \(activeCount)"
            btn.toolTip = "Kestrel — \(activeCount) active agent task(s)"
            btn.contentTintColor = KestrelTheme.accent
        } else {
            btn.title = ""
            btn.toolTip = "Kestrel — idle (zero telemetry)"
            btn.contentTintColor = nil
        }
    }

    private func setupMenuBar() {
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "About Kestrel", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        appMenu.addItem(NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Hide Kestrel", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Kestrel", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Edit Menu (CRITICAL: routes ⌘C/⌘V/⌘X/⌘A/⌘Z/⇧⌘Z to First Responder across AppKit & WKWebView)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        let pasteMatch = NSMenuItem(title: "Paste and Match Style", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "v")
        pasteMatch.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(pasteMatch)
        editMenu.addItem(NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: "Find in Page…", action: #selector(findInPage), keyEquivalent: "f"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Tabs / File Menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "Tabs")
        fileMenu.addItem(NSMenuItem(title: "New Tab", action: #selector(newTab), keyEquivalent: "t"))
        fileMenu.addItem(NSMenuItem(title: "New Window", action: #selector(newWindow), keyEquivalent: "n"))
        let privateWinItem = NSMenuItem(title: "New Private Window", action: #selector(newPrivateWindow), keyEquivalent: "n")
        privateWinItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(privateWinItem)
        let reopen = NSMenuItem(title: "Reopen Closed Tab", action: #selector(reopenTab), keyEquivalent: "t")
        reopen.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(reopen)
        fileMenu.addItem(NSMenuItem(title: "Focus Address Bar", action: #selector(focusURL), keyEquivalent: "l"))
        fileMenu.addItem(NSMenuItem(title: "Print…", action: #selector(printPage), keyEquivalent: "p"))
        fileMenu.addItem(NSMenuItem(title: "Close Tab", action: #selector(closeTab), keyEquivalent: "w"))
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(NSMenuItem(title: "Back", action: #selector(goBack), keyEquivalent: "["))
        fileMenu.addItem(NSMenuItem(title: "Forward", action: #selector(goForward), keyEquivalent: "]"))
        fileMenu.addItem(NSMenuItem(title: "Reload Page", action: #selector(reloadPage), keyEquivalent: "r"))
        let hardReload = NSMenuItem(title: "Force Reload Page", action: #selector(forceReloadPage), keyEquivalent: "r")
        hardReload.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(hardReload)
        fileMenu.addItem(NSMenuItem.separator())
        let prevSp = NSMenuItem(title: "Previous Space", action: #selector(prevSpace), keyEquivalent: "[")
        prevSp.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(prevSp)
        let nextSp = NSMenuItem(title: "Next Space", action: #selector(nextSpace), keyEquivalent: "]")
        nextSp.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(nextSp)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(NSMenuItem(title: "Command Palette…", action: #selector(openPalette), keyEquivalent: "k"))
        fileMenu.addItem(NSMenuItem.separator())
        for n in 1...9 {
            let item = NSMenuItem(title: "Tab \(n)", action: #selector(selectTabShortcut(_:)), keyEquivalent: "\(n)")
            item.tag = n
            fileMenu.addItem(item)
        }
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // View Menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(NSMenuItem(title: "Toggle Sidebar", action: #selector(toggleSidebar), keyEquivalent: "s"))
        viewMenu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        let focusModeItem = NSMenuItem(title: "Toggle Focus Mode", action: #selector(toggleFocusMode), keyEquivalent: "f")
        focusModeItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(focusModeItem)
        viewMenu.addItem(NSMenuItem(title: "Toggle Compact Mode", action: #selector(toggleCompactMode), keyEquivalent: ""))
        viewMenu.addItem(NSMenuItem(title: "Float on Top", action: #selector(toggleFloatOnTop), keyEquivalent: ""))
        let readerItem = NSMenuItem(title: "Toggle Reader Mode", action: #selector(toggleReaderMode), keyEquivalent: "r")
        readerItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(readerItem)
        viewMenu.addItem(NSMenuItem(title: "Cycle Split View (1 / 2 / 4)", action: #selector(cycleSplit), keyEquivalent: "d"))
        viewMenu.addItem(NSMenuItem.separator())
        let zoomInItem = NSMenuItem(title: "Zoom In", action: #selector(zoomIn), keyEquivalent: "+")
        zoomInItem.keyEquivalentModifierMask = [.command]
        viewMenu.addItem(zoomInItem)
        let zoomInEquals = NSMenuItem(title: "Zoom In", action: #selector(zoomIn), keyEquivalent: "=")
        zoomInEquals.keyEquivalentModifierMask = [.command]
        zoomInEquals.isHidden = true
        zoomInEquals.allowsKeyEquivalentWhenHidden = true
        viewMenu.addItem(zoomInEquals)
        viewMenu.addItem(NSMenuItem(title: "Zoom Out", action: #selector(zoomOut), keyEquivalent: "-"))
        viewMenu.addItem(NSMenuItem(title: "Actual Size", action: #selector(zoomReset), keyEquivalent: "0"))
        viewMenu.addItem(NSMenuItem.separator())
        let fullScreenItem = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fullScreenItem)
        viewMenu.addItem(NSMenuItem.separator())
        let devToolsItem = NSMenuItem(title: "Toggle Developer Tools", action: #selector(toggleDevTools), keyEquivalent: "i")
        devToolsItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(devToolsItem)
        let inspectItem = NSMenuItem(title: "Inspect Element", action: #selector(toggleElementPicker), keyEquivalent: "c")
        inspectItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(inspectItem)
        let consoleItem = NSMenuItem(title: "JavaScript Console", action: #selector(openJSConsole), keyEquivalent: "j")
        consoleItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(consoleItem)
        let sourceItem = NSMenuItem(title: "View Page Source", action: #selector(viewPageSource), keyEquivalent: "u")
        sourceItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(sourceItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Bookmarks Menu (keeps ⌘D bound to Cycle Split View)
        let bookmarksItem = NSMenuItem()
        let bookmarksMenu = NSMenu(title: "Bookmarks")
        let addBmItem = NSMenuItem(title: "Bookmark This Page…", action: #selector(toggleBookmark), keyEquivalent: "d")
        addBmItem.keyEquivalentModifierMask = [.command, .option]
        bookmarksMenu.addItem(addBmItem)
        let showBmItem = NSMenuItem(title: "Show Bookmarks", action: #selector(openBookmarks), keyEquivalent: "b")
        showBmItem.keyEquivalentModifierMask = [.command, .shift]
        bookmarksMenu.addItem(showBmItem)
        bookmarksMenu.addItem(NSMenuItem.separator())
        bookmarksMenu.addItem(NSMenuItem(title: "Import Bookmarks (HTML)…", action: #selector(importBookmarksHTML), keyEquivalent: ""))
        bookmarksMenu.addItem(NSMenuItem(title: "Export Bookmarks (HTML)…", action: #selector(exportBookmarksHTML), keyEquivalent: ""))
        bookmarksItem.submenu = bookmarksMenu
        mainMenu.addItem(bookmarksItem)

        // History Menu
        let historyItem = NSMenuItem()
        let historyMenu = NSMenu(title: "History")
        let showHistoryItem = NSMenuItem(title: "Show History", action: #selector(openHistory), keyEquivalent: "y")
        historyMenu.addItem(showHistoryItem)
        historyMenu.addItem(NSMenuItem.separator())
        historyMenu.addItem(NSMenuItem(title: "Clear Browsing Data…", action: #selector(openDataPrivacy), keyEquivalent: ""))
        historyItem.submenu = historyMenu
        mainMenu.addItem(historyItem)

        // Agents Menu
        let agentItem = NSMenuItem()
        let agentMenu = NSMenu(title: "Agents")
        let drawerItem = NSMenuItem(title: "Toggle Agent Activity Drawer", action: #selector(toggleDrawer), keyEquivalent: "a")
        drawerItem.keyEquivalentModifierMask = [.command, .shift]
        agentMenu.addItem(drawerItem)
        agentMenu.addItem(NSMenuItem.separator())
        let killItem = NSMenuItem(title: "Kill All Agents", action: #selector(killAll), keyEquivalent: "\u{1b}")
        killItem.keyEquivalentModifierMask = [.command, .shift]
        agentMenu.addItem(killItem)
        agentItem.submenu = agentMenu
        mainMenu.addItem(agentItem)

        // Window Menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        winMenu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        winMenu.addItem(NSMenuItem.separator())
        let downloadsItem = NSMenuItem(title: "Downloads", action: #selector(openDownloads), keyEquivalent: "l")
        downloadsItem.keyEquivalentModifierMask = [.command, .option]
        winMenu.addItem(downloadsItem)
        winMenu.addItem(NSMenuItem.separator())
        winMenu.addItem(NSMenuItem(title: "Show Kestrel", action: #selector(showMain), keyEquivalent: ""))
        winMenu.addItem(NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""))
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)
        NSApp.windowsMenu = winMenu

        // Help Menu
        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(NSMenuItem(title: "Guided Tour…", action: #selector(showGuidedTour), keyEquivalent: ""))
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    private func installKeyEventMonitor() {
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .flagsChanged {
                if !event.modifierFlags.contains(.control), let keyWindow = NSApp.keyWindow {
                    self.windowController(for: keyWindow)?.commitTabSwitcherIfVisible()
                }
                return event
            }
            return self.handleTabCycleKeyDown(event)
        }
    }

    private func handleTabCycleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let delta = Self.tabCycleDelta(keyCode: event.keyCode, modifierFlags: event.modifierFlags) else {
            return event
        }
        guard let keyWindow = NSApp.keyWindow,
              event.window === keyWindow,
              let controller = windowController(for: keyWindow) else {
            return event
        }
        controller.stepTabSwitcher(delta: delta)
        return nil
    }

    private func windowController(for window: NSWindow?) -> MainWindowController? {
        guard let window else { return nil }
        if mainWindow?.window === window { return mainWindow }
        if let sec = secondaryWindows.first(where: { $0.window === window }) { return sec }
        return privateWindows.first(where: { $0.window === window })
    }

    private var targetWindow: MainWindowController {
        windowController(for: NSApp.keyWindow) ?? mainWindow
    }

    @objc private func showMain() { mainWindow.showWindow(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc private func newTab() {
        let win = targetWindow
        win.store.openTab(urlString: "kestrel://start")
        win.focusAddressBar()
    }
    @objc private func openSettings() {
        targetWindow.openOrFocusDashboard(url: "kestrel://start#profiles")
    }
    @objc private func newWindow() {
        let secStore = BrowserStore(
            isPrivate: false,
            isSecondaryWindow: true,
            sharedRuleLists: store.compiledRuleLists,
            sharedShieldStats: store.latestShieldStats,
            sharedDownloadManager: store.downloadManager,
            sharedBookmarksStore: store.bookmarksStore,
            sharedHistoryStore: store.historyStore,
            sharedReadingListStore: store.readingListStore,
            sharedFaviconService: store.faviconService
        )
        let secWin = MainWindowController(store: secStore, agentEngine: agentEngine, extensionHost: extensionHost)
        secWin.onNewPrivateWindow = { [weak self] in self?.newPrivateWindow() }
        secWin.onWindowClosed = { [weak self] closed in
            self?.secondaryWindows.removeAll { $0 === closed }
        }
        secWin.window?.cascadeTopLeft(from: NSPoint(x: 90 + CGFloat(secondaryWindows.count * 26), y: 880 - CGFloat(secondaryWindows.count * 22)))
        secondaryWindows.append(secWin)
        secWin.showWindow(nil)
        secWin.focusAddressBar()
    }
    @objc private func newPrivateWindow() {
        let privStore = BrowserStore(
            isPrivate: true,
            sharedRuleLists: store.compiledRuleLists,
            sharedShieldStats: store.latestShieldStats
        )
        let privWin = MainWindowController(store: privStore, agentEngine: agentEngine, extensionHost: nil)
        privWin.onNewPrivateWindow = { [weak self] in self?.newPrivateWindow() }
        privWin.onWindowClosed = { [weak self] closed in
            self?.privateWindows.removeAll { $0 === closed }
        }
        privateWindows.append(privWin)
        privWin.showWindow(nil)
        privWin.focusAddressBar()
    }
    @objc private func reopenTab() {
        guard !targetWindow.store.isPrivate else { return }
        targetWindow.store.reopenLastClosed()
    }
    @objc private func focusURL() { targetWindow.focusAddressBar() }
    @objc private func printPage() { targetWindow.printActivePage() }
    @objc private func closeTab() { targetWindow.closeActiveTab() }
    @objc private func goBack() { targetWindow.navigateBack() }
    @objc private func goForward() { targetWindow.navigateForward() }
    @objc private func reloadPage() { targetWindow.reloadActivePage(force: false) }
    @objc private func forceReloadPage() { targetWindow.reloadActivePage(force: true) }
    @objc private func findInPage() { targetWindow.promptFindInPage() }
    @objc private func zoomIn() { targetWindow.adjustZoom(delta: 0.1) }
    @objc private func zoomOut() { targetWindow.adjustZoom(delta: -0.1) }
    @objc private func zoomReset() { targetWindow.resetZoom() }
    @objc private func toggleSidebar() { targetWindow.toggleSidebar() }
    @objc private func toggleFocusMode() { targetWindow.toggleFocusMode() }
    @objc private func toggleCompactMode() { targetWindow.toggleCompactMode() }
    @objc private func toggleFloatOnTop() { targetWindow.toggleFloatOnTop() }
    @objc private func toggleReaderMode() { targetWindow.toggleReaderMode() }
    @objc private func toggleDevTools() { targetWindow.toggleDevTools() }
    @objc private func toggleElementPicker() { targetWindow.toggleElementPicker() }
    @objc private func openJSConsole() { targetWindow.openDevTools(tab: .console) }
    @objc private func viewPageSource() { targetWindow.viewActivePageSource() }
    @objc private func prevSpace() {
        guard !targetWindow.store.isPrivate else { return }
        targetWindow.store.cycleSpace(delta: -1)
    }
    @objc private func nextSpace() {
        guard !targetWindow.store.isPrivate else { return }
        targetWindow.store.cycleSpace(delta: 1)
    }
    @objc private func cycleSplit() { targetWindow.store.cycleSplitLayout() }
    @objc private func openPalette() { targetWindow.showCommandPalette() }
    @objc private func toggleDrawer() {
        guard !targetWindow.store.isPrivate else { return }
        targetWindow.toggleAgentDrawer()
    }
    @objc private func openWebMCP() { mainWindow.openOrFocusDashboard(url: "kestrel://webmcp-demo") }
    @objc private func toggleBookmark() { targetWindow.toggleBookmarkOnActiveTab() }
    @objc private func openBookmarks() { targetWindow.openOrFocusDashboard(url: "kestrel://start#bookmarks") }
    @objc private func openHistory() {
        guard !targetWindow.store.isPrivate else { return }
        targetWindow.openOrFocusDashboard(url: "kestrel://start#history")
    }
    @objc private func openDataPrivacy() { targetWindow.openOrFocusDashboard(url: "kestrel://start#data") }
    @objc private func importBookmarksHTML() { targetWindow.importBookmarksHTML() }
    @objc private func exportBookmarksHTML() { targetWindow.exportBookmarksHTML() }
    @objc private func openDownloads() { targetWindow.openOrFocusDashboard(url: "kestrel://start#downloads") }
    @objc private func checkForUpdates() {
        UpdateChecker.shared.checkForUpdates(attachedTo: targetWindow.window)
    }
    @objc private func showGuidedTour() {
        mainWindow.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        mainWindow.presentGuidedTourIfNeeded(force: true)
    }
    @objc private func killAll() { agentEngine.killAll() }
    @objc private func selectTabShortcut(_ sender: NSMenuItem) { targetWindow.selectTabAtIndex(sender.tag) }
}
