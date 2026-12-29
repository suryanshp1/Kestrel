import AppKit
import WebKit

/// Native Arc-style Peek / Glance floating overlay (⇧+Click) with navigation controls,
/// progress hairline, Shield status glyph, and Open in Tab / Split actions.
@MainActor
final class PeekOverlayController: NSWindowController, WKUIDelegate, WKNavigationDelegate {
    private let webView: WKWebView
    private let targetURL: URL
    private let schemeHandler = KestrelSchemeHandler()
    private let bar = NSView()
    private let progressLayer = CALayer()
    private var progressObs: NSKeyValueObservation?
    var onOpenInTab: ((String) -> Void)?
    var onOpenInSplit: ((String) -> Void)?

    init(url: URL, dataStore: WKWebsiteDataStore, ruleLists: [WKContentRuleList], isLockdown: Bool = false) {
        self.targetURL = url
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.setURLSchemeHandler(schemeHandler, forURLScheme: "kestrel")
        config.applicationNameForUserAgent = KestrelUserAgent.applicationNameForUserAgent
        config.preferences.isElementFullscreenEnabled = true
        config.defaultWebpagePreferences.allowsContentJavaScript = !isLockdown
        for list in ruleLists { config.userContentController.add(list) }
        let shieldWorld = WKContentWorld.world(name: "kestrel-shield")
        config.userContentController.addUserScript(
            WKUserScript(source: "if (location.protocol !== 'kestrel:' && /(^|\\.)youtube\\.com$/i.test(location.hostname)) {\n\(TabWebViewHost.cachedScriptletJS)\n}", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: shieldWorld)
        )
        self.webView = WKWebView(frame: .zero, configuration: config)
        self.webView.isInspectable = false

        let panel = PeekPanel(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "Peek"
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = KestrelTheme.surface
        panel.level = .floating
        super.init(window: panel)
        panel.onEscape = { [weak self] in self?.close() }
        webView.uiDelegate = self
        webView.navigationDelegate = self
        buildUI()
        progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in self?.updateProgress(wv.estimatedProgress) }
        }
        let check = KestrelCoreBridge.validateURL(url.absoluteString, profile: "human")
        if check.allowed, let norm = check.normalized_url, let safeURL = URL(string: norm),
           let scheme = safeURL.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            webView.load(URLRequest(url: safeURL))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func close() {
        progressObs?.invalidate()
        progressObs = nil
        webView.stopLoading()
        super.close()
    }

    private func updateProgress(_ p: Double) {
        let clamped = max(0, min(1, p))
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        progressLayer.frame = CGRect(x: 0, y: 0, width: bar.bounds.width * CGFloat(clamped), height: 2)
        progressLayer.opacity = (clamped > 0.01 && clamped < 0.995) ? 1 : 0
        CATransaction.commit()
    }

    private func buildUI() {
        guard let root = window?.contentView else { return }
        bar.wantsLayer = true
        bar.layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        bar.translatesAutoresizingMaskIntoConstraints = false

        progressLayer.backgroundColor = KestrelTheme.accent.cgColor
        progressLayer.opacity = 0
        bar.layer?.addSublayer(progressLayer)

        let backBtn = makeIconBtn("chevron.left", tip: "Back", action: #selector(goBack))
        let fwdBtn = makeIconBtn("chevron.right", tip: "Forward", action: #selector(goForward))
        let shieldGlyph = NSImageView(image: NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Shields on")!)
        shieldGlyph.contentTintColor = KestrelTheme.accent

        let hostLabel = NSTextField(labelWithString: targetURL.host ?? targetURL.absoluteString)
        hostLabel.font = KestrelTheme.uiFont(size: 12.5, weight: .medium)
        hostLabel.textColor = KestrelTheme.ink
        hostLabel.lineBreakMode = .byTruncatingMiddle

        let navGroup = NSStackView(views: [backBtn, fwdBtn, shieldGlyph, hostLabel])
        navGroup.orientation = .horizontal
        navGroup.spacing = 6
        navGroup.alignment = .centerY
        navGroup.translatesAutoresizingMaskIntoConstraints = false

        let splitBtn = NSButton(title: "Split view", target: self, action: #selector(splitTapped))
        splitBtn.bezelStyle = .rounded
        splitBtn.font = KestrelTheme.uiFont(size: 11.5)

        let expandBtn = NSButton(title: "Open in tab", target: self, action: #selector(expandTapped))
        expandBtn.bezelStyle = .rounded
        expandBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)

        let closeBtn = NSButton(title: "Close", target: self, action: #selector(closeTapped))
        closeBtn.bezelStyle = .rounded
        closeBtn.font = KestrelTheme.uiFont(size: 11.5)

        let rightGroup = NSStackView(views: [splitBtn, expandBtn, closeBtn])
        rightGroup.orientation = .horizontal
        rightGroup.spacing = 6
        rightGroup.translatesAutoresizingMaskIntoConstraints = false

        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        webView.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(navGroup)
        bar.addSubview(rightGroup)
        root.addSubview(bar)
        root.addSubview(rule)
        root.addSubview(webView)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 42),

            navGroup.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            navGroup.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 74),
            navGroup.trailingAnchor.constraint(lessThanOrEqualTo: rightGroup.leadingAnchor, constant: -12),

            rightGroup.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            rightGroup.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),

            rule.topAnchor.constraint(equalTo: bar.bottomAnchor),
            rule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1),

            webView.topAnchor.constraint(equalTo: rule.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
    }

    private func makeIconBtn(_ symbol: String, tip: String, action: Selector) -> NSButton {
        let b = NSButton()
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.isBordered = false
        b.contentTintColor = KestrelTheme.inkMuted
        b.toolTip = tip
        b.target = self
        b.action = action
        return b
    }

    func showCentered(over parent: NSWindow?) {
        bar.layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        window?.backgroundColor = KestrelTheme.surface
        if let parent {
            let pf = parent.frame
            window?.setFrameOrigin(NSPoint(x: pf.midX - 460, y: pf.midY - 320))
        } else {
            window?.center()
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        let s = url.absoluteString
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "file" || scheme == "kestrel" || scheme == "javascript" || scheme == "vbscript" || scheme == "data" {
            decisionHandler(.cancel)
            return
        }
        if let src = webView.url?.absoluteString, !src.isEmpty,
           KestrelCoreBridge.checkShieldURL(url: s, sourceURL: src, type: "document").blocked {
            decisionHandler(.cancel)
            return
        }
        let check = KestrelCoreBridge.validateURL(s, profile: "human")
        decisionHandler(check.allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.response.url?.scheme?.lowercased() == "file" {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            onOpenInTab?(url.absoluteString)
        }
        return nil
    }

    // Fail closed for camera/microphone inside ephemeral Peek overlays; open in a full tab to grant.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alert = NSAlert()
            alert.messageText = frame.request.url?.host ?? "Page alert"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            if let win = window {
                alert.beginSheetModal(for: win) { _ in cont.resume() }
            } else {
                alert.runModal()
                cont.resume()
            }
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let alert = NSAlert()
            alert.messageText = frame.request.url?.host ?? "Confirm"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            if let win = window {
                alert.beginSheetModal(for: win) { resp in cont.resume(returning: resp == .alertFirstButtonReturn) }
            } else {
                cont.resume(returning: alert.runModal() == .alertFirstButtonReturn)
            }
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let alert = NSAlert()
            alert.messageText = frame.request.url?.host ?? "Prompt"
            alert.informativeText = prompt
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            input.stringValue = defaultText ?? ""
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            if let win = window {
                alert.beginSheetModal(for: win) { resp in
                    cont.resume(returning: resp == .alertFirstButtonReturn ? input.stringValue : nil)
                }
            } else {
                cont.resume(returning: alert.runModal() == .alertFirstButtonReturn ? input.stringValue : nil)
            }
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let win = window {
            panel.beginSheetModal(for: win) { resp in
                completionHandler(resp == .OK ? panel.urls : nil)
            }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    @objc private func goBack() { webView.goBack() }
    @objc private func goForward() { webView.goForward() }
    @objc private func splitTapped() {
        let u = webView.url?.absoluteString ?? targetURL.absoluteString
        close()
        onOpenInSplit?(u)
    }
    @objc private func expandTapped() {
        let u = webView.url?.absoluteString ?? targetURL.absoluteString
        close()
        onOpenInTab?(u)
    }
    @objc private func closeTapped() { close() }
}

private final class PeekPanel: NSPanel {
    var onEscape: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?(); return }
        super.keyDown(with: event)
    }
}
