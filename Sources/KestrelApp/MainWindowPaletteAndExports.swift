import AppKit

/// Extracted command palette catalog, export actions, audit export, and space identity presenters
/// for `MainWindowController`.
@MainActor
extension MainWindowController {
    func showExportMenu(relativeTo view: NSView) {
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

    @objc func exportCopyMarkdown() {
        guard let wv = activeWebView() else { return }
        Task { @MainActor in
            let md = (try? await wv.evaluateJavaScript(KestrelWebScripts.extractMarkdownJS)) as? String ?? ""
            copyToPasteboard(md)
            store.recordEvent(actor: "export", action: "copy_markdown", target: store.activeTab?.urlString ?? "", status: "ok", detail: "Copied \(md.count) chars of structured Markdown", tokens: max(1, md.count / 4), owasp: nil)
        }
    }

    @objc func exportCopyLinks() {
        guard let wv = activeWebView() else { return }
        Task { @MainActor in
            let json = (try? await wv.evaluateJavaScript(KestrelWebScripts.extractLinksJS)) as? String ?? "[]"
            copyToPasteboard(json)
            store.recordEvent(actor: "export", action: "copy_links", target: store.activeTab?.urlString ?? "", status: "ok", detail: "Copied extracted links JSON", tokens: 0, owasp: nil)
        }
    }

    @objc func exportScreenshotPNG() {
        guard let wv = activeWebView(), let window else { return }
        wv.takeSnapshot(with: nil) { [weak self] img, _ in
            guard let img else { return }
            let rep: NSBitmapImageRep?
            if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                rep = NSBitmapImageRep(cgImage: cg)
            } else if let tiff = img.tiffRepresentation {
                rep = NSBitmapImageRep(data: tiff)
            } else {
                rep = nil
            }
            guard let png = rep?.representation(using: .png, properties: [:]) else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "kestrel-capture.png"
            panel.beginSheetModal(for: window) { resp in
                guard resp == .OK, let dest = panel.url else { return }
                try? png.write(to: dest)
                Task { @MainActor in
                    self?.store.downloadManager.recordExternalDownload(filename: dest.lastPathComponent, destinationURL: dest, bytes: Int64(png.count), sourceURL: self?.store.activeTab?.urlString ?? "")
                    self?.store.recordEvent(actor: "export", action: "save_png", target: dest.lastPathComponent, status: "ok", detail: "Saved \(png.count) B screenshot", tokens: 0, owasp: nil)
                }
            }
        }
    }

    @objc func exportPDF() {
        guard let wv = activeWebView(), let window else { return }
        wv.createPDF { [weak self] result in
            guard case .success(let data) = result else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "kestrel-page.pdf"
            panel.beginSheetModal(for: window) { resp in
                guard resp == .OK, let dest = panel.url else { return }
                try? data.write(to: dest)
                Task { @MainActor in
                    self?.store.downloadManager.recordExternalDownload(filename: dest.lastPathComponent, destinationURL: dest, bytes: Int64(data.count), sourceURL: self?.store.activeTab?.urlString ?? "")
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

    func promptNewSpace() {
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
            let status = ExtensionHost.statusLabel(
                compatible: ext.compatible,
                isEnabled: ext.isEnabled,
                hasBundle: ext.bundleURL != nil
            )
            let defaultDetail: String
            if ext.bundleURL != nil {
                defaultDetail = ext.isEnabled
                    ? "Loaded unpacked extension via Apple WKWebExtension (shared across normal windows and persisted across restarts)."
                    : "Installed unpacked extension (currently disabled). Re-enable to load into WKWebExtension."
            } else {
                defaultDetail = "Compatibility reference only (not pre-installed). Load an unpacked MV\(ext.manifestVersion) folder above to install."
            }
            var entry: [String: Any] = [
                "name": ext.name,
                "mv": ext.manifestVersion,
                "status": status,
                "isEnabled": ext.isEnabled,
                "detail": ext.warnings.isEmpty ? defaultDetail : ext.warnings.joined(separator: " ")
            ]
            if let bundleURL = ext.bundleURL {
                entry["path"] = ExtensionHost.canonicalPath(for: bundleURL)
            }
            return entry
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
            .init(title: "Toggle Focus Mode", subtitle: "Hide all chrome for distraction-free browsing", shortcut: "⌘⇧F", category: "View", symbolName: "arrow.up.left.and.arrow.down.right", run: { [weak self] in self?.toggleFocusMode() }),
            .init(title: "Toggle Compact Mode", subtitle: "Shrink toolbar height to maximize viewport", shortcut: "", category: "View", symbolName: "rectangle.compress.vertical", run: { [weak self] in self?.toggleCompactMode() }),
            .init(title: "Toggle Float on Top", subtitle: "Pin browser window above other apps", shortcut: "", category: "View", symbolName: "pin.square", run: { [weak self] in self?.toggleFloatOnTop() }),
            .init(title: "Toggle Reader Mode", subtitle: "Clean distraction-free article view (strict CSP)", shortcut: "⌥⌘R", category: "Page", symbolName: "doc.plaintext", run: { [weak self] in self?.toggleReaderMode() }),
            .init(title: "Save to Reading List", subtitle: "Save page locally for later reading", shortcut: "", category: "Bookmarks", symbolName: "eyeglasses", run: { [weak self] in self?.saveActiveTabToReadingList() }),
            .init(title: "Reading List", subtitle: "View saved articles (offline-ready list)", shortcut: "", category: "Bookmarks", symbolName: "eyeglasses", run: { [weak self] in self?.showReadingListPopover() }),
            .init(title: "Picture in Picture", subtitle: "Pop active video into a floating window", shortcut: "", category: "Media", symbolName: "pip.enter", run: { [weak self] in self?.togglePictureInPicture() }),
            .init(title: "Edit Text on Page", subtitle: "Toggle designMode for quick screenshot mockups", shortcut: "", category: "Page", symbolName: "pencil.line", run: { [weak self] in self?.toggleEditPageText() }),
            .init(title: "Check Wayback Machine", subtitle: "Look up archived snapshot on web.archive.org", shortcut: "", category: "Page", symbolName: "clock.arrow.circlepath", run: { [weak self] in self?.openInWaybackMachine() }),
            .init(title: "Translate Page (On-Device)", subtitle: "Apple on-device translation (macOS 15+)", shortcut: "", category: "Page", symbolName: "translate", run: { [weak self] in self?.translateActivePage() }),
            .init(title: "Open Local PDF…", subtitle: "View local PDF in native PDFKit window", shortcut: "", category: "Files", symbolName: "doc.richtext", run: { [weak self] in self?.promptOpenLocalPDF() }),
            .init(title: "Toggle Low Power Mode", subtitle: "Hibernate idle tabs sooner to save battery", shortcut: "", category: "Perf", symbolName: "battery.25percent", run: { [weak self] in
                guard let self else { return }
                self.store.setLowPowerMode(!self.store.lowPowerModeEnabled)
            }),
            .init(title: "Toggle External Links in Peek", subtitle: "Preview links from other apps in floating Peek window", shortcut: "", category: "View", symbolName: "rectangle.on.rectangle", run: { [weak self] in
                guard let self else { return }
                self.store.setExternalLinksOpenInPeek(!self.store.externalLinksOpenInPeek)
            }),
            .init(title: "Reset sidebar width", subtitle: "Restore default \(Int(SidebarResizePolicy.defaultWidth))pt rail width", shortcut: "", category: "View", symbolName: "arrow.left.and.right", run: { [weak self] in self?.resetSidebarWidth() }),
            .init(title: "Bookmark this page", subtitle: "Add or edit bookmark for the active tab", shortcut: "⌘⌥D", category: "Bookmarks", symbolName: "star", run: { [weak self] in self?.toggleBookmarkOnActiveTab() }),
            .init(title: "Bookmarks", subtitle: "View, search & manage saved bookmarks", shortcut: "⌘⇧B", category: "Bookmarks", symbolName: "book", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#bookmarks") }),
            .init(title: "Export Bookmarks (HTML)", subtitle: "Save Netscape-format bookmarks file", shortcut: "", category: "Bookmarks", symbolName: "square.and.arrow.up", run: { [weak self] in self?.exportBookmarksHTML() }),
            .init(title: "Downloads", subtitle: "View & manage downloaded files", shortcut: "⌥⌘L", category: "Files", symbolName: "arrow.down.circle", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#downloads") }),
            .init(title: "Data & Storage Retention", subtitle: "Delete caches/history & set auto-clean days", shortcut: "", category: "Privacy", symbolName: "internaldrive", run: { [weak self] in self?.openOrFocusDashboard(url: "kestrel://start#data") }),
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
            .init(title: "Toggle Kestrel CDP Server", subtitle: "Connect Playwright & Puppeteer directly (no external install)", shortcut: "", category: "Automation", symbolName: "bolt.horizontal.circle", run: { [weak self] in
                guard let self else { return }
                if self.agentEngine.isCDPServerRunning {
                    self.agentEngine.stopCDPServer()
                    self.store.recordEvent(actor: "cdp", action: "serve_stop", target: "127.0.0.1:\(self.agentEngine.cdpServerPort)", status: "ok", detail: "Stopped native Kestrel CDP server", tokens: 0, owasp: nil)
                } else if self.agentEngine.startCDPServer(port: 9222) {
                    let snippet = "import { chromium } from 'playwright';\nconst browser = await chromium.connectOverCDP('ws://127.0.0.1:9222/devtools/browser');\nconst page = await browser.newPage();\nawait page.goto('https://example.com');"
                    self.copyToPasteboard(snippet)
                }
                self.agentDrawer.reload()
            }),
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

    func verifyAuditChain() {
        Task { [weak self] in
            let v = await Task.detached(priority: .utility) {
                KestrelCoreBridge.auditVerify()
            }.value
            await MainActor.run {
                self?.store.recordEvent(
                    actor: "audit", action: "verify_chain", target: "\(v.entry_count) entries",
                    status: v.valid ? "ok" : "blocked",
                    detail: v.valid ? "SHA-256 chain valid" : "Chain broken at \(v.broken_at_id ?? "unknown")",
                    tokens: 0, owasp: "ASI10"
                )
            }
        }
    }

    @objc func exportBookmarksHTML() {
        requestExportBookmarks { [weak self] msg, ok in
            self?.store.recordEvent(
                actor: "bookmarks",
                action: "export_html",
                target: "kestrel-bookmarks.html",
                status: ok ? "ok" : "cancelled",
                detail: msg,
                tokens: 0,
                owasp: nil
            )
        }
    }

    @objc func importBookmarksHTML() {
        requestImportBookmarks { [weak self] msg, ok in
            self?.store.recordEvent(
                actor: "bookmarks",
                action: "import_html",
                target: "bookmarks.html",
                status: ok ? "ok" : "warn",
                detail: msg,
                tokens: 0,
                owasp: nil
            )
        }
    }

    func requestImportBookmarks(completion: @escaping @MainActor (String, Bool) -> Void) {
        guard !store.isPrivate else {
            completion("Switch to a normal window to import bookmarks.", false)
            return
        }
        guard let window else {
            completion("No active window for open dialog.", false)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.html]
        panel.message = "Select a Netscape bookmark HTML export file."
        panel.prompt = "Import"
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let fileURL = panel.url else {
                Task { @MainActor in completion("Bookmark import cancelled.", false) }
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let parsed = await Task.detached(priority: .userInitiated) { () -> (entries: [(title: String, url: String, folder: String)], error: String?) in
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                          let size = attrs[.size] as? Int64,
                          size <= Int64(BookmarksStore.maxImportBytes) else {
                        return ([], "Bookmark file exceeds the 10 MB limit or could not be read.")
                    }
                    guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                        return ([], "Could not read file as UTF-8 HTML.")
                    }
                    return (BookmarksStore.parseNetscapeHTML(raw), nil)
                }.value
                if let err = parsed.error {
                    completion(err, false)
                    return
                }
                guard !parsed.entries.isEmpty else {
                    completion("No valid http:// or https:// bookmarks found in file.", false)
                    return
                }
                let added = self.store.bookmarksStore.addBatch(parsed.entries)
                self.store.markDirty(.bookmarks)
                completion("Imported \(added) bookmark(s) (\(parsed.entries.count - added) duplicate(s) skipped).", true)
            }
        }
    }

    func requestExportBookmarks(completion: @escaping @MainActor (String, Bool) -> Void) {
        guard let window else {
            completion("No active window for save dialog.", false)
            return
        }
        let html = store.bookmarksStore.exportNetscapeHTML()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "kestrel-bookmarks.html"
        panel.allowedContentTypes = [.html]
        panel.beginSheetModal(for: window) { response in
            Task { @MainActor in
                guard response == .OK, let dest = panel.url else {
                    completion("Bookmarks export cancelled.", false)
                    return
                }
                do {
                    try html.write(to: dest, atomically: true, encoding: .utf8)
                    completion("Exported Netscape bookmarks to \(dest.lastPathComponent).", true)
                } catch {
                    completion("Bookmarks export failed: \(error.localizedDescription)", false)
                }
            }
        }
    }

    func exportAuditLog() {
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
}
