import AppKit
import Network
import Security
import WebKit

/// Breaks the WebKit-to-host IPC cost for internal `kestrel://` dashboards by caching
/// validated static asset bytes in memory (total bundle payload is ~136 KB).
private final class StaticAssetCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]
    private let maxEntries = 32

    func data(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    func set(_ data: Data, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        if entries.count >= maxEntries && entries[key] == nil {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = data
    }
}

/// Custom `kestrel://` URL scheme handler serving Taste-Skill 2.6 internal workspace assets
/// including `kestrel://start` and `kestrel://webmcp-demo`.
final class KestrelSchemeHandler: NSObject, WKURLSchemeHandler {
    private let webRoot: URL
    private let canonicalRootPath: String
    private static let assetCache = StaticAssetCache()

    override init() {
        let root: URL
        if let bundleRes = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: bundleRes.appendingPathComponent("index.html").path) {
            root = bundleRes
        } else {
            root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/web")
        }
        self.webRoot = root
        self.canonicalRootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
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
        } else if rel.isEmpty || ["start", "shields", "downloads", "bookmarks", "history", "data", "privacy", "storage", "profiles", "agents", "extensions", "import", "settings"].contains(rel) {
            rel = "index.html"
        }
        let fileURL = webRoot.appendingPathComponent(rel).standardizedFileURL.resolvingSymlinksInPath()
        guard fileURL.path.hasPrefix(canonicalRootPath + "/") else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let cacheKey = fileURL.path
        let data: Data
        if let cached = Self.assetCache.data(forKey: cacheKey) {
            data = cached
        } else if let loaded = try? Data(contentsOf: fileURL) {
            Self.assetCache.set(loaded, forKey: cacheKey)
            data = loaded
        } else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime: String
        switch fileURL.pathExtension.lowercased() {
        case "html": mime = "text/html; charset=utf-8"
        case "css": mime = "text/css; charset=utf-8"
        case "js": mime = "application/javascript; charset=utf-8"
        case "txt": mime = "text/plain; charset=utf-8"
        case "svg": mime = "image/svg+xml; charset=utf-8"
        case "woff2": mime = "font/woff2"
        default: mime = "application/octet-stream"
        }
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": String(data.count),
            "X-Content-Type-Options": "nosniff",
            "Content-Security-Policy": "default-src 'self' kestrel:; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; connect-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
        ]
        if let httpResp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(httpResp)
        } else {
            let resp = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
            urlSchemeTask.didReceive(resp)
        }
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

/// Bounded FIFO tracker for per-frame HTML5 media playback state and iframe references.
@MainActor
struct MediaFrameTracker {
    nonisolated static let maxFrames = 16
    struct Entry {
        let key: String
        var playing: Bool
        var frameInfo: WKFrameInfo?
    }

    private(set) var entries: [Entry] = []

    mutating func update(key: String, playing: Bool, frameInfo: WKFrameInfo? = nil) -> Bool {
        if let idx = entries.firstIndex(where: { $0.key == key }) {
            entries[idx].playing = playing
            if let frameInfo { entries[idx].frameInfo = frameInfo }
        } else {
            if entries.count >= Self.maxFrames {
                entries.removeFirst()
            }
            entries.append(Entry(key: key, playing: playing, frameInfo: frameInfo))
        }
        return isAnyPlaying
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: true)
    }

    var isAnyPlaying: Bool {
        entries.contains(where: \.playing)
    }

    var nonMainFrames: [WKFrameInfo] {
        entries.compactMap { entry in
            guard let info = entry.frameInfo, !info.isMainFrame else { return nil }
            return info
        }
    }
}

/// Wraps Apple's immutable SecTrust reference to evaluate TLS trust off @MainActor.
private final class SendableTrustBox: @unchecked Sendable {
    let trust: SecTrust
    init(_ trust: SecTrust) { self.trust = trust }
}

private struct TLSEvaluationResult: Sendable {
    let isValid: Bool
    let summary: SiteCertificateSummary?
    let errorReason: String?
}

/// Lightweight compatibility policies for real-time social, messaging, and streaming web apps.
enum SocialMediaCompat {
    /// Hosts that rely on live WebSocket keepalives, WebRTC voice/stage sessions, or incoming
    /// call chimes where aggressive background JS timer throttling degrades functionality.
    private nonisolated static let unthrottledHosts: Set<String> = [
        "web.whatsapp.com",
        "discord.com",
        "app.slack.com",
        "web.telegram.org",
        "messenger.com",
        "www.messenger.com",
        "teams.microsoft.com",
        "meet.google.com",
        "twitch.tv",
        "www.twitch.tv",
        "music.youtube.com",
        "open.spotify.com",
    ]

    nonisolated static func shouldAvoidTimerThrottle(urlString: String) -> Bool {
        guard let host = URL(string: urlString)?.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return unthrottledHosts.contains(host) || host.hasSuffix(".slack.com")
    }

    nonisolated static func isAllowedExternalContactScheme(_ scheme: String?) -> Bool {
        guard let s = scheme?.lowercased() else { return false }
        return s == "mailto" || s == "tel" || s == "sms"
    }

    nonisolated static func shouldOpenExternalContactLink(
        scheme: String?,
        isUserLinkActivation: Bool,
        isAgentOwned: Bool,
        isLockdown: Bool
    ) -> Bool {
        isUserLinkActivation
            && !isAgentOwned
            && !isLockdown
            && isAllowedExternalContactScheme(scheme)
    }
}

/// Lightweight fixed-window rate limiter enforced natively in `TabRPCDispatcher`
/// so untrusted `.page` scripts cannot bypass JS-side caps via direct `messageHandlers` calls.
struct FixedWindowRateLimiter {
    let windowSeconds: TimeInterval
    let maxPerWindow: Int
    private var windowStart: Date = .distantPast
    private var count: Int = 0

    init(windowSeconds: TimeInterval = 1.0, maxPerWindow: Int) {
        self.windowSeconds = windowSeconds
        self.maxPerWindow = max(1, maxPerWindow)
    }

    mutating func allow(cost: Int = 1, now: Date = Date()) -> Int {
        guard cost > 0 else { return 0 }
        if now.timeIntervalSince(windowStart) >= windowSeconds {
            windowStart = now
            count = 0
        }
        let remaining = max(0, maxPerWindow - count)
        let granted = min(cost, remaining)
        count += granted
        return granted
    }
}

/// Manages a single tab's WKWebView with 3-layer adblock, W3C WebMCP, Shift+Click Peek,
/// Widevine native-app fallback, JS dialogs, file uploads, downloads, error pages, and Lockdown mode.
@MainActor
final class TabWebViewHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    struct TLSEndpoint: Equatable, Sendable {
        let host: String
        let port: Int

        nonisolated static func from(url: URL?) -> TLSEndpoint? {
            guard let url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !rawHost.isEmpty else {
                return nil
            }
            let defaultPort = (scheme == "https") ? 443 : 80
            return TLSEndpoint(host: rawHost, port: url.port ?? defaultPort)
        }

        nonisolated static func fromChallenge(host: String, port: Int) -> TLSEndpoint? {
            let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !clean.isEmpty else { return nil }
            return TLSEndpoint(host: clean, port: port > 0 ? port : 443)
        }

        nonisolated var httpsURLString: String {
            let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            return port == 443 ? "https://\(formattedHost)/" : "https://\(formattedHost):\(port)/"
        }
    }

    nonisolated static func isTLSCertificateError(_ error: NSError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        switch error.code {
        case NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid,
             NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired,
             NSURLErrorSecureConnectionFailed:
            return true
        default:
            return false
        }
    }

    nonisolated private static func evaluateTrustOffMain(
        _ trustBox: SendableTrustBox,
        host: String
    ) -> TLSEvaluationResult {
        var cfError: CFError?
        let isValid = SecTrustEvaluateWithError(trustBox.trust, &cfError)
        if isValid {
            let summary = SiteCertificateSummary.extract(from: trustBox.trust, isTrusted: true, errorReason: nil)
            return TLSEvaluationResult(isValid: true, summary: summary, errorReason: nil)
        }
        let reason = SiteInfoSnapshot.classifyTLSError(cfError)
        let summary = SiteCertificateSummary.extract(from: trustBox.trust, isTrusted: false, errorReason: reason)
            ?? SiteCertificateSummary(subject: host, issuer: nil, isTrusted: false, errorReason: reason)
        return TLSEvaluationResult(isValid: false, summary: summary, errorReason: reason)
    }

    static let cachedScriptletJS: String = {
        KestrelCoreBridge.cosmeticResources(for: "https://www.youtube.com").scriptlet_js
    }()

    let tabID: UUID
    let webView: KestrelWebView
    weak var store: BrowserStore?
    weak var actionHandler: TabHostActionDelegate?
    private let schemeHandler = KestrelSchemeHandler()
    private let shieldWorld = WKContentWorld.world(name: "kestrel-shield")
    private let devtoolsWorld = WKContentWorld.world(name: "kestrel-devtools")
    private let autofillWorld = WKContentWorld.world(name: "kestrel-autofill")
    private var progressObservation: NSKeyValueObservation?
    private var fullscreenObservation: NSKeyValueObservation?
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var isCurrentlyLoading = false
    private var hasCompletedAnyLoad = false
    private var lastLoadSucceeded = false
    private var lastCrashAt: Date?
    private(set) var lastFailedURL: String?
    private static let maxTrackedTLSHosts = 16
    private static let tlsInterstitialTTL: TimeInterval = 3.0
    private var tlsCertificatesByHost: [String: SiteCertificateSummary] = [:]
    private var tlsCertificateOrder: [String] = []
    private var pendingMainFrameEndpoint: TLSEndpoint?
    private var pendingInternalLoadURL: String?
    private var lastMainFrameMIMEType: String?
    private var lastMainFrameMIMEURL: URL?
    private(set) var lastMainFrameResponseHeaders: DevToolsResponseHeaders?
    private var lastTLSInterstitial: (endpoint: TLSEndpoint, expiresAt: Date)?
    static let mediaStateMinInterval: TimeInterval = 0.15
    private var mediaFrameTracker = MediaFrameTracker()
    private var lastMediaStateEmitAt: Date = .distantPast
    private var pendingMediaPlaying: Bool?
    private var mediaStateTrailingTask: Task<Void, Never>?
    private(set) var lastAppliedShieldEnabled: Bool?
    private(set) var lastAppliedRuleListsVersion: Int = -1
    var consoleRateLimiter = FixedWindowRateLimiter(windowSeconds: 1.0, maxPerWindow: 15)
    var networkEventRateLimiter = FixedWindowRateLimiter(windowSeconds: 1.0, maxPerWindow: 60)
    static let passkeyHintCooldown: TimeInterval = 30.0
    var lastPasskeyHintByOrigin: [String: Date] = [:]
    private var loadWaiters: [(id: UUID, timeout: Task<Void, Never>, cont: CheckedContinuation<Bool, Never>)] = []

    nonisolated static func shouldAutoRetryCrash(
        lastCrashAt: Date?,
        now: Date = Date(),
        cooldownSeconds: TimeInterval = 10
    ) -> Bool {
        guard let lastCrashAt else { return true }
        return now.timeIntervalSince(lastCrashAt) > cooldownSeconds
    }

    nonisolated static func observedTitleUpdate(rawTitle: String?, currentURL: String?) -> String? {
        guard let rawTitle, !rawTitle.isEmpty,
              let currentURL, !currentURL.isEmpty,
              currentURL != "about:blank",
              !currentURL.hasPrefix("kestrel://") else {
            return nil
        }
        return rawTitle
    }

    nonisolated static func observedURLUpdate(rawURL: String?) -> String? {
        guard let rawURL, !rawURL.isEmpty,
              rawURL != "about:blank",
              !rawURL.hasPrefix("kestrel://") else {
            return nil
        }
        return rawURL
    }

    func teardown() {
        progressObservation?.invalidate()
        progressObservation = nil
        fullscreenObservation?.invalidate()
        fullscreenObservation = nil
        titleObservation?.invalidate()
        titleObservation = nil
        urlObservation?.invalidate()
        urlObservation = nil
        resetActiveMediaFrames()
        cancelPendingLoadWaiters()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "kestrel")
        ucc.removeScriptMessageHandler(forName: "kestrelWebMCP")
        ucc.removeScriptMessageHandler(forName: "kestrelAutofill", contentWorld: autofillWorld)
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
        pendingInternalLoadURL = nil
        store?.setTabLoading(id: tabID, isLoading: false)
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for w in waiters {
            w.timeout.cancel()
            w.cont.resume(returning: false)
        }
    }

    private func resolveAllLoadWaiters(succeeded: Bool) {
        isCurrentlyLoading = false
        pendingInternalLoadURL = nil
        hasCompletedAnyLoad = true
        lastLoadSucceeded = succeeded
        store?.setTabLoading(id: tabID, isLoading: false)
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

        let isPopupConfig = (existingConfig != nil)
        let config = existingConfig ?? WKWebViewConfiguration()
        if !isPopupConfig {
            if let ctxID = tab.browserContextID, !ctxID.isEmpty, ctxID != "kestrel-default-context" {
                config.websiteDataStore = store.dataStore(forContextID: ctxID)
            } else {
                config.websiteDataStore = store.dataStore(for: space)
            }
        }
        // WebKit clones the opener's WKWebViewConfiguration for window.open() / target="_blank"
        // popups with `kestrel` already registered. Re-registering throws an uncatchable Obj-C
        // NSInvalidArgumentException (SIGABRT).
        if config.urlSchemeHandler(forURLScheme: "kestrel") == nil {
            config.setURLSchemeHandler(schemeHandler, forURLScheme: "kestrel")
        }
        if isPopupConfig {
            // Popup configs share WKUserContentController and WKPreferences with their opener.
            // Give the popup its own controller & webpage prefs so handlers, rules, and teardown
            // never clobber the opener tab. (WKWebpagePreferences does not conform to NSCopying.)
            config.userContentController = WKUserContentController()
            let freshPrefs = WKWebpagePreferences()
            if let existingPrefs = config.defaultWebpagePreferences {
                freshPrefs.preferredContentMode = existingPrefs.preferredContentMode
                freshPrefs.allowsContentJavaScript = existingPrefs.allowsContentJavaScript
                freshPrefs.isLockdownModeEnabled = existingPrefs.isLockdownModeEnabled
                freshPrefs.preferredHTTPSNavigationPolicy = existingPrefs.preferredHTTPSNavigationPolicy
            }
            config.defaultWebpagePreferences = freshPrefs
        }
        if (config.applicationNameForUserAgent ?? "").isEmpty {
            config.applicationNameForUserAgent = KestrelUserAgent.applicationNameForUserAgent
        }
        if !isPopupConfig {
            // Throttle background JS timers/rendering on standard human tabs to cut idle CPU & battery use;
            // keep agent-owned and real-time messaging/streaming tabs unthrottled so waits, WebSockets,
            // WebRTC voice, and incoming call chimes don't stall.
            let unthrottled = tab.isAgentOwned || SocialMediaCompat.shouldAvoidTimerThrottle(urlString: tab.urlString)
            config.preferences.inactiveSchedulingPolicy = unthrottled ? .none : .throttle
            config.preferences.isElementFullscreenEnabled = true
            config.preferences.isSiteSpecificQuirksModeEnabled = true
            config.allowsAirPlayForMediaPlayback = true
            config.allowsInlinePredictions = true
        }
        let initialHost = URL(string: tab.urlString)?.host
        let initialCustom = store.siteCustomization(forHost: initialHost)
        config.defaultWebpagePreferences.allowsContentJavaScript = !(tab.isLockdown || initialCustom.blockJS)
        if !isPopupConfig, !space.isEphemeral, tab.browserContextID == nil, !store.forceEphemeralStores, #available(macOS 15.4, *),
           let extCtrl = webExtensionController as? WKWebExtensionController {
            config.webExtensionController = extCtrl
        }

        self.webView = KestrelWebView(frame: .zero, configuration: config)
        super.init()

        // Keep DevTools self-contained inside Kestrel; never expose tabs to Safari Web Inspector.
        webView.isInspectable = false
        webView.onCopyCleanLink = { [weak self] x, y in
            guard let self else { return }
            let js = KestrelWebScripts.linkURLAtPointJS(x: x, y: y)
            self.webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let raw = result as? String, !raw.isEmpty else { return }
                let cleaned = KestrelCoreBridge.cleanTracking(raw)
                Task { @MainActor in
                    guard let self else { return }
                    self.actionHandler?.copyToPasteboard(cleaned)
                    self.store?.recordEvent(
                        actor: "shield",
                        action: "copy_clean_link",
                        target: cleaned,
                        status: "ok",
                        detail: "Copied tracking-stripped link",
                        tokens: 0,
                        owasp: nil
                    )
                }
            }
        }
        webView.onDownloadImage = { [weak self] x, y in
            guard let self else { return }
            let js = KestrelWebScripts.imageURLAtPointJS(x: x, y: y)
            self.webView.evaluateJavaScript(js) { [weak self] result, error in
                guard let self else { return }
                let jsText = result as? String
                let errDetail = error.map { err -> String in
                    let ns = err as NSError
                    let msg = ns.userInfo["WKJavaScriptExceptionMessage"] as? String
                    return msg ?? ns.localizedDescription
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let resolved = Self.resolveImageDownloadCandidate(
                        jsResult: jsText,
                        jsError: errDetail,
                        mainFrameURL: self.lastMainFrameMIMEURL,
                        mainFrameMIMEType: self.lastMainFrameMIMEType,
                        pageURL: self.webView.url
                    )
                    self.startImageDownload(rawURL: resolved.url, fallbackReason: resolved.errorDetail)
                }
            }
        }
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
        let shieldOn = store.isShieldEnabled(for: host)
        self.lastAppliedShieldEnabled = shieldOn
        self.lastAppliedRuleListsVersion = store.compiledRuleListsVersion
        let rules = shieldOn ? store.compiledRuleLists : []
        let tzID = SpaceTimezonePolicy.validatedIdentifier(space.timezone)
        let enableAutofillObserver = !store.isPrivate && !tab.isAgentOwned
        Self.attachScripts(
            to: config.userContentController,
            handler: self,
            ruleLists: rules,
            shieldWorld: shieldWorld,
            timezoneIdentifier: tzID,
            autofillWorld: enableAutofillObserver ? autofillWorld : nil
        )
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.wantsLayer = true
        webView.underPageBackgroundColor = KestrelTheme.ground
        if let ua = space.userAgentOverride, !ua.isEmpty {
            webView.customUserAgent = ua
        }
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let id = self.tabID
            Task { @MainActor in
                let progress = wv.estimatedProgress
                let loading = wv.isLoading && progress < 1.0 && !(wv.url?.absoluteString.hasPrefix("kestrel://") ?? false)
                self.store?.setTabLoading(id: id, isLoading: loading)
                self.actionHandler?.tabProgressChanged(tabID: id, progress: progress)
            }
        }
        fullscreenObservation = webView.observe(\.fullscreenState, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let id = self.tabID
            Task { @MainActor in
                self.actionHandler?.tabNativeFullscreenStateChanged(tabID: id, state: wv.fullscreenState)
            }
        }
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let id = self.tabID
            Task { @MainActor [weak self] in
                guard let self,
                      let title = Self.observedTitleUpdate(rawTitle: wv.title, currentURL: wv.url?.absoluteString) else {
                    return
                }
                self.store?.updateTab(id: id, title: title)
            }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let id = self.tabID
            Task { @MainActor [weak self] in
                guard let self,
                      let urlString = Self.observedURLUpdate(rawURL: wv.url?.absoluteString) else {
                    return
                }
                self.store?.updateTab(id: id, url: urlString)
            }
        }
    }

    func applyShieldRules(enabled: Bool, ruleLists: [WKContentRuleList], version: Int? = nil) {
        lastAppliedShieldEnabled = enabled
        if let version {
            lastAppliedRuleListsVersion = version
        }
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if enabled {
            for list in ruleLists { controller.add(list) }
        }
    }

    private func reconcileShieldAndSchedulingPolicy(for url: URL?) {
        guard let store else { return }
        let desiredShield = store.isShieldEnabled(for: url?.host)
        if lastAppliedShieldEnabled != desiredShield || lastAppliedRuleListsVersion != store.compiledRuleListsVersion {
            applyShieldRules(enabled: desiredShield, ruleLists: store.compiledRuleLists, version: store.compiledRuleListsVersion)
        }
        let isAgent = store.tabs.first(where: { $0.id == tabID })?.isAgentOwned ?? false
        let urlString = url?.absoluteString ?? ""
        let unthrottled = isAgent || SocialMediaCompat.shouldAvoidTimerThrottle(urlString: urlString)
        let desiredPolicy: WKPreferences.InactiveSchedulingPolicy = unthrottled ? .none : .throttle
        if webView.configuration.preferences.inactiveSchedulingPolicy != desiredPolicy {
            webView.configuration.preferences.inactiveSchedulingPolicy = desiredPolicy
        }
    }

    static func attachScripts(
        to controller: WKUserContentController,
        handler: WKScriptMessageHandler,
        ruleLists: [WKContentRuleList],
        shieldWorld: WKContentWorld,
        timezoneIdentifier: String? = nil,
        autofillWorld: WKContentWorld? = nil,
        passkeyShimEnabled: Bool = !KestrelPasskeySupport.hasBrowserPasskeyEntitlement
    ) {
        controller.removeAllUserScripts()
        controller.removeAllContentRuleLists()
        controller.removeScriptMessageHandler(forName: "kestrel")
        controller.removeScriptMessageHandler(forName: "kestrelWebMCP")
        if let autofillWorld {
            controller.removeScriptMessageHandler(forName: "kestrelAutofill", contentWorld: autofillWorld)
        }

        let weakHandler = WeakScriptMessageHandler(handler)
        controller.add(weakHandler, name: "kestrel")
        controller.add(weakHandler, name: "kestrelWebMCP")
        for list in ruleLists { controller.add(list) }

        // Scope YouTube scriptlets strictly to YouTube hosts (never execute them on unrelated origins).
        let guardedScriptlet = "if (location.protocol !== 'kestrel:' && /(^|\\.)youtube\\.com$/i.test(location.hostname)) {\n\(Self.cachedScriptletJS)\n}"
        controller.addUserScript(WKUserScript(source: guardedScriptlet, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: shieldWorld))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.webMCPBridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.consoleCaptureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.networkCaptureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.elementFullscreenBridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        controller.addUserScript(WKUserScript(source: KestrelWebScripts.mediaObserverJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        if passkeyShimEnabled {
            controller.addUserScript(WKUserScript(source: KestrelWebScripts.passkeyCapabilityShimJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        }
        if let tzID = SpaceTimezonePolicy.validatedIdentifier(timezoneIdentifier) {
            controller.addUserScript(WKUserScript(source: KestrelWebScripts.timezoneOverrideJS(identifier: tzID), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        }
        if let autofillWorld {
            controller.add(weakHandler, contentWorld: autofillWorld, name: "kestrelAutofill")
            controller.addUserScript(WKUserScript(source: KeychainAutofill.savePromptObserverJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: autofillWorld))
        }
    }

    func setMediaMuted(_ muted: Bool) {
        let js = KestrelWebScripts.setMediaMutedJS(muted)
        webView.evaluateJavaScript(js, in: nil, in: .page) { _ in }
        for frameInfo in mediaFrameTracker.nonMainFrames {
            webView.evaluateJavaScript(js, in: frameInfo, in: .page) { _ in }
        }
    }

    func applyMuteIfNeeded(to frameInfo: WKFrameInfo) {
        guard store?.tabs.first(where: { $0.id == tabID })?.isMuted == true else { return }
        let target: WKFrameInfo? = frameInfo.isMainFrame ? nil : frameInfo
        webView.evaluateJavaScript(KestrelWebScripts.setMediaMutedJS(true), in: target, in: .page) { _ in }
    }

    func pauseAllMedia() {
        webView.pauseAllMediaPlayback { [weak self] in
            guard let self else { return }
            self.resetActiveMediaFrames()
            self.store?.setTabMediaState(id: self.tabID, isPlaying: false)
        }
    }

    func recordMediaFrameState(key: String, playing: Bool, frameInfo: WKFrameInfo? = nil) -> Bool {
        mediaFrameTracker.update(key: key, playing: playing, frameInfo: frameInfo)
    }

    func scheduleMediaStateCommit(anyPlaying: Bool) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastMediaStateEmitAt)
        if elapsed >= Self.mediaStateMinInterval {
            mediaStateTrailingTask?.cancel()
            mediaStateTrailingTask = nil
            pendingMediaPlaying = nil
            lastMediaStateEmitAt = now
            store?.setTabMediaState(id: tabID, isPlaying: anyPlaying)
            return
        }
        pendingMediaPlaying = anyPlaying
        guard mediaStateTrailingTask == nil else { return }
        let remaining = max(0.01, Self.mediaStateMinInterval - elapsed)
        mediaStateTrailingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.mediaStateTrailingTask = nil
            if let finalPlaying = self.pendingMediaPlaying {
                self.pendingMediaPlaying = nil
                self.lastMediaStateEmitAt = Date()
                self.store?.setTabMediaState(id: self.tabID, isPlaying: finalPlaying)
            }
        }
    }

    func resetActiveMediaFrames() {
        mediaStateTrailingTask?.cancel()
        mediaStateTrailingTask = nil
        pendingMediaPlaying = nil
        mediaFrameTracker.removeAll()
    }

    func exitElementFullscreenInJS() {
        webView.evaluateJavaScript("window.__kestrelApplyFullscreenExit && window.__kestrelApplyFullscreenExit();")
    }

    func notifyFullscreenResizeInJS() {
        webView.evaluateJavaScript("window.__kestrelNotifyFullscreenResize && window.__kestrelNotifyFullscreenResize();")
    }

    func load(urlString: String) {
        lastFailedURL = nil
        let resolved = store?.searchEngine.resolve(input: urlString) ?? SearchEngineConfig().resolve(input: urlString)
        let validation = KestrelCoreBridge.validateURL(resolved, profile: "human")
        guard validation.allowed, let norm = validation.normalized_url else {
            store?.recordEvent(actor: "url_guard", action: "block_nav", target: resolved, status: "blocked", detail: validation.reason ?? "Unsafe URL", tokens: 0, owasp: validation.owasp_id)
            renderErrorPage(title: "Navigation blocked", detail: validation.reason ?? "Unsafe URL scheme or authority component.", failedURL: resolved)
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
        // Handle same-document kestrel:// fragment switches via JS hashchange instead of
        // calling webView.load() (custom-scheme fragment loads can stall didFinish / leave
        // the active panel stuck on the previous view).
        if url.scheme?.lowercased() == "kestrel",
           let current = webView.url,
           current.scheme?.lowercased() == "kestrel",
           current.host?.lowercased() == url.host?.lowercased(),
           current.path == url.path {
            let frag = url.fragment ?? ""
            let fragJSON = (try? JSONSerialization.data(withJSONObject: [frag]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
            let js = """
            (() => {
              const f = (\(fragJSON))[0];
              if (f) {
                const target = '#' + f;
                if (location.hash === target) {
                  window.dispatchEvent(new HashChangeEvent('hashchange'));
                } else {
                  location.hash = target;
                }
              } else {
                if (history && history.replaceState) history.replaceState(null, '', location.pathname);
                window.dispatchEvent(new HashChangeEvent('hashchange'));
              }
            })()
            """
            let nextTitle = Self.internalDashboardTitle(for: url.absoluteString, isPrivate: store?.isPrivate == true)
            pendingInternalLoadURL = nil
            store?.updateTab(id: tabID, url: url.absoluteString, title: nextTitle)
            actionHandler?.tabDidUpdate(tabID: tabID)
            webView.evaluateJavaScript(js, completionHandler: nil)
            resolveAllLoadWaiters(succeeded: true)
            return
        }
        pendingMainFrameEndpoint = TLSEndpoint.from(url: url)
        pendingInternalLoadURL = url.scheme?.lowercased() == "kestrel" ? url.absoluteString : nil
        lastTLSInterstitial = nil
        isCurrentlyLoading = true
        hasCompletedAnyLoad = false
        if !url.absoluteString.hasPrefix("kestrel://") {
            store?.setTabLoading(id: tabID, isLoading: true)
        }
        webView.load(URLRequest(url: url))
    }

    private func renderErrorPage(title: String, detail: String, failedURL: String) {
        resolveAllLoadWaiters(succeeded: false)
        let safeReloadURL = BookmarksStore.validateHTTPURL(failedURL)?.normalized
        lastFailedURL = safeReloadURL
        let trimmedFailed = failedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let showFailedURL = !trimmedFailed.isEmpty && trimmedFailed != "about:blank"
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&#39;")
        }
        let failedLine = showFailedURL ? "<p class=\"muted\"><code>\(esc(trimmedFailed))</code></p>" : ""
        let reloadLink = safeReloadURL.map { "<a class=\"reload\" href=\"\(esc($0))\">Reload page</a>" } ?? ""
        let waybackLink = KestrelWebScripts.waybackURL(for: trimmedFailed).map {
            "<a class=\"wayback\" href=\"\(esc($0))\">Check Wayback Machine</a>"
        } ?? ""
        let actionsHTML = (!reloadLink.isEmpty || !waybackLink.isEmpty) ? "<p class=\"actions\">\(reloadLink) \(waybackLink)</p>" : ""
        let html = """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>
          body{margin:0;padding:4rem 2rem;font-family:system-ui,-apple-system,sans-serif;background:#f6f5f2;color:#17181a}
          main{max-width:560px;margin:0 auto}h1{font-size:1.5rem;margin:0 0 .5rem;font-weight:560}
          .muted{color:#555961;font-size:.95rem;line-height:1.5;word-break:break-word}
          .actions{display:flex;gap:.6rem;flex-wrap:wrap;margin-top:.85rem}
          a.reload,a.wayback{display:inline-block;padding:.5rem 1rem;border-radius:6px;text-decoration:none;font-size:.9rem;font-weight:500}
          a.reload{background:#1F4B43;color:#f6f5f2}
          a.wayback{border:1px solid #d2cfc8;color:#17181a;background:transparent}
          a.reload:hover,a.wayback:hover{opacity:.88}
          @media(prefers-color-scheme:dark){body{background:#141517;color:#ecebe7}.muted{color:#9fa3aa}a.reload{background:#68B0A1;color:#141517}a.wayback{border-color:#2e3136;color:#ecebe7}}
        </style></head><body><main>
        <h1>\(esc(title))</h1>
        <p class="muted">\(esc(detail))</p>
        \(failedLine)
        \(actionsHTML)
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
            payload["isDefaultBrowser"] = AppDelegate.isDefaultBrowser()
            if let engine = self.store?.searchEngine {
                payload["searchEngine"] = engine.toPayloadDictionary()
            }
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
            payload["theme"] = KestrelTheme.payloadDictionary()
            if let dm = self.store?.downloadManager {
                payload["downloads"] = dm.payloadDictionary(checkFileExists: true)
            }
            if let bm = self.store?.bookmarksStore {
                payload["bookmarks"] = bm.payloadList()
            }
            if let hs = self.store?.historyStore {
                payload["history"] = hs.payloadList()
            }
            if let s = self.store {
                payload["storage"] = StorageUsageSnapshot(
                    downloadsMetaBytes: s.downloadManager.historyFileBytes,
                    downloadsCount: s.downloadManager.items.count,
                    historyCount: s.historyStore.items.count,
                    recentlyClosedCount: s.recentlyClosed.count,
                    runtimeLogCount: s.totalRuntimeLogCount,
                    lastCacheSweepAt: s.dataMaintenance.lastCacheSweepAt,
                    lastAutoCleanAt: s.dataMaintenance.lastAutoCleanAt
                ).toPayloadDictionary(
                    policy: s.dataMaintenance.policy,
                    disableAuditClear: s.mdm.disableAuditClear,
                    isPrivate: s.isPrivate
                )
            }

            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                _ = try? await self.webView.evaluateJavaScript("window.__kestrelHydrate && window.__kestrelHydrate(\(json));")
            }
            self.pushStorageUsageToInternalPage()
            self.pushPasswordsToInternalPage()
        }
    }

    func pushStorageUsageToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true,
              let store else { return }
        Task { @MainActor [weak self] in
            let usage = await store.dataMaintenance.measureUsage()
            guard let self, self.webView.url?.absoluteString.hasPrefix("kestrel://") == true else { return }
            let dict = usage.toPayloadDictionary(
                policy: store.dataMaintenance.policy,
                disableAuditClear: store.mdm.disableAuditClear,
                isPrivate: store.isPrivate
            )
            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let json = String(data: data, encoding: .utf8) else { return }
            _ = try? await self.webView.evaluateJavaScript("window.__kestrelUpdateStorage && window.__kestrelUpdateStorage(\(json));")
        }
    }

    func applyThemeToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true else { return }
        let themePayload = KestrelTheme.payloadDictionary()
        guard let data = try? JSONSerialization.data(withJSONObject: themePayload),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kestrelApplyTheme && window.__kestrelApplyTheme(\(json));")
    }

    func pushDownloadsToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true,
              let dm = store?.downloadManager else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: dm.payloadDictionary()),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kestrelUpdateDownloads && window.__kestrelUpdateDownloads(\(json));")
    }

    func pushBookmarksToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true,
              let bm = store?.bookmarksStore else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: bm.payloadList()),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kestrelUpdateBookmarks && window.__kestrelUpdateBookmarks(\(json));")
    }

    func pushDefaultBrowserToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true else { return }
        let flag = AppDelegate.isDefaultBrowser() ? "true" : "false"
        webView.evaluateJavaScript("window.__kestrelUpdateDefaultBrowser && window.__kestrelUpdateDefaultBrowser(\(flag));")
    }

    func pushSearchEngineToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true,
              let store else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: store.searchEngine.toPayloadDictionary()),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kestrelUpdateSearchEngine && window.__kestrelUpdateSearchEngine(\(json));")
    }

    func pushPasswordsToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true else { return }
        let entries: [[String: String]] = (store?.isPrivate == true)
            ? []
            : KeychainAutofill.listEntries().map { $0.toPayloadDictionary() }
        guard let data = try? JSONSerialization.data(withJSONObject: entries),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kestrelUpdatePasswords && window.__kestrelUpdatePasswords(\(json));")
    }

    func pushExtensionsToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true,
              let entries = actionHandler?.extensionCatalogPayload(),
              let data = try? JSONSerialization.data(withJSONObject: entries),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kestrelUpdateExtensions && window.__kestrelUpdateExtensions(\(json));")
    }

    func pushHistoryToInternalPage() {
        guard webView.url?.absoluteString.hasPrefix("kestrel://") == true,
              let hs = store?.historyStore else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: hs.payloadList()),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kestrelUpdateHistory && window.__kestrelUpdateHistory(\(json));")
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let url = webView.url, !url.absoluteString.hasPrefix("kestrel://") {
            store?.setTabLoading(id: tabID, isLoading: true)
        }
    }

    func certificateSummary(forHost host: String?) -> SiteCertificateSummary? {
        guard let key = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !key.isEmpty else { return nil }
        return tlsCertificatesByHost[key]
    }

    private func recordCertificateSummary(_ summary: SiteCertificateSummary, forHost host: String) {
        let key = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        tlsCertificatesByHost[key] = summary
        tlsCertificateOrder.removeAll { $0 == key }
        tlsCertificateOrder.append(key)
        while tlsCertificatesByHost.count > Self.maxTrackedTLSHosts, let oldest = tlsCertificateOrder.first {
            tlsCertificateOrder.removeFirst()
            tlsCertificatesByHost.removeValue(forKey: oldest)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let committed = TLSEndpoint.from(url: webView.url) {
            pendingMainFrameEndpoint = committed
        }
        // Do NOT clear lastTLSInterstitial here: loadHTMLString fires didCommit for the
        // diagnostic interstitial itself before WebKit delivers the cancelled provisional error.
        reconcileShieldAndSchedulingPolicy(for: webView.url)
        actionHandler?.tabDidCommitMainFrameNavigation(tabID: tabID)
        guard let currentURL = webView.url?.absoluteString else { return }
        if currentURL.hasPrefix("kestrel://") {
            if abs(webView.pageZoom - 1.0) >= 0.005 {
                webView.pageZoom = 1.0
            }
            return
        }
        if let store {
            let savedZoom = store.zoomLevel(forHost: webView.url?.host)
            if abs(webView.pageZoom - savedZoom) >= 0.005 {
                webView.pageZoom = savedZoom
            }
            if store.tabs.first(where: { $0.id == tabID })?.isMuted == true {
                setMediaMuted(true)
            }
            let custom = store.siteCustomization(forHost: webView.url?.host)
            let customJS = custom.generatedScriptJS()
            if !customJS.isEmpty {
                webView.evaluateJavaScript(customJS, in: nil, in: self.shieldWorld)
            }
            if custom.blockWebfonts {
                webView.evaluateJavaScript("(() => { if (document.fonts && typeof document.fonts.add === 'function') { document.fonts.add = function() { return this; }; } })();")
            }
        }
        guard store?.isShieldEnabled(for: webView.url?.host) == true else { return }
        let expectedURL = currentURL
        Task { @MainActor [weak self] in
            let css = await Task.detached(priority: .userInitiated) {
                KestrelCoreBridge.cosmeticResources(for: expectedURL).css
            }.value
            guard let self,
                  !css.isEmpty,
                  self.webView.url?.absoluteString == expectedURL else { return }
            let cssExpr = KestrelWebScripts.jsonLiteral(css)
            let js = "(() => { const s = document.createElement('style'); s.textContent = \(cssExpr); (document.head || document.documentElement).appendChild(s); })();"
            self.webView.evaluateJavaScript(js, in: nil, in: self.shieldWorld)
        }
    }

    nonisolated static func internalDashboardTitle(for urlString: String, isPrivate: Bool) -> String {
        if isPrivate && urlString == "kestrel://start" {
            return "Private Tab"
        }
        return BrowserStore.friendlyDashboardTitle(for: urlString)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let currentURL = webView.url?.absoluteString ?? ""
        if currentURL == "about:blank", pendingInternalLoadURL != nil {
            // Stale about:blank load completing while a kestrel:// navigation is still pending.
            return
        }
        if !currentURL.isEmpty && currentURL != "about:blank" {
            lastFailedURL = nil
        }
        if currentURL.hasPrefix("kestrel://") {
            pendingInternalLoadURL = nil
            let derivedTitle = Self.internalDashboardTitle(for: currentURL, isPrivate: store?.isPrivate == true)
            store?.updateTab(id: tabID, url: currentURL, title: derivedTitle)
        } else if !currentURL.isEmpty {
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

        if let scheme = webView.url?.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let store,
           !store.isPrivate {
            store.historyStore.recordVisit(url: currentURL, title: webView.title)
            store.markDirty(.history)
        }

        if let savedY = store?.tabs.first(where: { $0.id == tabID })?.scrollY, savedY > 0 {
            webView.evaluateJavaScript("window.scrollTo(0, \(Int(savedY)));")
        }
        if store?.tabs.first(where: { $0.id == tabID })?.isMuted == true {
            setMediaMuted(true)
        }
        if let scheme = webView.url?.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let host = webView.url?.host, !host.isEmpty,
           let pageURL = webView.url?.absoluteString,
           let store,
           store.faviconService.cachedIcon(forHost: host) == nil {
            let shieldOn = store.isShieldEnabled(for: host)
            Task { @MainActor [weak self, weak store] in
                guard let self, let store else { return }
                if let iconStr = try? await self.webView.evaluateJavaScript(KestrelWebScripts.extractFaviconURLJS) as? String,
                   self.webView.url?.host?.lowercased() == host.lowercased(),
                   let iconURL = URL(string: iconStr),
                   await store.faviconService.fetchAndCache(iconURL: iconURL, pageHost: host, pageURL: pageURL, shieldEnabled: shieldOn) != nil {
                    store.markDirty(.tabs)
                }
            }
        }
        resolveAllLoadWaiters(succeeded: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        let now = Date()
        if let entry = lastTLSInterstitial {
            if now <= entry.expiresAt && (nsErr.code == NSURLErrorCancelled || Self.isTLSCertificateError(nsErr)) {
                lastTLSInterstitial = nil
                pendingMainFrameEndpoint = nil
                resolveAllLoadWaiters(succeeded: false)
                store?.recordEvent(actor: "tls", action: "interstitial_kept", target: entry.endpoint.host, status: "blocked", detail: "Preserved TLS diagnostic interstitial", tokens: 0, owasp: nil)
                return
            }
            if now > entry.expiresAt {
                lastTLSInterstitial = nil
            }
        }
        if Self.isTLSCertificateError(nsErr) {
            let failed = (nsErr.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? webView.url?.absoluteString ?? ""
            let reason = SiteInfoSnapshot.classifyTLSError(nsErr)
            renderErrorPage(
                title: "Your connection is not private",
                detail: "\(reason) Kestrel cancelled this connection to keep your data safe.",
                failedURL: failed
            )
            resolveAllLoadWaiters(succeeded: false)
            return
        }
        if nsErr.code == NSURLErrorCancelled {
            if !webView.isLoading { store?.setTabLoading(id: tabID, isLoading: false) }
            return
        }
        let failed = (nsErr.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? webView.url?.absoluteString ?? ""
        renderErrorPage(title: "Could not load page", detail: error.localizedDescription, failedURL: failed)
        resolveAllLoadWaiters(succeeded: false)
    }

    nonisolated static func shouldPromptForAuthChallenge(
        method: String,
        previousFailureCount: Int,
        isAgentOwned: Bool
    ) -> Bool {
        guard !isAgentOwned, previousFailureCount < 3 else { return false }
        switch method {
        case NSURLAuthenticationMethodHTTPBasic,
             NSURLAuthenticationMethodHTTPDigest,
             NSURLAuthenticationMethodNTLM,
             NSURLAuthenticationMethodDefault:
            return true
        default:
            return false
        }
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        if method != NSURLAuthenticationMethodServerTrust {
            let isAgent = store?.tabs.first(where: { $0.id == tabID })?.isAgentOwned ?? false
            guard Self.shouldPromptForAuthChallenge(
                method: method,
                previousFailureCount: challenge.previousFailureCount,
                isAgentOwned: isAgent
            ) else {
                if isAgent {
                    store?.recordEvent(
                        actor: "security",
                        action: "http_auth_blocked",
                        target: challenge.protectionSpace.host,
                        status: "blocked",
                        detail: "Cancelled HTTP auth challenge on agent-owned tab",
                        tokens: 0,
                        owasp: "ASI05"
                    )
                }
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            guard let win = webView.window else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let host = challenge.protectionSpace.host
            let realm = challenge.protectionSpace.realm?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isHTTPS = challenge.protectionSpace.protocol?.lowercased() == "https"
            let alert = NSAlert()
            alert.alertStyle = isHTTPS ? .informational : .warning
            alert.messageText = "Sign in to \(host)"
            var detail = realm.isEmpty ? "The server requires a username and password." : "Realm: \(realm)"
            if !isHTTPS {
                detail += "\n\nWarning: This connection is not encrypted (HTTP)."
            }
            if challenge.previousFailureCount > 0 {
                detail += "\nPrevious credentials were rejected. Try again."
            }
            alert.informativeText = detail

            let container = NSStackView()
            container.orientation = .vertical
            container.alignment = .leading
            container.spacing = 6
            container.frame = NSRect(x: 0, y: 0, width: 280, height: 54)

            let userField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            userField.placeholderString = "Username"
            userField.stringValue = challenge.proposedCredential?.user ?? ""
            let passField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            passField.placeholderString = "Password"
            container.addArrangedSubview(userField)
            container.addArrangedSubview(passField)
            userField.widthAnchor.constraint(equalToConstant: 280).isActive = true
            passField.widthAnchor.constraint(equalToConstant: 280).isActive = true

            alert.accessoryView = container
            alert.window.initialFirstResponder = userField.stringValue.isEmpty ? userField : passField
            alert.addButton(withTitle: "Sign In")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: win) { resp in
                guard resp == .alertFirstButtonReturn else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                let cred = URLCredential(
                    user: userField.stringValue,
                    password: passField.stringValue,
                    persistence: .forSession
                )
                completionHandler(.useCredential, cred)
            }
            return
        }
        guard let endpoint = TLSEndpoint.fromChallenge(
            host: challenge.protectionSpace.host,
            port: challenge.protectionSpace.port
        ), let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        // Evaluate SecTrustEvaluateWithError off @MainActor (it may perform OCSP/AIA I/O).
        let trustBox = SendableTrustBox(trust)
        Task { @MainActor [weak self] in
            let eval = await Task.detached(priority: .userInitiated) {
                Self.evaluateTrustOffMain(trustBox, host: endpoint.host)
            }.value
            if let summary = eval.summary {
                self?.recordCertificateSummary(summary, forHost: endpoint.host)
            }
            if eval.isValid {
                completionHandler(.performDefaultHandling, nil)
                return
            }

            // Fail closed: NEVER silently bypass invalid TLS certificates.
            let reason = eval.errorReason ?? "The server's TLS certificate could not be verified."
            self?.store?.recordEvent(
                actor: "tls",
                action: "reject_cert",
                target: endpoint.host,
                status: "blocked",
                detail: reason,
                tokens: 0,
                owasp: nil
            )
            completionHandler(.cancelAuthenticationChallenge, nil)

            guard let self else { return }
            let targetEndpoint = self.pendingMainFrameEndpoint ?? TLSEndpoint.from(url: self.webView.url)
            if targetEndpoint == endpoint {
                self.lastTLSInterstitial = (
                    endpoint: endpoint,
                    expiresAt: Date().addingTimeInterval(Self.tlsInterstitialTTL)
                )
                self.renderErrorPage(
                    title: "Your connection is not private",
                    detail: "\(reason) Kestrel cancelled this connection to keep your data safe.",
                    failedURL: endpoint.httpsURLString
                )
                self.actionHandler?.tabDidUpdate(tabID: self.tabID)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled {
            if !webView.isLoading { store?.setTabLoading(id: tabID, isLoading: false) }
            return
        }
        let failed = webView.url?.absoluteString ?? ""
        renderErrorPage(title: "Page load interrupted", detail: error.localizedDescription, failedURL: failed)
        resolveAllLoadWaiters(succeeded: false)
    }

    private func validatedExternalURL(for url: URL, sourceURL: String?, resourceType: String = "document") -> String? {
        let s = url.absoluteString
        if store?.isShieldEnabled(for: url.host) == true, let src = sourceURL, !src.isEmpty {
            let check = KestrelCoreBridge.checkShieldURL(url: s, sourceURL: src, type: resourceType)
            if check.blocked {
                store?.updateTab(id: tabID, incrementBlocked: 1)
                store?.recordShieldBlock(url: s, rule: check.filter ?? "adblock-rust rule", layer: "Layer 1", latencyUs: check.latency_us)
                store?.recordEvent(actor: "shield", action: "block_nav", target: s, status: "blocked", detail: check.filter ?? "Matched adblock-rust rule", tokens: 0, owasp: nil)
                return nil
            }
        }
        let v = KestrelCoreBridge.validateURL(s, profile: "human")
        if !v.allowed {
            store?.recordEvent(actor: "url_guard", action: "block_nav", target: s, status: "blocked", detail: v.reason ?? "Blocked URL", tokens: 0, owasp: v.owasp_id)
            return nil
        }
        return v.normalized_url ?? s
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let store {
            let tab = store.tabs.first(where: { $0.id == tabID })
            let custom = store.siteCustomization(forHost: url.host)
            preferences.allowsContentJavaScript = !((tab?.isLockdown ?? false) || custom.blockJS)
        }
        self.webView(webView, decidePolicyFor: navigationAction) { policy in
            decisionHandler(policy, preferences)
        }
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

        let isBackgroundTabClick = navigationAction.navigationType == .linkActivated
            && (navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber == 2)

        let s = url.absoluteString
        if s.hasPrefix("about:") { decisionHandler(.allow); return }
        if url.scheme?.lowercased() == "kestrel" {
            let srcScheme = webView.url?.scheme?.lowercased()
            let initiatorProto = navigationAction.sourceFrame.securityOrigin.protocol.lowercased()
            let isExternalInitiator = !initiatorProto.isEmpty && initiatorProto != "kestrel"
            // Prevent external web pages (including via about:blank popups) from navigating or framing privileged kestrel:// routes.
            if !isExternalInitiator && (srcScheme == nil || srcScheme == "kestrel") {
                if isBackgroundTabClick && srcScheme == "kestrel" {
                    actionHandler?.requestOpenBackgroundTab(url: s, parentID: tabID)
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.allow)
                }
            } else {
                decisionHandler(.cancel)
            }
            return
        }

        if url.scheme?.lowercased() == "file" {
            let srcScheme = webView.url?.scheme?.lowercased()
            let initiatorProto = navigationAction.sourceFrame.securityOrigin.protocol.lowercased()
            let isExternalInitiator = (!initiatorProto.isEmpty && initiatorProto != "file")
                || (srcScheme != nil && srcScheme != "file")
            if isExternalInitiator {
                store?.recordEvent(
                    actor: "url_guard",
                    action: "block_nav",
                    target: s,
                    status: "blocked",
                    detail: "Blocked cross-scheme navigation to file://",
                    tokens: 0,
                    owasp: "ASI03"
                )
                decisionHandler(.cancel)
                return
            }
        }

        // Hand off explicit human clicks on mailto:/tel:/sms: links (e.g. social bios/profiles) to macOS;
        // block in agent-owned and Lockdown tabs to prevent host app launches outside the sandbox.
        let currentTab = store?.tabs.first(where: { $0.id == tabID })
        if SocialMediaCompat.shouldOpenExternalContactLink(
            scheme: url.scheme,
            isUserLinkActivation: navigationAction.navigationType == .linkActivated,
            isAgentOwned: currentTab?.isAgentOwned ?? false,
            isLockdown: currentTab?.isLockdown ?? false
        ) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }

        let isSubFrame = (navigationAction.targetFrame?.isMainFrame == false)
        guard let allowedURL = validatedExternalURL(
            for: url,
            sourceURL: webView.url?.absoluteString,
            resourceType: isSubFrame ? "sub_frame" : "document"
        ) else {
            decisionHandler(.cancel)
            return
        }
        if isBackgroundTabClick {
            actionHandler?.requestOpenBackgroundTab(url: allowedURL, parentID: tabID)
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            let nextURL = URL(string: allowedURL) ?? url
            // Apply WebKit content rule lists before the main frame commits so first subresources
            // are blocked; timer scheduling is reconciled on didCommit (avoids mutating state on
            // cancelled navigations, downloads, or 204 responses).
            if let store {
                let desiredShield = store.isShieldEnabled(for: nextURL.host)
                if lastAppliedShieldEnabled != desiredShield || lastAppliedRuleListsVersion != store.compiledRuleListsVersion {
                    applyShieldRules(enabled: desiredShield, ruleLists: store.compiledRuleLists, version: store.compiledRuleListsVersion)
                }
            }
            pendingMainFrameEndpoint = TLSEndpoint.from(url: nextURL)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.response.url?.scheme?.lowercased() == "file" {
            decisionHandler(.cancel)
            return
        }
        if navigationResponse.isForMainFrame {
            lastMainFrameMIMEType = navigationResponse.response.mimeType?.lowercased()
            lastMainFrameMIMEURL = navigationResponse.response.url
            if let http = navigationResponse.response as? HTTPURLResponse {
                let headerItems = http.allHeaderFields.compactMap { pair -> DevToolsAttribute? in
                    guard let k = pair.key as? String else { return nil }
                    let v = String(describing: pair.value)
                    return DevToolsAttribute(name: k, value: v)
                }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                lastMainFrameResponseHeaders = DevToolsResponseHeaders(
                    url: http.url?.absoluteString ?? "",
                    statusCode: http.statusCode,
                    headers: Array(headerItems.prefix(120))
                )
            } else {
                lastMainFrameResponseHeaders = nil
            }
        }
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        store?.downloadManager.attach(download, suggestedSourceURL: navigationAction.request.url?.absoluteString)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        store?.downloadManager.attach(download, suggestedSourceURL: navigationResponse.response.url?.absoluteString)
    }

    /// Resolves an image download URL from `imageURLAtPointJS`, falling back to `pageURL`
    /// when WebKit blocks JS execution under `Content-Security-Policy: sandbox` (e.g.
    /// standalone Google Drive `drive.usercontent.google.com/download` image responses).
    static func resolveImageDownloadCandidate(
        jsResult: String?,
        jsError: String?,
        mainFrameURL: URL?,
        mainFrameMIMEType: String?,
        pageURL: URL?
    ) -> (url: String, errorDetail: String?) {
        let trimmed = jsResult?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            return (trimmed, nil)
        }
        let mime = mainFrameMIMEType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if mime.hasPrefix("image/"),
           let pageURL,
           (mainFrameURL == nil || mainFrameURL == pageURL) {
            return (pageURL.absoluteString, nil)
        }
        return ("", jsError)
    }

    static func makeImageDownloadRequest(for url: URL, pageURL: URL?) -> URLRequest {
        var request = URLRequest(url: url)
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let pageURL,
           let pageScheme = pageURL.scheme?.lowercased(), pageScheme == "http" || pageScheme == "https" {
            request.setValue(pageURL.absoluteString, forHTTPHeaderField: "Referer")
        }
        return request
    }

    func startImageDownload(rawURL: String, fallbackReason: String? = nil) {
        let validation = DownloadManager.validateImageDownloadURL(rawURL)
        guard validation.allowed, let url = validation.url else {
            let reason = fallbackReason ?? validation.reason ?? "Unable to resolve image URL"
            store?.recordEvent(
                actor: "download",
                action: "image_blocked",
                target: DownloadManager.sanitizeSourceURL(rawURL),
                status: "warn",
                detail: reason,
                tokens: 0,
                owasp: nil
            )
            return
        }
        let safeSourceURL = DownloadManager.sanitizeSourceURL(rawURL)
        let request = Self.makeImageDownloadRequest(for: url, pageURL: webView.url)
        webView.startDownload(using: request) { [weak self] download in
            self?.store?.downloadManager.attach(download, suggestedSourceURL: safeSourceURL)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let now = Date()
        let shouldAutoRetry = Self.shouldAutoRetryCrash(lastCrashAt: lastCrashAt, now: now)
        lastCrashAt = now
        store?.recordEvent(
            actor: "system",
            action: "webcontent_crash",
            target: webView.url?.absoluteString ?? "tab",
            status: "warn",
            detail: shouldAutoRetry ? "WebContent terminated; reloading once" : "Repeated crash; showing recovery page",
            tokens: 0,
            owasp: nil
        )
        if shouldAutoRetry, let u = webView.url, !u.absoluteString.hasPrefix("about:") {
            webView.reload()
        } else {
            renderErrorPage(
                title: "This tab stopped responding",
                detail: "The web process exited unexpectedly. Click Reload (⌘R) to try again.",
                failedURL: webView.url?.absoluteString ?? ""
            )
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        store?.closeTab(id: tabID)
    }

    func resolvePopupTargetURL(url: URL?, sourceURL: URL?) -> String? {
        guard let url else { return "about:blank" }
        let s = url.absoluteString
        if s.isEmpty || s.hasPrefix("about:") { return s.isEmpty ? "about:blank" : s }
        let targetScheme = url.scheme?.lowercased()
        let sourceScheme = sourceURL?.scheme?.lowercased()
        if targetScheme == "kestrel" {
            return sourceScheme == "kestrel" ? s : nil
        }
        if targetScheme == "file" {
            return sourceScheme == "file" ? s : nil
        }
        return validatedExternalURL(for: url, sourceURL: sourceURL?.absoluteString)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // ADR-01: Preserve Apple's popup configuration (for WindowProxy / window.opener) while
        // isolating WKUserContentController and filtering unsafe/blocked popup URLs.
        if navigationAction.targetFrame == nil {
            guard let resolvedPopupURL = resolvePopupTargetURL(
                url: navigationAction.request.url,
                sourceURL: webView.url
            ) else {
                return nil
            }
            if navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber == 2 {
                if !resolvedPopupURL.hasPrefix("about:") {
                    actionHandler?.requestOpenBackgroundTab(url: resolvedPopupURL, parentID: tabID)
                }
                return nil
            }
            return actionHandler?.requestCreatePopupWebView(configuration: configuration, url: resolvedPopupURL, parentID: tabID)
        }
        if let url = navigationAction.request.url,
           let resolvedChildURL = resolvePopupTargetURL(url: url, sourceURL: webView.url),
           !resolvedChildURL.hasPrefix("about:") {
            actionHandler?.requestOpenChildTab(url: resolvedChildURL, parentID: tabID)
        }
        return nil
    }

    // Standard JS dialogs (alert / confirm / prompt)
    // Use the async WKUIDelegate requirement for alert(): Swift 6.2 CLT emits the exact
    // Obj-C selector without the completionHandler @MainActor @Sendable mismatch that
    // silently dropped alert() dispatch in release builds.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if store?.tabs.first(where: { $0.id == tabID })?.isAgentOwned == true,
               actionHandler?.interceptCDPDialog(
                   tabID: tabID,
                   type: "alert",
                   message: message,
                   defaultPrompt: nil,
                   url: frame.request.url?.absoluteString ?? webView.url?.absoluteString ?? "",
                   completion: { _, _ in cont.resume() }
               ) == true {
                return
            }
            let alert = NSAlert()
            alert.messageText = frame.request.url?.host ?? "Page alert"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            if let win = webView.window {
                alert.beginSheetModal(for: win) { _ in cont.resume() }
            } else {
                alert.runModal()
                cont.resume()
            }
        }
    }

    @objc(webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        if store?.tabs.first(where: { $0.id == tabID })?.isAgentOwned == true,
           actionHandler?.interceptCDPDialog(
               tabID: tabID,
               type: "confirm",
               message: message,
               defaultPrompt: nil,
               url: frame.request.url?.absoluteString ?? webView.url?.absoluteString ?? "",
               completion: { accept, _ in completionHandler(accept) }
           ) == true {
            return
        }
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

    @objc(webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        if store?.tabs.first(where: { $0.id == tabID })?.isAgentOwned == true,
           actionHandler?.interceptCDPDialog(
               tabID: tabID,
               type: "prompt",
               message: prompt,
               defaultPrompt: defaultText,
               url: frame.request.url?.absoluteString ?? webView.url?.absoluteString ?? "",
               completion: { accept, promptText in
                   completionHandler(accept ? (promptText ?? defaultText ?? "") : nil)
               }
           ) == true {
            return
        }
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
        if store?.tabs.first(where: { $0.id == tabID })?.isAgentOwned == true {
            if let urls = actionHandler?.consumeCDPQueuedFiles(tabID: tabID) {
                let selected = parameters.allowsMultipleSelection ? urls : Array(urls.prefix(1))
                completionHandler(selected.isEmpty ? nil : selected)
                return
            }
            // Never hang on a native NSOpenPanel for an agent-owned tab.
            completionHandler(nil)
            return
        }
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
        // Fail closed for agent-owned tabs: agents must never request camera/microphone access.
        if let store, store.tabs.first(where: { $0.id == tabID })?.isAgentOwned == true {
            store.recordEvent(
                actor: "security",
                action: "media_capture_blocked",
                target: origin.host,
                status: "blocked",
                detail: "Denied camera/microphone request on agent-owned tab",
                tokens: 0,
                owasp: "ASI05"
            )
            decisionHandler(.deny)
            return
        }

        let requiredKinds: [SitePermissionKind]
        let mediaLabel: String
        switch type {
        case .camera:
            requiredKinds = [.camera]
            mediaLabel = "your camera"
        case .microphone:
            requiredKinds = [.microphone]
            mediaLabel = "your microphone"
        case .cameraAndMicrophone:
            requiredKinds = [.camera, .microphone]
            mediaLabel = "your camera and microphone"
        @unknown default:
            requiredKinds = [.camera, .microphone]
            mediaLabel = "your camera or microphone"
        }

        let originKey = BrowserStore.normalizePermissionOrigin(
            protocol: origin.protocol,
            host: origin.host,
            port: origin.port
        )
        guard let originKey else {
            // Fail closed for non-HTTP(S) or malformed origins (opaque/null/data/file).
            decisionHandler(.deny)
            return
        }

        if let store {
            let decisions = requiredKinds.map { store.sitePermission(forOrigin: originKey, kind: $0) }
            if decisions.contains(.deny) {
                decisionHandler(.deny)
                return
            }
            if decisions.allSatisfy({ $0 == .allow }) {
                decisionHandler(.grant)
                return
            }
        }

        guard let win = webView.window else {
            decisionHandler(.deny)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Allow media access for \(originKey)?"
        alert.informativeText = "This site is requesting access to \(mediaLabel). You can reset this permission anytime from the lock icon."
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        alert.beginSheetModal(for: win) { [weak self] resp in
            let granted = resp == .alertSecondButtonReturn
            let decision: SitePermissionDecision = granted ? .allow : .deny
            for kind in requiredKinds {
                self?.store?.setSitePermission(decision, forOrigin: originKey, kind: kind)
            }
            decisionHandler(granted ? .grant : .deny)
        }
    }

    // Note on macOS public WKUIDelegate API boundaries:
    // - `webView(_:requestDeviceOrientationAndMotionPermissionFor:initiatedByFrame:decisionHandler:)`
    //   is marked `API_UNAVAILABLE(macos)` in the macOS 15.4 SDK.
    // - Geolocation authorization has no public `WKUIDelegate` method on macOS (private selectors
    //   are prohibited); WebKit delegates it to CoreLocation using NSLocationWhenInUseUsageDescription
    //   in Resources/Info.plist.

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
            Task.detached(priority: .utility) {
                _ = KestrelCoreBridge.filtersAppendCustom(rule)
            }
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

    func fetchCookiesForCurrentHost() async -> [DevToolsCookieEntry] {
        guard let host = webView.url?.host?.lowercased(), !host.isEmpty else { return [] }
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        let cookies = await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            cookieStore.getAllCookies { list in cont.resume(returning: list) }
        }
        return cookies
            .filter { DevToolsFormat.cookieMatchesHost(cookieDomain: $0.domain, pageHost: host) }
            .map { c in
                let sameSite = c.sameSitePolicy?.rawValue ?? ""
                return DevToolsCookieEntry(
                    name: c.name,
                    value: c.value,
                    domain: c.domain,
                    path: c.path,
                    isSecure: c.isSecure,
                    isHTTPOnly: c.isHTTPOnly,
                    isSessionOnly: c.isSessionOnly,
                    sameSite: sameSite,
                    expiresAt: c.expiresDate
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func deleteCookie(name: String, domain: String, path: String) async -> Bool {
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        let cookies = await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            cookieStore.getAllCookies { list in cont.resume(returning: list) }
        }
        guard let match = cookies.first(where: { $0.name == name && $0.domain == domain && $0.path == path }) else {
            return false
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            cookieStore.delete(match) { cont.resume() }
        }
        return true
    }
}

@MainActor
protocol TabHostActionDelegate: AnyObject {
    func tabDidUpdate(tabID: UUID)
    func tabProgressChanged(tabID: UUID, progress: Double)
    func requestOpenNewTab(url: String)
    func requestOpenChildTab(url: String, parentID: UUID)
    func requestOpenBackgroundTab(url: String, parentID: UUID)
    func requestCreatePopupWebView(configuration: WKWebViewConfiguration, url: String, parentID: UUID) -> WKWebView?
    func requestPeek(url: URL)
    func requestEditSpaceIdentity(space: SpaceModel)
    func extensionCatalogPayload() -> [[String: Any]]
    func requestLoadExtension(completion: @escaping @MainActor (String) -> Void)
    func requestSetExtensionEnabled(path: String, enabled: Bool, completion: @escaping @MainActor (String, Bool) -> Void)
    func requestRemoveExtension(path: String) -> (message: String, ok: Bool)
    func requestRunBatch(urls: [String], profile: String, completion: @escaping @MainActor ([String: Any]) -> Void)
    func requestExportVault(plaintextJSON: String, completion: @escaping @MainActor (String, Bool) -> Void)
    func suggestNativeApp(appName: String, url: URL)
    func suggestPasskeyFallback(url: URL, operation: String)
    func activeAgentCount() -> Int
    func triggerKillSwitch()
    func copyToPasteboard(_ text: String)
    func requestInspectElement(tabID: UUID, x: Int, y: Int)
    func devtoolsPickerCancelled(tabID: UUID)
    func requestViewPageSource(tabID: UUID)
    func requestEnterElementFullscreen(tabID: UUID) -> Bool
    func requestExitElementFullscreen(tabID: UUID)
    func tabDidCommitMainFrameNavigation(tabID: UUID)
    func tabNativeFullscreenStateChanged(tabID: UUID, state: WKWebView.FullscreenState)
    func requestChooseDownloadFolder(completion: @escaping @MainActor (URL?) -> Void)
    func requestRetryDownload(id: UUID)
    func requestExportBookmarks(completion: @escaping @MainActor (String, Bool) -> Void)
    func requestImportBookmarks(completion: @escaping @MainActor (String, Bool) -> Void)
    func requestSavePasswordPrompt(tabID: UUID, origin: String, username: String, password: String)
    func interceptCDPDialog(
        tabID: UUID,
        type: String,
        message: String,
        defaultPrompt: String?,
        url: String,
        completion: @escaping @MainActor @Sendable (Bool, String?) -> Void
    ) -> Bool
    func consumeCDPQueuedFiles(tabID: UUID) -> [URL]?
}
