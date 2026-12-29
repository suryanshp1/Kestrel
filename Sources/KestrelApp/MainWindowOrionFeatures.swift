import AppKit
import SwiftUI
import WebKit
#if canImport(Translation)
import Translation
#endif
#if canImport(_Translation_SwiftUI)
import _Translation_SwiftUI
#endif

/// Pure chrome sizing & window-level policy for Float on Top, Focus Mode, and Compact Mode.
enum WindowChromePolicy {
    nonisolated static let compactModeKey = "kestrel.compactMode"
    nonisolated static let standardToolbarHeight: CGFloat = 46
    nonisolated static let compactToolbarHeight: CGFloat = 34

    nonisolated static func toolbarHeight(compact: Bool) -> CGFloat {
        compact ? compactToolbarHeight : standardToolbarHeight
    }

    nonisolated static func windowLevel(floating: Bool) -> NSWindow.Level {
        floating ? .floating : .normal
    }
}

struct FocusModeSnapshot {
    let wasSidebarOpen: Bool
    let wasDrawerOpen: Bool
}

@MainActor
extension MainWindowController {
    @objc func toggleFloatOnTop() {
        isFloatingOnTop.toggle()
        window?.level = WindowChromePolicy.windowLevel(floating: isFloatingOnTop)
        store.recordEvent(
            actor: "window",
            action: "float_on_top",
            target: isFloatingOnTop ? "enabled" : "disabled",
            status: "ok",
            detail: isFloatingOnTop ? "Window pinned above other apps" : "Window level restored",
            tokens: 0,
            owasp: nil
        )
    }

    @objc func toggleCompactMode() {
        isCompactMode.toggle()
        if !store.isPrivate {
            UserDefaults.standard.set(isCompactMode, forKey: WindowChromePolicy.compactModeKey)
        }
        let targetH = WindowChromePolicy.toolbarHeight(compact: isCompactMode)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            toolbarHeightConstraint.animator().constant = targetH
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    @objc func toggleFocusMode() {
        guard !fullscreenState.isElementFullscreenActive else { return }
        isFocusMode.toggle()
        if isFocusMode {
            focusModeSnapshot = FocusModeSnapshot(wasSidebarOpen: isSidebarOpen, wasDrawerOpen: isDrawerOpen)
            sidebar.isHidden = true
            sidebarResizeHandle.isHidden = true
            toolbar.isHidden = true
            topRule.isHidden = true
            agentDrawer.isHidden = true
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
            let snap = focusModeSnapshot
            focusModeSnapshot = nil
            let restoreSidebar = snap?.wasSidebarOpen ?? isSidebarOpen
            let restoreDrawer = snap?.wasDrawerOpen ?? isDrawerOpen
            sidebar.isHidden = false
            sidebarResizeHandle.isHidden = !restoreSidebar
            toolbar.isHidden = false
            topRule.isHidden = false
            agentDrawer.isHidden = !restoreDrawer
            leftStackLeadingConstraint.constant = Self.toolbarLeadingInset(
                sidebarOpen: restoreSidebar,
                isWindowFullScreen: fullscreenState.isWindowFullScreen
            )
        }
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    @objc func openInWaybackMachine() {
        guard let url = store.activeTab?.urlString,
              let wb = KestrelWebScripts.waybackURL(for: url) else {
            store.recordEvent(
                actor: "page",
                action: "wayback",
                target: store.activeTab?.urlString ?? "",
                status: "blocked",
                detail: "Wayback lookup requires a public HTTP(S) page",
                tokens: 0,
                owasp: nil
            )
            return
        }
        store.openTab(urlString: wb)
        store.recordEvent(actor: "page", action: "wayback", target: wb, status: "ok", detail: "Opened Internet Archive lookup", tokens: 0, owasp: nil)
    }

    @objc func toggleEditPageText() {
        guard let tab = store.activeTab, !tab.urlString.hasPrefix("kestrel://"),
              let wv = activeWebView() else { return }
        wv.evaluateJavaScript(KestrelWebScripts.toggleDesignModeJS) { [weak self] result, _ in
            let state = (result as? String) ?? "unknown"
            Task { @MainActor in
                self?.store.recordEvent(actor: "page", action: "edit_text", target: tab.urlString, status: "ok", detail: "designMode: \(state)", tokens: 0, owasp: nil)
            }
        }
    }

    @objc func togglePictureInPicture() {
        guard let tab = store.activeTab, !tab.urlString.hasPrefix("kestrel://"),
              let wv = activeWebView() else { return }
        wv.evaluateJavaScript(KestrelWebScripts.togglePiPJS) { [weak self] result, _ in
            let status = (result as? String) ?? "done"
            Task { @MainActor in
                self?.store.recordEvent(actor: "media", action: "pip", target: tab.urlString, status: "ok", detail: "PiP result: \(status)", tokens: 0, owasp: nil)
            }
        }
    }

    @objc func toggleReaderMode() {
        guard let tab = store.activeTab, let wv = activeWebView() else { return }
        if let originalURL = readerOriginalURLByTab.removeValue(forKey: tab.id) {
            host(for: tab).load(urlString: originalURL)
            store.recordEvent(actor: "reader", action: "exit", target: originalURL, status: "ok", detail: "Exited Reader Mode", tokens: 0, owasp: nil)
            return
        }
        guard !tab.urlString.hasPrefix("kestrel://") else { return }
        let origURL = wv.url?.absoluteString ?? tab.urlString
        let isDark = window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        wv.evaluateJavaScript(KestrelWebScripts.readerExtractJS) { [weak self] result, _ in
            guard let self, let json = result as? String, !json.isEmpty,
                  let article = ReaderModeController.parseArticleJSON(json) else {
                Task { @MainActor in
                    self?.store.recordEvent(actor: "reader", action: "enter", target: origURL, status: "blocked", detail: "No readable article found on this page", tokens: 0, owasp: nil)
                }
                return
            }
            let html = ReaderModeController.renderHTML(article: article, typography: .serif, fontSizePx: 18, dark: isDark)
            Task { @MainActor in
                self.readerOriginalURLByTab[tab.id] = origURL
                wv.loadHTMLString(html, baseURL: nil)
                self.store.recordEvent(actor: "reader", action: "enter", target: origURL, status: "ok", detail: "\(article.readingTimeMinutes) min read", tokens: 0, owasp: nil)
            }
        }
    }

    @objc func saveActiveTabToReadingList() {
        guard let tab = store.activeTab, !tab.urlString.hasPrefix("kestrel://") else { return }
        guard let item = store.readingListStore.add(title: tab.title, url: tab.urlString) else { return }
        store.recordEvent(actor: "reading_list", action: "add", target: item.url, status: "ok", detail: "Saved to local Reading List", tokens: 0, owasp: nil)
    }

    @objc func showReadingListPopover() {
        let controller = ReadingListPopoverController(store: store) { [weak self] url in
            self?.store.openTab(urlString: url)
        }
        readingListPopover?.close()
        readingListPopover = controller
        controller.show(relativeTo: moreBtn)
    }

    @objc func promptOpenLocalPDF() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Select a local PDF to view in Kestrel's native PDFKit reader"
        let openHandler: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            Task { @MainActor in
                self?.openLocalPDF(url: url)
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: openHandler)
        } else {
            openHandler(panel.runModal())
        }
    }

    func openLocalPDF(url: URL) {
        guard let viewer = PDFViewerWindowController(fileURL: url) else { return }
        pdfViewers.append(viewer)
        if let viewerWindow = viewer.window {
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: viewerWindow,
                queue: .main
            ) { [weak self, weak viewer] _ in
                Task { @MainActor in
                    guard let self, let viewer else { return }
                    self.pdfViewers.removeAll { $0 === viewer }
                }
            }
        }
        viewer.showWindow(nil)
        viewer.window?.makeKeyAndOrderFront(nil)
        store.recordEvent(actor: "pdf", action: "open_local", target: url.lastPathComponent, status: "ok", detail: "Opened in native PDFKit viewer", tokens: 0, owasp: nil)
    }

    @objc func translateActivePage() {
        guard let tab = store.activeTab, !tab.urlString.hasPrefix("kestrel://"),
              let wv = activeWebView(), let window else { return }
        wv.evaluateJavaScript("(document.body ? document.body.innerText : '').trim().slice(0, 6000)") { [weak self] res, _ in
            guard let self, let text = res as? String, !text.isEmpty else { return }
            Task { @MainActor in
                #if canImport(Translation)
                let hostVC = NSHostingController(rootView: OnDeviceTranslationSheet(sourceText: text) { [weak self] in
                    if let sheet = self?.window?.attachedSheet {
                        self?.window?.endSheet(sheet)
                    }
                })
                let sheet = NSWindow(contentViewController: hostVC)
                sheet.setContentSize(NSSize(width: 560, height: 420))
                sheet.title = "On-Device Translation"
                self.window?.beginSheet(sheet)
                #else
                let alert = NSAlert()
                alert.messageText = "Translation framework unavailable in this build."
                alert.beginSheetModal(for: window)
                #endif
            }
        }
    }

    func stepTabSwitcher(delta: Int) {
        let spaceTabs = store.tabsInActiveSpace
        guard spaceTabs.count > 1 else {
            store.cycleTab(delta: delta)
            return
        }
        let entries = spaceTabs.map { tab -> TabSwitcherHUD.Entry in
            let host = tab.urlString.hasPrefix("kestrel://") ? "kestrel" : (URL(string: tab.urlString)?.host ?? "")
            let icon = host == "kestrel" ? nil : store.faviconService.cachedIcon(forHost: host)
            return TabSwitcherHUD.Entry(id: tab.id, title: tab.title, host: host, favicon: icon, thumbnail: nil)
        }
        if tabSwitcherHUD == nil {
            let hud = TabSwitcherHUD()
            hud.onCommit = { [weak self] tabID in
                guard let self else { return }
                self.store.activeTabID = tabID
                self.refreshAll()
            }
            tabSwitcherHUD = hud
        }
        tabSwitcherHUD?.showOrStep(
            entries: entries,
            initialSelectedID: store.activeTabID,
            delta: delta,
            over: window,
            snapshotProvider: { [weak self] id, done in
                guard let self, let wv = self.hosts[id]?.webView else { done(nil); return }
                let cfg = WKSnapshotConfiguration()
                cfg.snapshotWidth = 288
                wv.takeSnapshot(with: cfg) { img, _ in
                    Task { @MainActor in done(img) }
                }
            }
        )
    }

    func commitTabSwitcherIfVisible() {
        guard let hud = tabSwitcherHUD, hud.isVisible else { return }
        hud.commitAndDismiss()
    }
}

@MainActor
final class ReadingListPopoverController: NSViewController {
    private let popover = NSPopover()
    private let store: BrowserStore
    private let onOpen: (String) -> Void
    private let listStack = NSStackView()

    init(store: BrowserStore, onOpen: @escaping (String) -> Void) {
        self.store = store
        self.onOpen = onOpen
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 280))
        root.wantsLayer = true
        root.layer?.backgroundColor = KestrelTheme.surface.cgColor

        let heading = NSTextField(labelWithString: "Reading List")
        heading.font = KestrelTheme.uiFont(size: 13, weight: .semibold)
        heading.textColor = KestrelTheme.ink
        heading.translatesAutoresizingMaskIntoConstraints = false

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 6
        listStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = NSView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(listStack)

        let scroll = NSScrollView()
        scroll.documentView = docView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(heading)
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 320),
            root.heightAnchor.constraint(equalToConstant: 280),
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            listStack.topAnchor.constraint(equalTo: docView.topAnchor),
            listStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            listStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            docView.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        self.view = root
        popover.behavior = .transient
        popover.contentViewController = self
        reload()
    }

    private func reload() {
        listStack.arrangedSubviews.forEach {
            listStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let items = store.readingListStore.items(unreadOnly: false)
        if items.isEmpty {
            let empty = NSTextField(labelWithString: "No saved articles yet.")
            empty.font = KestrelTheme.uiFont(size: 12)
            empty.textColor = KestrelTheme.inkMuted
            listStack.addArrangedSubview(empty)
            return
        }
        for item in items.prefix(40) {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 6
            let openBtn = NSButton(title: (item.isRead ? "✓ " : "") + item.title, target: self, action: #selector(openItem(_:)))
            openBtn.isBordered = false
            openBtn.alignment = .left
            openBtn.font = KestrelTheme.uiFont(size: 12, weight: item.isRead ? .regular : .medium)
            openBtn.contentTintColor = item.isRead ? KestrelTheme.inkMuted : KestrelTheme.ink
            openBtn.lineBreakMode = .byTruncatingTail
            openBtn.toolTip = item.url
            openBtn.identifier = NSUserInterfaceItemIdentifier(item.url)

            let readBtn = NSButton(title: item.isRead ? "Unread" : "Read", target: self, action: #selector(toggleReadItem(_:)))
            readBtn.bezelStyle = .rounded
            readBtn.controlSize = .mini
            readBtn.identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)

            let delBtn = NSButton(title: "×", target: self, action: #selector(deleteItem(_:)))
            delBtn.isBordered = false
            delBtn.identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)

            row.addArrangedSubview(openBtn)
            row.addArrangedSubview(NSView())
            row.addArrangedSubview(readBtn)
            row.addArrangedSubview(delBtn)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
    }

    func show(relativeTo anchor: NSView) {
        loadViewIfNeeded()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    func close() { popover.performClose(nil) }

    @objc private func openItem(_ sender: NSButton) {
        guard let url = sender.identifier?.rawValue else { return }
        close()
        onOpen(url)
    }

    @objc private func toggleReadItem(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        store.readingListStore.toggleRead(id: id)
        reload()
    }

    @objc private func deleteItem(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        store.readingListStore.remove(id: id)
        reload()
    }
}

#if canImport(Translation)
@available(macOS 15.0, *)
private struct OnDeviceTranslationSheet: View {
    let sourceText: String
    let onClose: () -> Void
    @State private var translatedText: String = "Preparing on-device translation…"
    @State private var configuration: TranslationSession.Configuration? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("On-Device Translation")
                    .font(.headline)
                Spacer()
                Button("Close", action: onClose)
            }
            Text("Processed locally via Apple Translation (macOS 15+).")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                Text(translatedText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(16)
        .onAppear {
            configuration = TranslationSession.Configuration(source: nil, target: Locale.current.language)
        }
        .translationTask(configuration) { [sourceText] session in
            let response = await Self.runTranslation(text: sourceText, session: session)
            await MainActor.run {
                translatedText = response
            }
        }
    }

    private static func runTranslation(text: String, session: sending TranslationSession) async -> String {
        do {
            return try await session.translate(text).targetText
        } catch {
            return "Translation unavailable: \(error.localizedDescription)"
        }
    }
}
#endif
