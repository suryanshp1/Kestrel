import AppKit
import Network
import WebKit

/// Custom `kestrel://` URL scheme handler serving Taste-Skill 2.6 internal workspace assets
/// including `kestrel://start` and `kestrel://webmcp-demo`.
final class KestrelSchemeHandler: NSObject, WKURLSchemeHandler {
    private let webRoot: URL

    override init() {
        if let bundleRes = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: bundleRes.appendingPathComponent("index.html").path) {
            self.webRoot = bundleRes
        } else {
            self.webRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/web")
        }
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let host = (url.host ?? "").lowercased()
        var rel = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if (host == "webmcp-demo" && rel.isEmpty) || rel == "webmcp-demo" {
            rel = "webmcp-demo.html"
        } else if rel == "favicon.ico" {
            let resp = URLResponse(url: url, mimeType: "image/x-icon", expectedContentLength: 0, textEncodingName: nil)
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didFinish()
            return
        } else if rel.isEmpty || ["start", "shields", "agents", "extensions", "import", "settings"].contains(rel) {
            rel = "index.html"
        }
        guard !rel.contains("..") else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let fileURL = webRoot.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime: String
        let encoding: String?
        switch fileURL.pathExtension.lowercased() {
        case "html": mime = "text/html"; encoding = "utf-8"
        case "css": mime = "text/css"; encoding = "utf-8"
        case "js": mime = "application/javascript"; encoding = "utf-8"
        case "txt": mime = "text/plain"; encoding = "utf-8"
        case "svg": mime = "image/svg+xml"; encoding = "utf-8"
        case "woff2": mime = "font/woff2"; encoding = nil
        default: mime = "application/octet-stream"; encoding = nil
        }
        let resp = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: encoding)
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

/// Breaks the WKUserContentController -> TabWebViewHost retain cycle so closed tabs release WebKit memory.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// Manages a single tab's WKWebView with 3-layer adblock, W3C WebMCP, Shift+Click Peek,
/// Widevine native-app fallback, JS dialogs, file uploads, downloads, error pages, and Lockdown mode.
@MainActor
final class TabWebViewHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKDownloadDelegate {
    static let cachedScriptletJS: String = {
        KestrelCoreBridge.cosmeticResources(for: "https://www.youtube.com").scriptlet_js
    }()

    let tabID: UUID
    let webView: KestrelWebView
    private weak var store: BrowserStore?
    private weak var actionHandler: TabHostActionDelegate?
    private let schemeHandler = KestrelSchemeHandler()
    private let shieldWorld = WKContentWorld.world(name: "kestrel-shield")
    private let devtoolsWorld = WKContentWorld.world(name: "kestrel-devtools")
    private var progressObservation: NSKeyValueObservation?
    private var isCurrentlyLoading = false
    private var hasCompletedAnyLoad = false
    private var lastLoadSucceeded = false
    private var loadWaiters: [(id: UUID, timeout: Task<Void, Never>, cont: CheckedContinuation<Bool, Never>)] = []

    func teardown() {
        progressObservation?.invalidate()
        progressObservation = nil
        cancelPendingLoadWaiters()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "kestrel")
        ucc.removeScriptMessageHandler(forName: "kestrelWebMCP")
        webView.removeFromSuperview()
    }

    func awaitLoadCompletion(timeoutSeconds: Double = 8.0) async -> Bool {
        if hasCompletedAnyLoad && !isCurrentlyLoading {
            return lastLoadSucceeded
        }
        let waiterID = UUID()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.resolveLoadWaiter(id: waiterID, succeeded: false)
            }
            loadWaiters.append((id: waiterID, timeout: timeoutTask, cont: cont))
        }
    }

    func cancelPendingLoadWaiters() {
        isCurrentlyLoading = false
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for w in waiters {
            w.timeout.cancel()
            w.cont.resume(returning: false)
        }
    }

    private func resolveAllLoadWaiters(succeeded: Bool) {
        isCurrentlyLoading = false
        hasCompletedAnyLoad = true
        lastLoadSucceeded = succeeded
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for w in waiters {
            w.timeout.cancel()
            w.cont.resume(returning: succeeded)
        }
    }

    private func resolveLoadWaiter(id: UUID, succeeded: Bool) {
        guard let idx = loadWaiters.firstIndex(where: { $0.id == id }) else { return }
        let w = loadWaiters.remove(at: idx)
        w.timeout.cancel()
        w.cont.resume(returning: succeeded)
    }

    init(
        tab: BrowserTabModel,
        space: SpaceModel,
        store: BrowserStore,
        existingConfig: WKWebViewConfiguration? = nil,
        webExtensionController: AnyObject? = nil,
        actionHandler: TabHostActionDelegate?
    ) {
        self.tabID = tab.id
        self.store = store
        self.actionHandler = actionHandler

        let config = existingConfig ?? WKWebViewConfiguration()
        config.websiteDataStore = store.dataStore(for: space)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: "kestrel")
        config.preferences.inactiveSchedulingPolicy = .none
        config.preferences.isElementFullscreenEnabled = true
        config.defaultWebpagePreferences.allowsContentJavaScript = !tab.isLockdown
        if !space.isEphemeral, #available(macOS 15.4, *),
           let extCtrl = webExtensionController as? WKWebExtensionController {
            config.webExtensionController = extCtrl
        }

        self.webView = KestrelWebView(frame: .zero, configuration: config)
        super.init()

        // Keep DevTools self-contained inside Kestrel; never expose tabs to Safari Web Inspector.
        webView.isInspectable = false
        webView.onInspectElementAtPoint = { [weak self] x, y in
            guard let self else { return }
            self.actionHandler?.requestInspectElement(tabID: self.tabID, x: x, y: y)
        }
        webView.onHideElement = { [weak self] in
            self?.webView.evaluateJavaScript(KestrelWebScripts.elementZapperJS)
        }
        webView.onViewPageSource = { [weak self] in
            guard let self else { return }
            self.actionHandler?.requestViewPageSource(tabID: self.tabID)
        }

        let host = URL(string: tab.urlString)?.host
        let rules = store.isShieldEnabled(for: host) ? store.compiledRuleLists : []
        Self.attachScripts(to: config.userContentController, handler: self, ruleLists: rules, shieldWorld: shieldWorld)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.setValue(false, forKey: "drawsBackground")
        if let ua = space.userAgentOverride, !ua.isEmpty {
            webView.customUserAgent = ua
        }
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let id = self.tabID
            Task { @MainActor in
                self.actionHandler?.tabProgressChanged(tabID: id, progress: wv.estimatedProgress)
            }
        }
    }

    func applyShieldRules(enabled: Bool, ruleLists: [WKContentRuleList]) {
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if enabled {
            for list in ruleLists { controller.add(list) }
        }
    }

    static func attachScripts(
        to controller: WKUserContentController,
        handler: WKScriptMessageHandler,
        ruleLists: [WKContentRuleList],
        shieldWorld: WKContentWorld
    ) {
        controller.removeAllUserScripts()
        controller.removeAllContentRuleLists()
        controller.removeScriptMessageHandler(forName: "kestrel")
        controller.removeScriptMessageHandler(forName: "kestrelWebMCP")

        let weakHandler = WeakScriptMessageHandler(handler)
        controller.add(weakHandler, name: "kestrel")
        controller.add(weakHandler, name: "kestrelWebMCP")
        for list in ruleLists { controller.add(list) }

        // Reuse cached scriptlet JS instead of crossing C-FFI & locking SHIELD on every new tab.
        let guardedScriptlet = "if (location.protocol !== 'kestrel:') {\n\(Self.cachedScriptletJS)\n}"
        controller.addUserScript(WKUserScript(source: guardedScriptlet, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: shieldWorld))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.webMCPBridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.consoleCaptureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.networkCaptureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    func load(urlString: String) {
        let validation = KestrelCoreBridge.validateURL(urlString, profile: "human")
        guard validation.allowed, let norm = validation.normalized_url else {
            store?.recordEvent(actor: "url_guard", action: "block_nav", target: urlString, status: "blocked", detail: validation.reason ?? "Unsafe URL", tokens: 0, owasp: validation.owasp_id)
            renderErrorPage(title: "Navigation blocked", detail: validation.reason ?? "Unsafe URL scheme or authority component.", failedURL: urlString)
            return
        }
        let cleaned = KestrelCoreBridge.cleanTracking(norm)
        guard let url = URL(string: cleaned) else {
            resolveAllLoadWaiters(succeeded: false)
            return
        }
        if let h = url.host?.lowercased(), let appName = KestrelTheme.widevineAppHints[h] {
            actionHandler?.suggestNativeApp(appName: appName, url: url)
        }
        isCurrentlyLoading = true
        hasCompletedAnyLoad = false
        webView.load(URLRequest(url: url))
    }

    private func renderErrorPage(title: String, detail: String, failedURL: String) {
        resolveAllLoadWaiters(succeeded: false)
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        let html = """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>
          body{margin:0;padding:4rem 2rem;font-family:system-ui,-apple-system,sans-serif;background:#f6f5f2;color:#17181a}
          @media(prefers-color-scheme:dark){body{background:#141517;color:#ecebe7}.muted{color:#9fa3aa}}
          main{max-width:560px;margin:0 auto}h1{font-size:1.5rem;margin:0 0 .5rem;font-weight:560}
          .muted{color:#555961;font-size:.95rem;line-height:1.5;word-break:break-word}
        </style></head><body><main>
        <h1>\(esc(title))</h1>
        <p class="muted">\(esc(detail))</p>
        <p class="muted"><code>\(esc(failedURL))</code></p>
        </main></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    func hydrateInternalDashboard() {
        guard let store else { return }
        let activeSpaceName = store.activeSpace.name
        let activePolicyRaw = store.activeSpace.policy.rawValue
        let spacesPayload = store.spaces.map { sp -> [String: Any] in
            let count = store.tabs.filter { $0.spaceID == sp.id }.count
            let hib = store.tabs.filter { $0.spaceID == sp.id && $0.isHibernated }.count
            return [
                "id": sp.id.uuidString, "name": sp.name, "storeId": sp.storeBadge,
                "tabs": count, "hibernated": hib, "policy": sp.policy.displayName,
                "badges": sp.identityBadges,
                "allowPrivateNetwork": sp.allowPrivateNetwork,
                "detail": sp.isEphemeral ? "Temporary session that clears itself when closed." : "Separate logins, cookies, and browsing data."
            ]
        }
        let extPayload = actionHandler?.extensionCatalogPayload() ?? []
        let blockPayload = store.shieldBlockLog.prefix(40).map { b -> [String: Any] in
            ["url": b.url, "rule": b.rule, "layer": b.layer, "latency_us": b.latencyUs]
        }
        let workerPayload = store.workerRuns.prefix(15).map { w -> [String: Any] in
            ["urls": w.urlCount, "ok": w.zeroPaintOk, "promoted": w.visualPromoted, "blocked": w.blockedCount, "tokens": w.totalTokens, "ms": w.wallTimeMs]
        }
        let disabledHosts = Array(store.disabledShieldHosts).sorted()
        let hibernationMinutes = store.hibernationMinutes
        let importedCount = store.importedBookmarks.count
        let aiProviders = KestrelAI.statusSummary()
        let isPrivateSession = store.isPrivate

        // Offload blocking disk scans (detectBrowsers, auditRead, filtersStatus) from @MainActor.
        Task { @MainActor [weak self] in
            let heavyJSON = await Task.detached(priority: .utility) { () -> String? in
                let stats = KestrelCoreBridge.shieldStats()
                let browsers = KestrelCoreBridge.detectBrowsers().map { b -> [String: Any] in
                    ["id": b.id, "name": b.name, "path": b.profile_path, "detected": b.detected, "items": b.estimated_items, "spaces": b.supports_spaces]
                }
                let auditPayload = (isPrivateSession ? [] : (KestrelCoreBridge.auditRead(limit: 12)?.entries ?? [])).map { e -> [String: Any] in
                    ["id": e.id, "action": e.action, "target": e.target, "status": e.status, "detail": e.detail, "hash": String(e.hash.prefix(16)) + "…"]
                }
                let filterLists = KestrelCoreBridge.filtersStatus()
                let partial: [String: Any] = [
                    "shieldStats": [
                        "raw_rule_count": stats.raw_rule_count,
                        "compiled_rule_count": stats.compiled_rule_count,
                        "skipped_rule_count": stats.skipped_rule_count,
                        "slot_count": stats.slot_count,
                        "max_capacity": stats.max_capacity,
                        "blocked_requests": stats.blocked_requests,
                        "avg_lookup_us": stats.avg_lookup_us
                    ],
                    "audit": auditPayload,
                    "browsers": browsers,
                    "filterLists": filterLists
                ]
                return (try? JSONSerialization.data(withJSONObject: partial)).flatMap { String(data: $0, encoding: .utf8) }
            }.value

            guard let self,
                  let heavyJSON,
                  let heavyData = heavyJSON.data(using: .utf8),
                  var payload = (try? JSONSerialization.jsonObject(with: heavyData)) as? [String: Any] else { return }

            payload["activeSpace"] = activeSpaceName
            payload["isPrivate"] = self.store?.isPrivate ?? false
            payload["policy"] = activePolicyRaw
            payload["activeAgents"] = self.actionHandler?.activeAgentCount() ?? 0
            payload["spaces"] = spacesPayload
            payload["aiProviders"] = aiProviders
            payload["extensions"] = extPayload
            payload["disabledShieldHosts"] = disabledHosts
            payload["shieldBlockLog"] = blockPayload
            payload["workerRuns"] = workerPayload
            payload["hibernationMinutes"] = hibernationMinutes
            payload["importedCount"] = importedCount

            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                _ = try? await self.webView.evaluateJavaScript("window.__kestrelHydrate && window.__kestrelHydrate(\(json));")
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let currentURL = webView.url?.absoluteString,
              !currentURL.hasPrefix("kestrel://"),
              store?.isShieldEnabled(for: webView.url?.host) == true else { return }
        let cosmetic = KestrelCoreBridge.cosmeticResources(for: currentURL)
        if !cosmetic.css.isEmpty,
           let cssData = try? JSONSerialization.data(withJSONObject: [cosmetic.css]),
           let cssArr = String(data: cssData, encoding: .utf8) {
            let js = "(() => { const s = document.createElement('style'); s.textContent = \(cssArr)[0]; (document.head || document.documentElement).appendChild(s); })();"
            webView.evaluateJavaScript(js, in: nil, in: shieldWorld)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let currentURL = webView.url?.absoluteString ?? ""
        if !currentURL.isEmpty {
            store?.updateTab(id: tabID, url: currentURL, title: webView.title)
        } else {
            store?.updateTab(id: tabID, title: webView.title)
        }
        actionHandler?.tabDidUpdate(tabID: tabID)

        if currentURL.hasPrefix("kestrel://") {
            hydrateInternalDashboard()
            resolveAllLoadWaiters(succeeded: true)
            return
        }

        if let savedY = store?.tabs.first(where: { $0.id == tabID })?.scrollY, savedY > 0 {
            webView.evaluateJavaScript("window.scrollTo(0, \(Int(savedY)));")
        }
        resolveAllLoadWaiters(succeeded: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        let failed = (nsErr.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? webView.url?.absoluteString ?? ""
        renderErrorPage(title: "Could not load page", detail: error.localizedDescription, failedURL: failed)
        resolveAllLoadWaiters(succeeded: false)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        let failed = webView.url?.absoluteString ?? ""
        renderErrorPage(title: "Page load interrupted", detail: error.localizedDescription, failedURL: failed)
        resolveAllLoadWaiters(succeeded: false)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        guard let url = navigationAction.request.url else { decisionHandler(.allow); return }

        // Shift+Click opens Arc-style Peek / Glance overlay instead of leaving the current page.
        if navigationAction.navigationType == .linkActivated && navigationAction.modifierFlags.contains(.shift) {
            actionHandler?.requestPeek(url: url)
            decisionHandler(.cancel)
            return
        }

        let s = url.absoluteString
        if s.hasPrefix("kestrel://") || s.hasPrefix("about:") { decisionHandler(.allow); return }

        if store?.isShieldEnabled(for: url.host) == true, let src = webView.url?.absoluteString, !src.isEmpty {
            let check = KestrelCoreBridge.checkShieldURL(url: s, sourceURL: src, type: "document")
            if check.blocked {
                store?.updateTab(id: tabID, incrementBlocked: 1)
                store?.recordShieldBlock(url: s, rule: check.filter ?? "adblock-rust rule", layer: "Layer 1", latencyUs: check.latency_us)
                store?.recordEvent(actor: "shield", action: "block_nav", target: s, status: "blocked", detail: check.filter ?? "Matched adblock-rust rule", tokens: 0, owasp: nil)
                decisionHandler(.cancel)
                return
            }
        }
        let v = KestrelCoreBridge.validateURL(s, profile: "human")
        if !v.allowed {
            store?.recordEvent(actor: "url_guard", action: "block_nav", target: s, status: "blocked", detail: v.reason ?? "Blocked URL", tokens: 0, owasp: v.owasp_id)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.response.url?.scheme?.lowercased() == "file" {
            decisionHandler(.cancel)
            return
        }
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        if response.url?.scheme?.lowercased() == "file" {
            completionHandler(nil)
            return
        }
        let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let safeName = suggestedFilename.isEmpty ? "download" : (suggestedFilename as NSString).lastPathComponent
        var dest = downloadsDir.appendingPathComponent(safeName)
        var counter = 1
        let stem = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        while FileManager.default.fileExists(atPath: dest.path) {
            let name = ext.isEmpty ? "\(stem)-\(counter)" : "\(stem)-\(counter).\(ext)"
            dest = downloadsDir.appendingPathComponent(name)
            counter += 1
        }
        store?.recordEvent(actor: "download", action: "start", target: dest.lastPathComponent, status: "ok", detail: "Saving to ~/Downloads", tokens: 0, owasp: nil)
        completionHandler(dest)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // ADR-01: Re-attach user scripts, handlers, and content rules to Apple's provided config
        // so window.open() keeps a valid JS WindowProxy under full Kestrel protection.
        let targetURL = navigationAction.request.url?.absoluteString ?? "about:blank"
        if navigationAction.targetFrame == nil {
            return actionHandler?.requestCreatePopupWebView(configuration: configuration, url: targetURL, parentID: tabID)
        }
        if let url = navigationAction.request.url {
            actionHandler?.requestOpenChildTab(url: url.absoluteString, parentID: tabID)
        }
        return nil
    }

    // Standard JS dialogs (alert / confirm / prompt)
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "Page alert"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if let win = webView.window {
            alert.beginSheetModal(for: win) { _ in completionHandler() }
        } else {
            alert.runModal()
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "Confirm"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        if let win = webView.window {
            alert.beginSheetModal(for: win) { resp in completionHandler(resp == .alertFirstButtonReturn) }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "Prompt"
        alert.informativeText = prompt
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = defaultText ?? ""
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        if let win = webView.window {
            alert.beginSheetModal(for: win) { resp in
                completionHandler(resp == .alertFirstButtonReturn ? input.stringValue : nil)
            }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn ? input.stringValue : nil)
        }
    }

    // File upload <input type="file">
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let win = webView.window {
            panel.beginSheetModal(for: win) { resp in
                completionHandler(resp == .OK ? panel.urls : nil)
            }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Allow media access for \(origin.host)?"
        alert.informativeText = "This site is requesting access to your camera or microphone."
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        if let win = webView.window {
            alert.beginSheetModal(for: win) { resp in
                decisionHandler(resp == .alertSecondButtonReturn ? .grant : .deny)
            }
        } else {
            decisionHandler(.deny)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }

        if message.name == "kestrelWebMCP",
           let tool = body["tool"] as? [String: Any],
           let name = tool["name"] as? String {
            let desc = tool["description"] as? String ?? ""
            let origin = tool["origin"] as? String ?? ""
            if let idx = store?.tabs.firstIndex(where: { $0.id == tabID }) {
                let entry = WebMCPTool(name: name, description: desc, origin: origin)
                if !(store!.tabs[idx].webMCPTools.contains(where: { $0.name == name })) {
                    store?.tabs[idx].webMCPTools.append(entry)
                    store?.recordEvent(actor: "webmcp", action: "register_tool", target: name, status: "ok", detail: "Same-origin tool on \(origin)", tokens: 0, owasp: "ASI04")
                }
            }
            return
        }

        guard let type = body["type"] as? String else { return }
        if type == "viewChanged",
           let nextURL = body["url"] as? String {
            let rawTitle = body["title"] as? String
            let finalTitle = (store?.isPrivate == true && nextURL == "kestrel://start") ? "Private Tab" : rawTitle
            store?.updateTab(id: tabID, url: nextURL, title: finalTitle)
            actionHandler?.tabDidUpdate(tabID: tabID)
            return
        }
        switch type {
        case "ready": hydrateInternalDashboard()
        case "navigateCurrent":
            if let url = body["url"] as? String {
                load(urlString: url)
            }
        case "copyText":
            if let txt = body["text"] as? String {
                actionHandler?.copyToPasteboard(txt)
                sendFeedback(id: "agent-feedback", message: "Copied MCP configuration for Claude Code, Cursor, or Codex.", kind: "ok")
            }
        case "navigate":
            if let url = body["url"] as? String { actionHandler?.requestOpenNewTab(url: url) }
        case "switchSpace":
            if let sid = body["spaceId"] as? String,
               let match = store?.spaces.first(where: { $0.id.uuidString == sid || $0.name.lowercased() == sid.lowercased() }) {
                store?.switchSpace(id: match.id)
                actionHandler?.tabDidUpdate(tabID: tabID)
            }
        case "createSpace":
            if let name = body["name"] as? String {
                store?.createSpace(name: name, ephemeral: (body["ephemeral"] as? Bool) ?? false)
                hydrateInternalDashboard()
            }
        case "hibernateIdle":
            store?.hibernateIdleTabs(olderThan: 0)
            hydrateInternalDashboard()
        case "setHibernationMinutes":
            if let mins = body["minutes"] as? Int, mins >= 1 {
                store?.setHibernationMinutes(mins)
                sendFeedback(id: "omni-feedback", message: "Auto-hibernation set to \(mins) minutes.", kind: "ok")
            }
        case "killAllAgents":
            actionHandler?.triggerKillSwitch()
            hydrateInternalDashboard()
        case "checkShieldUrl":
            if let url = body["url"] as? String {
                let candidate = url.contains("://") ? url : "https://\(url)"
                let res = KestrelCoreBridge.checkShieldURL(url: candidate, sourceURL: "https://example.com", type: "script")
                let msg = res.blocked
                    ? "Blocked by adblock-rust (\(res.filter ?? "rule match")) in \(String(format: "%.1f", res.latency_us)) µs."
                    : "Allowed (\(String(format: "%.1f", res.latency_us)) µs)."
                sendFeedback(id: "shield-test-result", message: msg, kind: res.blocked ? "ok" : "warn")
            }
        case "reloadRules":
            if let rules = body["rules"] as? String {
                _ = KestrelCoreBridge.initShield(extraRules: rules, useDefaults: true)
                for line in rules.split(separator: "\n") {
                    _ = KestrelCoreBridge.filtersAppendCustom(String(line))
                }
                store?.compileContentRuleLists { [weak self] in
                    self?.hydrateInternalDashboard()
                    self?.sendFeedback(id: "rules-feedback", message: "Custom rules saved and compiled into WebKit slots.", kind: "ok")
                }
            }
        case "updateFilters":
            sendFeedback(id: "shield-test-result", message: "Downloading EasyList, EasyPrivacy, Peter Lowe, and uBO Annoyances…", kind: "warn")
            Task { @MainActor [weak self] in
                _ = await Task.detached(priority: .userInitiated) {
                    KestrelCoreBridge.filtersUpdateJSON()
                }.value
                self?.store?.compileContentRuleLists {
                    self?.hydrateInternalDashboard()
                    let s = KestrelCoreBridge.shieldStats()
                    self?.sendFeedback(id: "shield-test-result", message: "Filter packs updated: \(s.compiled_rule_count) rules across \(s.slot_count)/5 slots.", kind: "ok")
                }
            }
        case "zapRule":
            if let rule = body["rule"] as? String {
                _ = KestrelCoreBridge.filtersAppendCustom(rule)
                store?.recordEvent(actor: "zapper", action: "save_rule", target: rule, status: "ok", detail: "Persisted cosmetic rule to filters/custom.txt", tokens: 0, owasp: nil)
            }
        case "setPolicy":
            if let p = body["policy"] as? String, let policy = AgentPolicy(rawValue: p) {
                store?.setActivePolicy(policy)
                hydrateInternalDashboard()
            }
        case "verifyAudit":
            let v = KestrelCoreBridge.auditVerify()
            sendFeedback(id: "agent-feedback", message: v.valid ? "SHA-256 chain intact across \(v.entry_count) entries." : "Integrity error at \(v.broken_at_id ?? "unknown").", kind: v.valid ? "ok" : "err")
        case "evalCamel":
            let dec = KestrelCoreBridge.evaluateCamel(
                sessionID: "ui-test", profile: store?.activeSpace.policy.rawValue ?? "readonly",
                action: body["action"] as? String ?? "navigate",
                targetURL: body["url"] as? String ?? "",
                payload: "ui-eval", sourceOrigins: ["https://mail.google.com"],
                sensitivity: body["sensitivity"] as? String ?? "public"
            )
            let kind = dec.verdict == "allow" ? "ok" : (dec.requires_hitl ? "warn" : "err")
            sendFeedback(id: "camel-test-result", message: "\(dec.owasp_id.map { "[\($0)] " } ?? "")\(dec.reason)", kind: kind)
        case "runPool":
            let rawURLs = (body["urls"] as? String ?? "")
                .split(whereSeparator: { $0.isNewline || $0 == "," })
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            sendFeedback(id: "pool-result", message: "Running \(rawURLs.count) zero-paint workers (with visual fallback)…", kind: "warn")
            actionHandler?.requestRunBatch(urls: rawURLs, profile: store?.activeSpace.policy.rawValue ?? "agent_readonly") { [weak self] obj in
                let ok = obj["zero_paint_ok"] ?? 0
                let fb = obj["visual_fallbacks"] ?? 0
                let prom = obj["visual_promoted_count"] ?? 0
                let blk = obj["blocked_count"] ?? 0
                let tok = obj["total_tokens_est"] ?? 0
                let ms = obj["wall_time_ms"] ?? 0
                self?.sendFeedback(id: "pool-result", message: "Done in \(ms) ms: \(ok) zero-paint ok, \(fb) fallback (\(prom) promoted), \(blk) blocked, ~\(tok) tokens.", kind: "ok")
            }
        case "saveAIKey":
            if let providerRaw = body["provider"] as? String,
               let tier = AIProviderTier(rawValue: providerRaw),
               let key = body["apiKey"] as? String {
                let cleared = key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let ok = KestrelAI.saveKey(key, for: tier)
                let msg = ok
                    ? (cleared ? "Cleared \(tier.label) key from macOS Keychain." : "Saved \(tier.label) key in macOS Keychain.")
                    : "Keychain update failed."
                sendFeedback(id: "ai-feedback", message: msg, kind: ok ? "ok" : "err")
                hydrateInternalDashboard()
            }
        case "triageAI":
            let prompt = (body["prompt"] as? String) ?? "status"
            let tier = KestrelAI.preferredTier()
            KestrelAI.runPrompt(tier: tier, prompt: prompt) { [weak self] msg in
                Task { @MainActor in
                    self?.store?.recordEvent(actor: "ai", action: "ai_run", target: tier.rawValue, status: "ok", detail: String(msg.prefix(120)), tokens: max(1, msg.count / 4), owasp: nil)
                    self?.sendFeedback(id: "ai-feedback", message: "[\(tier.label)] \(String(msg.prefix(240)))", kind: "ok")
                }
            }
        case "exportVault":
            if let pass = body["passphrase"] as? String, let store {
                let pt = store.exportVaultPayloadJSON()
                sendFeedback(id: "vault-feedback", message: "Encrypting vault locally with PBKDF2-HMAC-SHA256 (600k rounds)…", kind: "warn")
                Task { @MainActor [weak self] in
                    let env = await Task.detached(priority: .userInitiated) {
                        KestrelCoreBridge.vaultEncrypt(plaintextJSON: pt, passphrase: pass)
                    }.value
                    if env.contains("\"error\"") {
                        self?.sendFeedback(id: "vault-feedback", message: env, kind: "err")
                    } else {
                        self?.actionHandler?.requestExportVault(plaintextJSON: env) { [weak self] msg, ok in
                            self?.sendFeedback(id: "vault-feedback", message: msg, kind: ok ? "ok" : "warn")
                        }
                    }
                }
            }
        case "auditManifest":
            if let man = body["manifest"] as? String, let res = KestrelCoreBridge.auditExtensionManifest(man) {
                let detail = res.warnings.isEmpty ? res.recommendation : res.warnings.joined(separator: " ")
                sendFeedback(id: "manifest-result", message: "\(res.name) (MV\(res.manifest_version)): \(detail)", kind: res.compatible ? "ok" : "err")
            }
        case "loadExtension":
            actionHandler?.requestLoadExtension { [weak self] msg in
                self?.sendFeedback(id: "manifest-result", message: msg, kind: "ok")
            }
        case "consoleLog":
            let lvl = body["level"] as? String ?? "warn"
            let msg = body["message"] as? String ?? ""
            let src = body["source"] as? String ?? ""
            store?.recordConsoleEvent(level: lvl, message: msg, source: src, tabID: tabID)
        case "devtoolsPickCoords":
            if let x = (body["x"] as? NSNumber)?.intValue,
               let y = (body["y"] as? NSNumber)?.intValue {
                actionHandler?.requestInspectElement(tabID: tabID, x: x, y: y)
            }
        case "devtoolsPickerCancelled":
            actionHandler?.devtoolsPickerCancelled(tabID: tabID)
        case "networkEvent":
            guard message.frameInfo.isMainFrame,
                  let normalized = Self.normalizeNetworkEvent(body) else { return }
            store?.recordNetworkEvent(
                url: normalized.url,
                method: normalized.method,
                status: normalized.status,
                source: normalized.source,
                detail: ""
            )
        case "enableShieldHost":
            if let host = body["host"] as? String {
                store?.enableShieldForHost(host)
                hydrateInternalDashboard()
            }
        case "editSpaceIdentity":
            if let sid = body["spaceId"] as? String,
               let match = store?.spaces.first(where: { $0.id.uuidString == sid || $0.name.lowercased() == sid.lowercased() }) {
                actionHandler?.requestEditSpaceIdentity(space: match)
            }
        case "importBrowser":
            if let bid = body["browserId"] as? String {
                sendFeedback(id: "import-feedback", message: "Reading local \(bid) profile offline…", kind: "warn")
                Task { @MainActor [weak self] in
                    let res = await Task.detached(priority: .userInitiated) {
                        KestrelCoreBridge.runImport(browserID: bid)
                    }.value
                    guard let self, let res else { return }
                    self.store?.applyImportedData(res)
                    self.sendFeedback(id: "import-feedback", message: "\(res.note) (0 outbound bytes).", kind: "ok")
                    self.hydrateInternalDashboard()
                }
            }
        default:
            break
        }
    }

    /// Validates and sanitizes status-only fetch/XHR events from the page before storing them.
    nonisolated static func normalizeNetworkEvent(_ body: [String: Any]) -> (url: String, method: String, status: String, source: String)? {
        guard let rawURL = body["url"] as? String, !rawURL.isEmpty else { return nil }
        let sanitized = AgentEngine.sanitizeDeltaURL(rawURL)
        guard let parsed = URL(string: sanitized),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty else {
            return nil
        }
        let rawMethod = ((body["method"] as? String) ?? "GET").uppercased()
        let allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
        let method = allowedMethods.contains(rawMethod) ? rawMethod : "OTHER"

        let rawStatus = ((body["status"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let status: String
        if let code = Int(rawStatus), (100...599).contains(code) {
            status = String(code)
        } else if rawStatus == "aborted" || rawStatus == "network_error" {
            status = rawStatus
        } else {
            status = "network_error"
        }

        let rawSource = ((body["source"] as? String) ?? "").lowercased()
        let source = (rawSource == "xhr") ? "xhr" : "fetch"
        return (url: String(sanitized.prefix(512)), method: method, status: status, source: source)
    }

    // MARK: - Lightweight DevTools Bridge (isolated `kestrel-devtools` content world)

    private func evalStringInWorld(_ js: String, world: WKContentWorld) async throws -> String? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String?, Error>) in
            webView.evaluateJavaScript(js, in: nil, in: world) { result in
                switch result {
                case .success(let val):
                    cont.resume(returning: val as? String ?? String(describing: val))
                case .failure(let err):
                    cont.resume(throwing: err)
                }
            }
        }
    }

    func startElementPicker() {
        webView.evaluateJavaScript(DevToolsScripts.startPickerJS, in: nil, in: devtoolsWorld)
    }

    func stopElementPicker() {
        webView.evaluateJavaScript(DevToolsScripts.stopPickerJS, in: nil, in: devtoolsWorld)
    }

    func inspectElement(x: Int? = nil, y: Int? = nil, nodeId: Int? = nil, includeAllStyles: Bool = false) async -> DevToolsInspectedElement? {
        let js = DevToolsScripts.inspectJS(x: x, y: y, nodeId: nodeId, includeAllStyles: includeAllStyles)
        guard let raw = (try? await evalStringInWorld(js, world: devtoolsWorld)),
              let data = raw.data(using: .utf8) else {
            return nil
        }
        return KestrelCoreBridge.decodeJSON(DevToolsInspectedElement.self, data: data)
    }

    func highlightNode(_ nodeId: Int) {
        webView.evaluateJavaScript(DevToolsScripts.highlightNodeJS(nodeId: nodeId), in: nil, in: devtoolsWorld)
    }

    func scrollNodeIntoView(_ nodeId: Int) {
        webView.evaluateJavaScript(DevToolsScripts.scrollIntoViewJS(nodeId: nodeId), in: nil, in: devtoolsWorld)
    }

    func hideNode(_ nodeId: Int) async -> String? {
        guard let rule = (try? await evalStringInWorld(DevToolsScripts.hideNodeJS(nodeId: nodeId), world: devtoolsWorld)),
              !rule.isEmpty, rule != "<null>" else { return nil }
        if rule.contains("##") {
            _ = KestrelCoreBridge.filtersAppendCustom(rule)
            store?.recordEvent(actor: "devtools", action: "hide_element", target: rule, status: "ok", detail: "Persisted cosmetic rule via DevTools", tokens: 0, owasp: nil)
        }
        return rule
    }

    func attachVerboseConsoleHook() {
        webView.evaluateJavaScript(DevToolsScripts.attachVerboseConsoleJS, in: nil, in: .page)
    }

    func detachVerboseConsoleHook() {
        webView.evaluateJavaScript(DevToolsScripts.detachVerboseConsoleJS, in: nil, in: .page)
    }

    func evalConsoleExpression(_ expression: String) async -> (value: String, isError: Bool) {
        let js = DevToolsScripts.evalConsoleExpressionJS(expression)
        do {
            guard let jsonStr = try await evalStringInWorld(js, world: .page),
                  let data = jsonStr.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return ("undefined", false)
            }
            let val = (obj["value"] as? String) ?? "undefined"
            let isErr = (obj["isError"] as? Bool) ?? false
            return (val, isErr)
        } catch {
            return (error.localizedDescription, true)
        }
    }

    func fetchResourceSnapshot() async -> [DevToolsResourceEntry] {
        guard let raw = (try? await evalStringInWorld(DevToolsScripts.resourceSnapshotJS, world: devtoolsWorld)),
              let data = raw.data(using: .utf8) else {
            return []
        }
        return KestrelCoreBridge.decodeJSON([DevToolsResourceEntry].self, data: data) ?? []
    }

    func fetchPageSnapshot() async -> DevToolsPageSnapshot? {
        guard let raw = (try? await evalStringInWorld(DevToolsScripts.pageSnapshotJS, world: devtoolsWorld)),
              let data = raw.data(using: .utf8) else {
            return nil
        }
        return KestrelCoreBridge.decodeJSON(DevToolsPageSnapshot.self, data: data)
    }

    func fetchViewSourceHTML() async -> String {
        (try? await evalStringInWorld(DevToolsScripts.viewSourceJS, world: devtoolsWorld)) ?? ""
    }

    private func sendFeedback(id: String, message: String, kind: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [id, message, kind]),
              let arr = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("(() => { const a = \(arr); window.__kestrelFeedback && window.__kestrelFeedback(a[0], a[1], a[2]); })();")
    }
}

@MainActor
protocol TabHostActionDelegate: AnyObject {
    func tabDidUpdate(tabID: UUID)
    func tabProgressChanged(tabID: UUID, progress: Double)
    func requestOpenNewTab(url: String)
    func requestOpenChildTab(url: String, parentID: UUID)
    func requestCreatePopupWebView(configuration: WKWebViewConfiguration, url: String, parentID: UUID) -> WKWebView?
    func requestPeek(url: URL)
    func requestEditSpaceIdentity(space: SpaceModel)
    func extensionCatalogPayload() -> [[String: Any]]
    func requestLoadExtension(completion: @escaping @MainActor (String) -> Void)
    func requestRunBatch(urls: [String], profile: String, completion: @escaping @MainActor ([String: Any]) -> Void)
    func requestExportVault(plaintextJSON: String, completion: @escaping @MainActor (String, Bool) -> Void)
    func suggestNativeApp(appName: String, url: URL)
    func activeAgentCount() -> Int
    func triggerKillSwitch()
    func copyToPasteboard(_ text: String)
    func requestInspectElement(tabID: UUID, x: Int, y: Int)
    func devtoolsPickerCancelled(tabID: UUID)
    func requestViewPageSource(tabID: UUID)
}
