import AppKit
import LocalAuthentication
import Security
import WebKit

/// Helper awaiting WKWebView navigation completion with a bounded timeout (replaces fixed sleeps)
/// and strict per-hop SSRF / scheme / TLS validation on offscreen visual fallback navigations.
@MainActor
private final class NavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var finished = false
    private var profile: String = "agent_readonly"

    func wait(on webView: WKWebView, url: URL, profile: String = "agent_readonly", timeoutSeconds: Double = 5.0) async {
        self.profile = profile
        webView.navigationDelegate = self
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.continuation = cont
            webView.load(URLRequest(url: url))
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.complete()
            }
        }
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel); return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "about" && url.absoluteString == "about:blank" {
            decisionHandler(.allow); return
        }
        guard scheme == "http" || scheme == "https" else {
            decisionHandler(.cancel); return
        }
        let check = KestrelCoreBridge.validateURL(url.absoluteString, profile: profile)
        decisionHandler(check.allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil); return
        }
        var err: CFError?
        if SecTrustEvaluateWithError(trust, &err) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { complete() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { complete() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { complete() }
}

/// Dual-Lane Agent Runtime, Offscreen Visual WKWebView pool, live MCP tool bridge
/// (ax_snapshot, click_ref, fill_ref, extract_markdown, webmcp_invoke, batch_extract, screenshot),
/// and Global Kill Switch (⌘⇧⎋).
@MainActor
final class AgentEngine {
    weak var store: BrowserStore?
    weak var windowController: MainWindowController?
    private var activityToken: NSObjectProtocol?
    private var offscreenWindow: NSWindow?
    var cdpViewportWindows: [UUID: NSWindow] = [:]
    let evidenceRecorder = EvidenceRecorder()

    @MainActor
    final class CDPPendingDialog {
        let tabID: UUID
        let type: String
        let message: String
        let defaultPrompt: String
        let url: String
        private let completion: @MainActor @Sendable (Bool, String?) -> Void
        private var resolved = false
        var timeoutTask: Task<Void, Never>?

        init(
            tabID: UUID,
            type: String,
            message: String,
            defaultPrompt: String,
            url: String,
            completion: @escaping @MainActor @Sendable (Bool, String?) -> Void
        ) {
            self.tabID = tabID
            self.type = type
            self.message = message
            self.defaultPrompt = defaultPrompt
            self.url = url
            self.completion = completion
        }

        func resolve(accept: Bool, promptText: String?) {
            guard !resolved else { return }
            resolved = true
            timeoutTask?.cancel()
            timeoutTask = nil
            completion(accept, promptText)
        }
    }

    struct CDPQueuedFiles {
        let urls: [URL]
        let queuedAt: Date
    }

    var cdpPendingDialogHandlers: [UUID: CDPPendingDialog] = [:]
    var cdpPendingFileQueue: [UUID: CDPQueuedFiles] = [:]
    var cdpDialogOpeningEvents: [[String: Any]] = []
    private var activeAgentTasks: Int = 0
    private var socketFD: Int32 = -1
    private var socketToken: String = ""
    private var socketSource: DispatchSourceRead?
    private(set) var cdpServerProcess: Process?
    private(set) var cdpServerPort: UInt16 = 9222
    private final class ConnectionCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func tryAcquire(limit: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard count < limit else { return false }
            count += 1
            return true
        }
        func release() {
            lock.lock()
            count = max(0, count - 1)
            lock.unlock()
        }
    }
    private let mcpConnCounter = ConnectionCounter()
    private var pendingApprovalHandler: ((ApprovalRequest) -> Void)?
    var onActiveTaskCountChanged: ((Int) -> Void)?
    var onLiveFrameUpdated: ((NSImage?, String, String?, Bool) -> Void)?

    var onApprovalRequested: ((ApprovalRequest) -> Void)? {
        get { pendingApprovalHandler }
        set { pendingApprovalHandler = newValue }
    }

    init(store: BrowserStore, startSocket: Bool = true) {
        self.store = store
        if startSocket {
            startLocalMCPSocket()
        }
    }

    func attach(windowController: MainWindowController) {
        self.windowController = windowController
    }

    func beginAgentRun(label: String) {
        activeAgentTasks += 1
        if activeAgentTasks == 1 {
            store?.resetRunDataAccess()
        }
        onActiveTaskCountChanged?(activeAgentTasks)
        if activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Kestrel active agent run: \(label)"
            )
        }
        store?.recordEvent(actor: "agent", action: "run_start", target: label, status: "ok", detail: "Active agent tasks: \(activeAgentTasks)", tokens: 0, owasp: nil)
    }

    func endAgentRun(label: String) {
        activeAgentTasks = max(0, activeAgentTasks - 1)
        onActiveTaskCountChanged?(activeAgentTasks)
        if activeAgentTasks == 0, let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        store?.recordEvent(actor: "agent", action: "run_end", target: label, status: "ok", detail: "Remaining active tasks: \(activeAgentTasks)", tokens: 0, owasp: nil)
    }

    func startCDPServer(port: UInt16 = 9222) -> Bool {
        if store?.mdm.disableAgentMode == true {
            store?.recordEvent(actor: "cdp", action: "serve_blocked", target: "127.0.0.1:\(port)", status: "blocked", detail: "CDP server disabled by MDM policy (KestrelDisableAgentMode)", tokens: 0, owasp: "ASI03")
            return false
        }
        if let proc = cdpServerProcess, proc.isRunning { return true }
        guard let cli = resolveBundledKestrelCLI() else {
            store?.recordEvent(actor: "cdp", action: "serve_error", target: "kestrel", status: "blocked", detail: "Built-in kestrel CLI binary not found", tokens: 0, owasp: nil)
            return false
        }
        let proc = Process()
        proc.executableURL = cli
        proc.arguments = ["cdp", "serve", "--port", "\(port)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            cdpServerProcess = proc
            cdpServerPort = port
            store?.recordEvent(actor: "cdp", action: "serve_start", target: "127.0.0.1:\(port)", status: "ok", detail: "Native Kestrel CDP server listening", tokens: 0, owasp: nil)
            return true
        } catch {
            store?.recordEvent(actor: "cdp", action: "serve_error", target: "127.0.0.1:\(port)", status: "blocked", detail: error.localizedDescription, tokens: 0, owasp: nil)
            return false
        }
    }

    func stopCDPServer() {
        guard let proc = cdpServerProcess else { return }
        if proc.isRunning { proc.terminate() }
        cdpServerProcess = nil
    }

    var isCDPServerRunning: Bool {
        cdpServerProcess?.isRunning == true
    }

    func ensureOffscreenVisualHost(webView: WKWebView) {
        if offscreenWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 1280, height: 800),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.title = "Kestrel Visual Agent Lane"
            offscreenWindow = win
        }
        offscreenWindow?.contentView = webView
        offscreenWindow?.orderBack(nil)
    }

    func killAll() {
        activeAgentTasks = 0
        onActiveTaskCountChanged?(0)
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        offscreenWindow?.contentView = nil
        for win in cdpViewportWindows.values {
            win.contentView = nil
            win.close()
        }
        cdpViewportWindows.removeAll()
        let pendingDialogs = Array(cdpPendingDialogHandlers.values)
        cdpPendingDialogHandlers.removeAll()
        cdpPendingFileQueue.removeAll()
        cdpDialogOpeningEvents.removeAll()
        for pending in pendingDialogs {
            pending.resolve(accept: false, promptText: nil)
        }
        evidenceRecorder.cancelAll()
        stopCDPServer()
        windowController?.cancelAllPendingNavigations()
        onLiveFrameUpdated?(nil, "HALTED · KILL SWITCH", nil, false)
        if let store {
            if let h = store.activeHandoff, h.status == .waiting {
                store.resolveHandoff(id: h.id, cancelled: true)
            }
            let agentTabIDs = store.tabs.filter { $0.isAgentOwned }.map(\.id)
            for id in agentTabIDs { store.closeTab(id: id) }
            store.recordEvent(
                actor: "user", action: "kill_switch", target: "all-agents",
                status: "blocked", detail: "Global Kill Switch (⌘⇧⎋) halted all agent tabs & workers",
                tokens: 0, owasp: "ASI10"
            )
        }
    }

    func requestTouchIDApproval(sheet: HitlSheetDTO, completion: @escaping @MainActor (Bool) -> Void) {
        let req = ApprovalRequest(
            id: UUID(),
            action: sheet.action,
            targetDomain: sheet.target_domain,
            payloadPreview: sheet.payload_preview,
            dataOrigin: sheet.data_origin,
            riskLevel: sheet.risk_level,
            completion: { [weak self] approved in
                if approved {
                    let ctx = LAContext()
                    ctx.touchIDAuthenticationAllowableReuseDuration = 0
                    var err: NSError?
                    if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
                        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Approve Kestrel agent action: \(sheet.action) on \(sheet.target_domain)") { success, _ in
                            Task { @MainActor in
                                let ts = success ? KestrelCoreBridge.isoTimestamp() : nil
                                self?.store?.recordEvent(
                                    actor: "hitl", action: sheet.action, target: sheet.target_domain,
                                    status: success ? "allowed" : "blocked",
                                    detail: success ? "Touch ID approved" : "Touch ID declined",
                                    tokens: 0, owasp: "ASI09",
                                    originatingPrompt: sheet.action, approvedAt: ts
                                )
                                completion(success)
                            }
                        }
                        return
                    }
                    // Fail closed when OS biometric/password authentication is unavailable.
                    self?.store?.recordEvent(actor: "hitl", action: sheet.action, target: sheet.target_domain, status: "blocked", detail: "Denied: deviceOwnerAuthentication unavailable", tokens: 0, owasp: "ASI09")
                    completion(false)
                    return
                }
                self?.store?.recordEvent(actor: "hitl", action: sheet.action, target: sheet.target_domain, status: "blocked", detail: "User denied sheet", tokens: 0, owasp: "ASI09")
                completion(false)
            }
        )
        guard let handler = pendingApprovalHandler else {
            store?.recordEvent(actor: "hitl", action: sheet.action, target: sheet.target_domain, status: "blocked", detail: "Denied: no approval UI presenter attached", tokens: 0, owasp: "ASI09")
            completion(false)
            return
        }
        handler(req)
    }

    private func startLocalMCPSocket() {
        let dir = KestrelPaths.appSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let sockPath = dir.appendingPathComponent("mcp.sock").path
        let tokPath = dir.appendingPathComponent("mcp.token").path
        unlink(sockPath)
        unlink(tokPath)

        // Generate ephemeral per-launch bearer token persisted with strict 0600 permissions.
        var rndBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, rndBytes.count, &rndBytes)
        let token = rndBytes.map { String(format: "%02x", $0) }.joined()
        self.socketToken = token
        let oldTokMask = umask(0o177)
        try? token.write(toFile: tokPath, atomically: true, encoding: .utf8)
        chmod(tokPath, 0o600)
        umask(oldTokMask)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = sockPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
            fputs("[Kestrel] mcp.sock disabled: path length \(bytes.count - 1) exceeds macOS AF_UNIX limit (\(maxLen)). Set a shorter KESTREL_DATA_DIR.\n", stderr)
            store?.recordEvent(actor: "mcp", action: "socket_error", target: sockPath, status: "blocked", detail: "AF_UNIX sun_path limit exceeded (\(bytes.count - 1) > \(maxLen))", tokens: 0, owasp: nil)
            close(fd); return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            for (i, b) in bytes.enumerated() { ptr[i] = UInt8(bitPattern: b) }
        }

        // Atomic 0600 socket creation via umask(0o177) around bind() (eliminates TOCTOU race).
        let oldMask = umask(0o177)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        umask(oldMask)
        guard bound == 0 else { close(fd); return }
        chmod(sockPath, 0o600)
        guard listen(fd, 32) == 0 else { close(fd); return }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        self.socketFD = fd

        let source = Self.makeAcceptSource(fd: fd) { [weak self] clientFD in
            self?.handleMCPClient(fd: clientFD, expectedToken: token)
        }
        source.resume()
        self.socketSource = source
    }

    private nonisolated static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private nonisolated static func makeAcceptSource(
        fd: Int32,
        onClient: @escaping @Sendable (Int32) -> Void
    ) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue.global(qos: .userInitiated))
        source.setEventHandler {
            while true {
                let clientFD = accept(fd, nil, nil)
                if clientFD < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                        if errno == EINTR { continue }
                    }
                    break
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    onClient(clientFD)
                }
            }
        }
        // Close fd strictly inside the cancel handler to avoid FD-reuse race with concurrent accept().
        source.setCancelHandler {
            close(fd)
        }
        return source
    }

    private nonisolated static func writeAllAndClose(fd: Int32, data: Data) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        Darwin.close(fd)
    }

    private nonisolated func handleMCPClient(fd: Int32, expectedToken: String) {
        // Bound concurrent in-flight MCP tool executions (socket read through response send)
        // so slow JS/navigation calls cannot accumulate unbounded work on @MainActor.
        guard mcpConnCounter.tryAcquire(limit: 16) else {
            AgentEngine.writeAllAndClose(fd: fd, data: Data("{\"ok\":false,\"error\":\"MCP server busy\"}\n".utf8))
            return
        }
        var handedOffToResponder = false
        defer {
            if !handedOffToResponder {
                mcpConnCounter.release()
            }
        }

        // Verify peer UID matches current process owner.
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0, euid == geteuid() else {
            Darwin.close(fd)
            return
        }

        // Enforce 5s read/write socket timeouts so idle clients cannot wedge GCD threads.
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        let maxBytes = 1024 * 1024
        while data.count < maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            data.append(contentsOf: chunk[0..<n])
            if chunk[0..<n].contains(0x0a) { break }
        }
        guard !data.isEmpty,
              let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tool = req["tool"] as? String else {
            Darwin.close(fd)
            return
        }
        let presentedToken = (req["token"] as? String) ?? ""
        guard Self.constantTimeEqual(presentedToken, expectedToken) else {
            AgentEngine.writeAllAndClose(fd: fd, data: Data("{\"ok\":false,\"error\":\"Unauthorized mcp.sock token\"}\n".utf8))
            return
        }
        let rawSessionID = (req["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionID = (rawSessionID?.isEmpty == false) ? String(rawSessionID!.prefix(64)) : "mcp-live"
        let args = req["arguments"] as? [String: Any] ?? [:]

        let navURL = args["url"] as? String
        let refID = args["ref_id"] as? String
        let valueStr = args["value"] as? String
        let toolName = args["name"] as? String
        let toolInputJSON = args["input"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let batchURLs = args["urls"] as? [String] ?? []
        let axQuery = args["query"] as? String
        let axViewportOnly = (args["viewport_only"] as? Bool) ?? false
        let axOffset = AgentEngine.parseEpochArg(args["offset"]) ?? 0
        let axLimit = AgentEngine.parseEpochArg(args["limit"]) ?? 64
        let axDiffFromEpoch = AgentEngine.parseEpochArg(args["diff_from_epoch"])
        let scrollDirection = (args["direction"] as? String) ?? "down"
        let scrollPixels = AgentEngine.parseEpochArg(args["pixels"]) ?? 800
        let waitSelector = args["selector"] as? String
        let waitTimeoutMs = AgentEngine.parseEpochArg(args["timeout_ms"]) ?? 5000
        let handoffReason = args["reason"] as? String
        let handoffTabID = args["tab_id"] as? String
        let requestedTabID = args["tab_id"] as? String
        let handoffIDFilter = args["handoff_id"] as? String
        let selectValue = args["value"] as? String
        let selectLabel = args["label"] as? String
        let pressKeyName = args["key"] as? String
        let camelGoal = (args["goal"] as? String) ?? "Read page"
        let camelURL = (args["url"] as? String) ?? "https://example.com"
        let camelDomText = (args["dom_text"] as? String) ?? ""
        let camelKeys = (args["keys"] as? [String]) ?? []

        // Non-blocking response responder: never parks a GCD worker thread on DispatchSemaphore.
        // Holds the mcpConnCounter slot until the tool actually finishes or times out.
        final class Responder: @unchecked Sendable {
            private let fd: Int32
            private let counter: ConnectionCounter
            private let lock = NSLock()
            private var done = false
            init(fd: Int32, counter: ConnectionCounter) {
                self.fd = fd
                self.counter = counter
            }
            func send(_ obj: [String: Any]) {
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                var out = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{\"ok\":false}".utf8)
                out.append(0x0a)
                AgentEngine.writeAllAndClose(fd: fd, data: out)
                counter.release()
            }
        }
        let responder = Responder(fd: fd, counter: mcpConnCounter)
        handedOffToResponder = true
        let waitSeconds = Self.mcpTimeoutSeconds(for: tool)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + waitSeconds) {
            responder.send(["ok": false, "error": "MCP tool timeout"])
        }

        @Sendable func finish(_ obj: [String: Any]) {
            responder.send(obj)
        }

        Task { @MainActor [weak self] in
            guard let self, let store = self.store else { finish(["ok": false, "error": "Store unavailable"]); return }
            if store.mdm.disableAgentMode && tool != "shield_stats" && tool != "agent_kill" {
                finish(["ok": false, "blocked": true, "reason": "Agent mode disabled by MDM policy (KestrelDisableAgentMode)"])
                return
            }

            if self.handleCDPCommand(tool: tool, args: args, store: store, finish: finish) {
                return
            }

            let resolveTargetWebView: @MainActor () -> (webView: WKWebView?, tabID: UUID?, error: String?) = {
                guard let wc = self.windowController else {
                    return (nil, nil, "No browser window available")
                }
                let scoped = AgentEngine.resolveSpaceScopedTabID(
                    rawTabID: requestedTabID,
                    tabs: store.tabs,
                    activeSpaceID: store.activeSpaceID,
                    activeTabID: store.activeTab?.id
                )
                switch scoped {
                case .success(let tid):
                    guard let wv = wc.webView(forTabID: tid) else {
                        return (nil, tid, "No WKWebView for target tab")
                    }
                    return (wv, tid, nil)
                case .failure(let msg):
                    return (nil, nil, msg.message)
                }
            }

            switch tool {
            case "tabs_list":
                finish([
                    "space": store.activeSpace.name,
                    "tabs": store.tabsInActiveSpace.map { ["id": $0.id.uuidString, "title": $0.title, "url": $0.urlString, "hibernated": $0.isHibernated, "active": $0.id == store.activeTabID] }
                ])
            case "tab_new":
                let targetRaw = navURL ?? "kestrel://start"
                let allowPrivate = ((args["allow_private_network"] as? Bool) == true) || store.activeSpace.allowPrivateNetwork
                let v = KestrelCoreBridge.validateURL(targetRaw, profile: store.activeSpace.policy.rawValue, allowPrivateNetwork: allowPrivate)
                guard v.allowed, let norm = v.normalized_url else {
                    store.recordDataAccess(origin: targetRaw, cookiesSpace: nil, blocked: true)
                    finish(["ok": false, "blocked": true, "reason": v.reason ?? "blocked", "owasp": v.owasp_id ?? "ASI01"])
                    return
                }
                let usedAllowPrivate = allowPrivate && Self.isPrivateOrLoopbackHost(v.host)
                Task { @MainActor in
                    let tab = store.openTab(urlString: norm, agentOwned: true)
                    let loaded = if let wc = self.windowController {
                        await wc.awaitExistingTabLoad(tabID: tab.id, timeoutSeconds: 8.0)
                    } else {
                        true
                    }
                    store.recordDataAccess(origin: norm, cookiesSpace: store.activeSpace.name)
                    if usedAllowPrivate {
                        store.recordEvent(actor: "mcp", action: "tab_new", target: norm, status: "ok", detail: "loaded=\(loaded) allow_private=true", tokens: 0, owasp: nil)
                    }
                    finish(["ok": true, "tab_id": tab.id.uuidString, "url": norm, "loaded": loaded])
                }
            case "tab_switch":
                let scoped = AgentEngine.resolveSpaceScopedTabID(
                    rawTabID: requestedTabID,
                    tabs: store.tabs,
                    activeSpaceID: store.activeSpaceID,
                    activeTabID: nil
                )
                switch scoped {
                case .success(let tid):
                    store.activeTabID = tid
                    self.windowController?.refreshAll()
                    let title = store.tabs.first(where: { $0.id == tid })?.title ?? ""
                    let url = store.tabs.first(where: { $0.id == tid })?.urlString ?? ""
                    finish(["ok": true, "tab_id": tid.uuidString, "title": title, "url": url])
                case .failure(let err):
                    finish(["ok": false, "blocked": err.isCrossSpace, "error": err.message, "owasp": err.isCrossSpace ? "ASI05" : NSNull()])
                }
            case "tab_close":
                let scoped = AgentEngine.resolveSpaceScopedTabID(
                    rawTabID: requestedTabID,
                    tabs: store.tabs,
                    activeSpaceID: store.activeSpaceID,
                    activeTabID: nil
                )
                switch scoped {
                case .success(let tid):
                    store.closeTab(id: tid)
                    self.windowController?.refreshAll()
                    finish(["ok": true, "closed_tab_id": tid.uuidString])
                case .failure(let err):
                    finish(["ok": false, "blocked": err.isCrossSpace, "error": err.message, "owasp": err.isCrossSpace ? "ASI05" : NSNull()])
                }
            case "shield_stats":
                let s = KestrelCoreBridge.shieldStats()
                finish(["backend": s.backend, "compiled_rules": s.compiled_rule_count, "slots": s.slot_count, "blocked": s.blocked_requests])
            case "webmcp_tools":
                let scoped = AgentEngine.resolveSpaceScopedTabID(
                    rawTabID: requestedTabID,
                    tabs: store.tabs,
                    activeSpaceID: store.activeSpaceID,
                    activeTabID: store.activeTab?.id
                )
                let targetTab: BrowserTabModel?
                switch scoped {
                case .success(let tid):
                    targetTab = store.tabs.first(where: { $0.id == tid })
                case .failure(let err):
                    finish(["ok": false, "blocked": err.isCrossSpace, "error": err.message])
                    return
                }
                let tools = targetTab?.webMCPTools.map {
                    [
                        "name": $0.name,
                        "description": $0.description,
                        "origin": $0.origin,
                        "readOnlyHint": $0.readOnlyHint,
                        "schemaHash": $0.schemaHash
                    ] as [String: Any]
                } ?? []
                finish(["tab_id": targetTab?.id.uuidString ?? NSNull(), "tools": tools])
            case "agent_kill":
                self.killAll()
                finish(["ok": true, "killed": true])
            case "navigate":
                if let u = navURL {
                    let allowPrivate = ((args["allow_private_network"] as? Bool) == true) || store.activeSpace.allowPrivateNetwork
                    let v = KestrelCoreBridge.validateURL(u, profile: store.activeSpace.policy.rawValue, allowPrivateNetwork: allowPrivate)
                    if v.allowed, let norm = v.normalized_url {
                        let usedAllowPrivate = allowPrivate && Self.isPrivateOrLoopbackHost(v.host)
                        if let rawTID = requestedTabID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTID.isEmpty {
                            let scoped = AgentEngine.resolveSpaceScopedTabID(
                                rawTabID: rawTID,
                                tabs: store.tabs,
                                activeSpaceID: store.activeSpaceID,
                                activeTabID: nil
                            )
                            switch scoped {
                            case .success(let tid):
                                Task { @MainActor in
                                    let loaded = if let wc = self.windowController {
                                        await wc.navigateAndAwaitLoad(tabID: tid, urlString: norm, timeoutSeconds: 8.0)
                                    } else {
                                        true
                                    }
                                    store.recordDataAccess(origin: norm, cookiesSpace: store.activeSpace.name)
                                    if usedAllowPrivate {
                                        store.recordEvent(actor: "mcp", action: "navigate", target: norm, status: "ok", detail: "loaded=\(loaded) allow_private=true", tokens: 0, owasp: nil)
                                    }
                                    finish(["ok": true, "tab_id": tid.uuidString, "url": norm, "loaded": loaded])
                                }
                            case .failure(let err):
                                finish(["ok": false, "blocked": err.isCrossSpace, "error": err.message, "owasp": err.isCrossSpace ? "ASI05" : NSNull()])
                            }
                        } else {
                            Task { @MainActor in
                                let tab = store.openTab(urlString: norm, agentOwned: true)
                                let loaded = if let wc = self.windowController {
                                    await wc.awaitExistingTabLoad(tabID: tab.id, timeoutSeconds: 8.0)
                                } else {
                                    true
                                }
                                store.recordDataAccess(origin: norm, cookiesSpace: store.activeSpace.name)
                                if usedAllowPrivate {
                                    store.recordEvent(actor: "mcp", action: "navigate", target: norm, status: "ok", detail: "loaded=\(loaded) allow_private=true", tokens: 0, owasp: nil)
                                }
                                finish(["ok": true, "tab_id": tab.id.uuidString, "url": norm, "loaded": loaded])
                            }
                        }
                    } else {
                        store.recordDataAccess(origin: u, cookiesSpace: nil, blocked: true)
                        finish(["ok": false, "blocked": true, "reason": v.reason ?? "blocked", "owasp": v.owasp_id ?? "ASI01"])
                    }
                } else {
                    finish(["ok": false, "error": "Missing url"])
                }
            case "ax_snapshot":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                let js = KestrelWebScripts.axSnapshotJS(
                    query: axQuery,
                    viewportOnly: axViewportOnly,
                    offset: axOffset,
                    limit: axLimit,
                    diffFromEpoch: axDiffFromEpoch
                )
                Task { @MainActor in
                    do {
                        let res = try await wv.evaluateJavaScript(js)
                        if let s = res as? String, let d = s.data(using: .utf8),
                           var obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                            let toks = (obj["token_estimate"] as? Int) ?? 0
                            let targetURL = wv.url?.absoluteString ?? store.activeTab?.urlString ?? ""
                            if let tid = resolved.tabID { obj["tab_id"] = tid.uuidString }
                            store.recordEvent(actor: "mcp", action: "ax_snapshot", target: targetURL, status: "ok", detail: "Live AXTree captured", tokens: toks, owasp: nil)
                            store.recordDataAccess(origin: targetURL, cookiesSpace: store.activeSpace.name)
                            finish(obj)
                        } else {
                            finish(["ok": false, "error": "Unexpected AXTree payload"])
                        }
                    } catch {
                        finish(["ok": false, "error": error.localizedDescription])
                    }
                }
            case "scroll_and_wait":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                let js = KestrelWebScripts.scrollAndWaitJS(direction: scrollDirection, pixels: scrollPixels)
                Task { @MainActor in
                    do {
                        let res = try await wv.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
                        finish(AgentEngine.parseActionResult(res))
                    } catch {
                        finish(["ok": false, "error": error.localizedDescription])
                    }
                }
            case "wait_for_selector":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView, let sel = waitSelector, !sel.isEmpty else {
                    finish(["ok": false, "error": resolved.error ?? "Missing webview or selector"]); return
                }
                let js = KestrelWebScripts.waitForSelectorJS(selector: sel, timeoutMs: waitTimeoutMs)
                Task { @MainActor in
                    do {
                        let res = try await wv.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
                        finish(AgentEngine.parseActionResult(res))
                    } catch {
                        finish(["ok": false, "error": error.localizedDescription])
                    }
                }
            case "extract_markdown":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                Task { @MainActor in
                    let res = try? await wv.evaluateJavaScript(KestrelWebScripts.extractMarkdownJS)
                    let rawText = (res as? String) ?? ""
                    let targetURL = wv.url?.absoluteString ?? store.activeTab?.urlString ?? ""
                    let quarantined = KestrelCoreBridge.quarantineMarkdown(rawText, sourceOrigin: targetURL)
                    store.recordDataAccess(origin: targetURL, cookiesSpace: store.activeSpace.name)
                    if quarantined.stripped_injections > 0 {
                        store.recordEvent(
                            actor: "camel",
                            action: "extract_quarantine",
                            target: targetURL,
                            status: "blocked",
                            detail: "Redacted \(quarantined.stripped_injections) suspicious markdown lines",
                            tokens: 0,
                            owasp: "ASI01"
                        )
                    }
                    finish([
                        "tab_id": resolved.tabID?.uuidString ?? NSNull(),
                        "url": targetURL,
                        "markdown": quarantined.markdown,
                        "stripped_injections": quarantined.stripped_injections,
                        "token_estimate": max(1, quarantined.markdown.count / 4)
                    ])
                }
            case "browser_links":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                Task { @MainActor in
                    let res = (try? await wv.evaluateJavaScript(KestrelWebScripts.extractLinksJS)) as? String ?? "[]"
                    finish(["ok": true, "tab_id": resolved.tabID?.uuidString ?? NSNull(), "links_json": res])
                }
            case "browser_detect_forms":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                Task { @MainActor in
                    let res = (try? await wv.evaluateJavaScript(KestrelWebScripts.detectFormsJS)) as? String ?? "[]"
                    finish(["ok": true, "tab_id": resolved.tabID?.uuidString ?? NSNull(), "forms_json": res])
                }
            case "browser_network_requests":
                let items = store.networkLog.prefix(50).map { ["url": $0.url, "method": $0.method, "status": $0.status, "source": $0.source, "detail": $0.detail] }
                finish(["ok": true, "requests": items])
            case "browser_console_messages":
                let items = store.consoleLog.prefix(50).map { ["level": $0.level, "message": $0.message, "source": $0.source] }
                finish(["ok": true, "messages": items])
            case "click_ref", "fill_ref", "select_option", "press_key", "hover_ref":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                let expectedEpoch = AgentEngine.parseEpochArg(args["epoch"])
                let expectedLabel = args["expected_label"] as? String
                if tool == "hover_ref" {
                    guard let r = refID else { finish(["ok": false, "error": "Missing ref_id"]); return }
                    let js = KestrelWebScripts.hoverRefJS(r, expectedEpoch: expectedEpoch, expectedLabel: expectedLabel)
                    Task { @MainActor in
                        let res = try? await wv.evaluateJavaScript(js)
                        finish(AgentEngine.parseActionResult(res))
                    }
                    return
                }
                let actionLabel: String
                let payloadPreview: String
                let actionJS: String
                switch tool {
                case "click_ref":
                    guard let r = refID else { finish(["ok": false, "error": "Missing ref_id"]); return }
                    actionLabel = "click"
                    payloadPreview = r
                    actionJS = KestrelWebScripts.clickRefJS(r, expectedEpoch: expectedEpoch, expectedLabel: expectedLabel, force: false)
                case "fill_ref":
                    guard let r = refID else { finish(["ok": false, "error": "Missing ref_id"]); return }
                    actionLabel = "fill"
                    payloadPreview = valueStr ?? r
                    actionJS = KestrelWebScripts.fillRefJS(r, value: valueStr ?? "", expectedEpoch: expectedEpoch, expectedLabel: expectedLabel)
                case "select_option":
                    guard let r = refID, (selectValue != nil || selectLabel != nil) else {
                        finish(["ok": false, "error": "Missing ref_id or value/label"]); return
                    }
                    actionLabel = "fill"
                    payloadPreview = selectValue ?? selectLabel ?? r
                    actionJS = KestrelWebScripts.selectOptionJS(r, value: selectValue, label: selectLabel, expectedEpoch: expectedEpoch, expectedLabel: expectedLabel)
                default: // press_key
                    guard let k = pressKeyName, !k.isEmpty else {
                        finish(["ok": false, "error": "Missing key"]); return
                    }
                    actionLabel = "click"
                    payloadPreview = k
                    actionJS = KestrelWebScripts.pressKeyJS(key: k, refID: refID, expectedEpoch: expectedEpoch, expectedLabel: expectedLabel)
                }
                let url = wv.url?.absoluteString ?? store.activeTab?.urlString ?? ""
                let approvedOrigin = KeychainAutofill.normalizeOrigin(url, allowLoopbackHTTP: true)
                let readOrigins = store.currentRunAccess.originsRead.isEmpty
                    ? [url]
                    : Array(store.currentRunAccess.originsRead).map { "https://\($0)" }
                let sensitivity = AgentEngine.classifyRunSensitivity(
                    keychainUsed: store.currentRunAccess.keychainUsed,
                    originsRead: store.currentRunAccess.originsRead
                )
                let decision = KestrelCoreBridge.evaluateCamel(
                    sessionID: sessionID, profile: store.activeSpace.policy.rawValue,
                    action: actionLabel,
                    targetURL: url, payload: payloadPreview,
                    sourceOrigins: readOrigins, sensitivity: sensitivity
                )
                let isFill = tool == "fill_ref" || tool == "select_option"
                let executeRefAction: @MainActor (Bool) -> Void = { approvedHITL in
                    Task { @MainActor in
                        let urlBefore = wv.url?.absoluteString ?? ""
                        let seqMark = store.networkSeq
                        let res = try? await wv.evaluateJavaScript(actionJS)
                        var parsed = AgentEngine.parseActionResult(res)
                        if approvedHITL {
                            parsed = AgentEngine.mergeHITLApproval(parsed)
                        }
                        if (parsed["ok"] as? Bool) == true {
                            await Self.waitForActionSettle(store: store, sinceSeq: seqMark, urlBefore: urlBefore, webView: wv)
                            parsed["verification"] = Self.buildVerificationPayload(
                                urlBefore: urlBefore,
                                urlAfter: wv.url?.absoluteString ?? "",
                                delta: store.networkDelta(sinceSeq: seqMark)
                            )
                        }
                        finish(parsed)
                    }
                }
                if !decision.allowed {
                    if decision.requires_hitl, let sheet = decision.hitl_sheet {
                        let preflightJS: String? = refID.map {
                            KestrelWebScripts.preflightRefJS(
                                $0,
                                isFill: isFill,
                                expectedEpoch: expectedEpoch,
                                expectedLabel: expectedLabel
                            )
                        }
                        Task { @MainActor in
                            if let preflightJS {
                                let preRes = try? await wv.evaluateJavaScript(preflightJS)
                                let preParsed = AgentEngine.parseActionResult(preRes)
                                guard (preParsed["ok"] as? Bool) == true else {
                                    finish(preParsed)
                                    return
                                }
                            }
                            self.requestTouchIDApproval(sheet: sheet) { approved in
                                guard approved else {
                                    store.recordDataAccess(origin: url, cookiesSpace: nil, blocked: true)
                                    finish(["ok": false, "verdict": "denied_by_user", "reason": "User denied HITL approval", "requires_hitl": true, "owasp": decision.owasp_id ?? "ASI09"])
                                    return
                                }
                                let currentOrigin = KeychainAutofill.normalizeOrigin(wv.url?.absoluteString ?? "", allowLoopbackHTTP: true)
                                guard currentOrigin == approvedOrigin, (wv.url?.absoluteString ?? "") == url else {
                                    store.recordDataAccess(origin: wv.url?.absoluteString ?? url, cookiesSpace: nil, blocked: true)
                                    finish(["ok": false, "verdict": "origin_changed", "reason": "Page navigated during Touch ID approval; action aborted", "owasp": "ASI09"])
                                    return
                                }
                                Task { @MainActor in
                                    if let preflightJS {
                                        let recheckRes = try? await wv.evaluateJavaScript(preflightJS)
                                        let recheckParsed = AgentEngine.parseActionResult(recheckRes)
                                        guard (recheckParsed["ok"] as? Bool) == true else {
                                            finish(recheckParsed)
                                            return
                                        }
                                    }
                                    executeRefAction(true)
                                }
                            }
                        }
                        return
                    }
                    store.recordDataAccess(origin: url, cookiesSpace: nil, blocked: true)
                    finish(["ok": false, "verdict": decision.verdict, "reason": decision.reason, "requires_hitl": decision.requires_hitl, "owasp": decision.owasp_id ?? "ASI09"])
                    return
                }
                executeRefAction(false)
            case "webmcp_invoke":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView, let name = toolName else {
                    finish(["ok": false, "error": resolved.error ?? "Missing webview or WebMCP tool name"]); return
                }
                let targetURL = wv.url?.absoluteString ?? store.activeTab?.urlString ?? ""
                let readOrigins = store.currentRunAccess.originsRead.isEmpty
                    ? [targetURL]
                    : Array(store.currentRunAccess.originsRead).map { "https://\($0)" }
                let sensitivity = AgentEngine.classifyRunSensitivity(
                    keychainUsed: store.currentRunAccess.keychainUsed,
                    originsRead: store.currentRunAccess.originsRead
                )
                // Only trust readOnlyHint to skip HITL on internal kestrel:// origin;
                // external pages MUST never self-declare away readonly HITL gating.
                let isTrustedInternalReadOnly = targetURL.lowercased().hasPrefix("kestrel://")
                    && store.activeTab?.webMCPTools.first(where: { $0.name == name })?.readOnlyHint == true
                let effectiveAction = (store.activeSpace.policy == .readonly && isTrustedInternalReadOnly && sensitivity == "public")
                    ? "extract"
                    : "webmcp_call"
                let decision = KestrelCoreBridge.evaluateCamel(
                    sessionID: sessionID,
                    profile: store.activeSpace.policy.rawValue,
                    action: effectiveAction,
                    targetURL: targetURL,
                    payload: "\(name):\(toolInputJSON)",
                    sourceOrigins: readOrigins,
                    sensitivity: sensitivity
                )
                let runInvoke: @MainActor () -> Void = {
                    let js = "if (!document.modelContext) return JSON.stringify({error:'No WebMCP context'}); const parsed = JSON.parse(inputJSON); const out = await document.modelContext.invokeTool(toolName, parsed); return JSON.stringify(out);"
                    let jsArgs: [String: Any] = ["toolName": name, "inputJSON": toolInputJSON]
                    Task { @MainActor in
                        do {
                            let val = try await wv.callAsyncJavaScript(js, arguments: jsArgs, in: nil, contentWorld: .page)
                            store.recordDataAccess(origin: targetURL, cookiesSpace: store.activeSpace.name)
                            store.recordEvent(actor: "webmcp", action: "invoke_tool", target: name, status: "ok", detail: "Same-origin tool executed", tokens: 45, owasp: "ASI04")
                            finish(["ok": true, "tool": name, "output": String(describing: val ?? "null")])
                        } catch {
                            finish(["ok": false, "error": error.localizedDescription])
                        }
                    }
                }
                if !decision.allowed {
                    if decision.requires_hitl, let sheet = decision.hitl_sheet {
                        self.requestTouchIDApproval(sheet: sheet) { approved in
                            guard approved else {
                                store.recordDataAccess(origin: targetURL, cookiesSpace: nil, blocked: true)
                                finish(["ok": false, "verdict": "denied_by_user", "reason": "User denied HITL approval", "requires_hitl": true, "owasp": decision.owasp_id ?? "ASI09"])
                                return
                            }
                            let liveURL = wv.url?.absoluteString ?? ""
                            guard liveURL == targetURL else {
                                store.recordDataAccess(origin: liveURL, cookiesSpace: nil, blocked: true)
                                finish(["ok": false, "verdict": "origin_changed", "reason": "Page navigated during Touch ID approval; WebMCP invocation aborted", "owasp": "ASI09"])
                                return
                            }
                            runInvoke()
                        }
                        return
                    }
                    store.recordDataAccess(origin: targetURL, cookiesSpace: nil, blocked: true)
                    finish(["ok": false, "verdict": decision.verdict, "reason": decision.reason, "requires_hitl": decision.requires_hitl, "owasp": decision.owasp_id ?? "ASI04"])
                    return
                }
                runInvoke()
            case "screenshot":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                let fullPage = (args["full_page"] as? Bool) == true
                let rawClip = args["clip"] as? [String: Any]
                let inlineImage = (args["inline_image"] as? Bool) ?? true
                Task { @MainActor in
                    await self.awaitPaintFrames(on: wv)
                    let image: NSImage?
                    var snapErr: Error?
                    if fullPage {
                        image = await self.captureFullPagePNG(on: wv)
                    } else {
                        let cfg = WKSnapshotConfiguration()
                        cfg.afterScreenUpdates = true
                        var targetClipSize: (width: Int, height: Int)?
                        if let parsedClip = Self.parseClipRect(rawClip) {
                            switch Self.makeClipConfiguration(
                                parsedClip: parsedClip,
                                scale: Self.parseClipScale(rawClip),
                                bounds: wv.bounds.size,
                                backingScaleFactor: wv.window?.backingScaleFactor ?? 1.0
                            ) {
                            case .success(let clipCfg):
                                cfg.rect = clipCfg.rect
                                cfg.snapshotWidth = NSNumber(value: clipCfg.snapshotWidth)
                                targetClipSize = (clipCfg.targetWidth, clipCfg.targetHeight)
                            case .failure(let err):
                                finish(["ok": false, "error": err.message])
                                return
                            }
                        }
                        let res = await self.takeSnapshotImage(on: wv, configuration: cfg)
                        if let rawImg = res.image, let targetClipSize {
                            image = Self.resampleSnapshotImage(rawImg, toPixelWidth: targetClipSize.width, pixelHeight: targetClipSize.height)
                        } else {
                            image = res.image
                        }
                        snapErr = res.error
                    }
                    guard let image, let png = Self.encodeSnapshotImage(image, format: "png", quality: 100.0) else {
                        finish(["ok": false, "error": snapErr?.localizedDescription ?? "Snapshot failed"]); return
                    }
                    let path = NSTemporaryDirectory() + "kestrel-snapshot-\(UUID().uuidString).png"
                    do {
                        try png.write(to: URL(fileURLWithPath: path), options: .atomic)
                        chmod(path, 0o600)
                        var payload: [String: Any] = [
                            "ok": true,
                            "path": path,
                            "bytes": png.count,
                            "note": "Prefer ax_snapshot to save ~1,380 tokens/step",
                        ]
                        if inlineImage && png.count <= 2 * 1024 * 1024 {
                            payload["inline_png_base64"] = png.base64EncodedString()
                        }
                        finish(payload)
                    } catch {
                        finish(["ok": false, "error": error.localizedDescription])
                    }
                }
            case "record_start":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView, let tid = resolved.tabID else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                let rawFormat = ((args["format"] as? String) ?? "gif").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard rawFormat == "gif" else {
                    finish(["ok": false, "error": EvidenceRecorderError.unsupportedFormat(rawFormat).localizedDescription]); return
                }
                let rawFPS = (args["fps"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue }
                let clampedFPS = EvidenceRecorder.clampFPS(rawFPS)
                let clampedWidth = EvidenceRecorder.clampMaxWidth(AgentEngine.parseEpochArg(args["max_width"]))
                let recID = self.evidenceRecorder.start(
                    tabID: tid,
                    webView: wv,
                    fps: clampedFPS,
                    maxWidth: clampedWidth,
                    format: rawFormat
                )
                store.recordEvent(
                    actor: "mcp",
                    action: "record_start",
                    target: wv.url?.absoluteString ?? tid.uuidString,
                    status: "ok",
                    detail: "id=\(recID) fps=\(clampedFPS) maxWidth=\(clampedWidth)",
                    tokens: 0,
                    owasp: nil
                )
                finish([
                    "ok": true,
                    "recording_id": recID,
                    "tab_id": tid.uuidString,
                    "fps": clampedFPS,
                    "max_width": clampedWidth,
                    "format": rawFormat,
                    "max_frames": EvidenceRecorder.maxFrames,
                    "max_duration_seconds": EvidenceRecorder.maxDurationSeconds,
                ])
            case "record_stop":
                let recID = args["recording_id"] as? String
                Task { @MainActor [weak self] in
                    guard let self else { finish(["ok": false, "error": "AgentEngine unavailable"]); return }
                    do {
                        let summary = try await self.evidenceRecorder.stopAsync(recordingID: recID)
                        store.recordEvent(
                            actor: "mcp",
                            action: "record_stop",
                            target: summary.path,
                            status: "ok",
                            detail: "id=\(summary.recordingID) frames=\(summary.frameCount) bytes=\(summary.bytes) durationMs=\(summary.durationMs)",
                            tokens: 0,
                            owasp: nil
                        )
                        finish(summary.dictionary)
                    } catch {
                        finish(["ok": false, "error": error.localizedDescription])
                    }
                }
            case "batch_extract":
                self.runBatchWithVisualFallback(urls: batchURLs, profile: store.activeSpace.policy.rawValue) { summary in
                    finish(summary)
                }
            case "camel_plan":
                let rawProfile = store.activeSpace.policy.rawValue
                let safeProfile: String
                switch rawProfile {
                case "readonly", "trusted", "lockdown":
                    safeProfile = rawProfile
                default:
                    safeProfile = "lockdown"
                }
                let raw = await Task.detached(priority: .userInitiated) {
                    KestrelCoreBridge.camelRunPipelineJSON(
                        sessionID: sessionID,
                        goal: camelGoal,
                        targetURL: camelURL,
                        domText: camelDomText,
                        keys: camelKeys,
                        profile: safeProfile
                    )
                }.value
                guard let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    finish(["ok": false, "error": "Failed to decode camel_plan report"])
                    return
                }
                let stripped = (obj["total_stripped_injections"] as? Int) ?? 0
                let completed = (obj["completed"] as? Bool) ?? false
                store.recordEvent(
                    actor: "camel",
                    action: "camel_plan",
                    target: camelURL,
                    status: completed ? "ok" : "blocked",
                    detail: "stripped=\(stripped) profile=\(safeProfile)",
                    tokens: 0,
                    owasp: stripped > 0 ? "ASI01" : nil,
                    originatingPrompt: camelGoal
                )
                finish(obj)
            case "camel_ai_plan":
                let goal = args["goal"] as? String ?? "Summarize page"
                let tier = KestrelAI.preferredTier()
                self.beginAgentRun(label: "camel_ai_plan")
                KestrelAI.runPrompt(tier: tier, prompt: "Return a concise JSON step plan for: \(goal)") { [weak self] out in
                    Task { @MainActor in
                        self?.endAgentRun(label: "camel_ai_plan")
                        store.recordEvent(actor: "ai", action: "camel_ai_plan", target: tier.rawValue, status: "ok", detail: String(out.prefix(120)), tokens: max(1, out.count / 4), owasp: nil, originatingPrompt: goal)
                        finish(["ok": true, "provider": tier.rawValue, "plan": out])
                    }
                }
            case "autofill_login":
                let resolved = resolveTargetWebView()
                guard let wv = resolved.webView else {
                    finish(["ok": false, "error": resolved.error ?? "No active WKWebView"]); return
                }
                let targetOrigin = KeychainAutofill.normalizeOrigin(wv.url?.absoluteString ?? "")
                guard !targetOrigin.isEmpty else {
                    finish(["ok": false, "injected": false, "reason": "Autofill restricted to https:// origins", "secret_exposed_to_llm": false])
                    return
                }
                let sheet = HitlSheetDTO(
                    action: "autofill_login",
                    target_domain: targetOrigin,
                    payload_preview: "(Keychain credential injected directly — secret hidden from LLM)",
                    data_origin: "macOS Keychain",
                    risk_level: "high"
                )
                self.requestTouchIDApproval(sheet: sheet) { approved in
                    guard approved else {
                        store.recordDataAccess(origin: targetOrigin, cookiesSpace: nil, blocked: true)
                        finish(["ok": false, "injected": false, "reason": "Touch ID approval denied", "secret_exposed_to_llm": false])
                        return
                    }
                    let approvedTs = KestrelCoreBridge.isoTimestamp()
                    Task { @MainActor in
                        let res = await KeychainAutofill.fillActivePage(webView: wv, expectedOrigin: targetOrigin)
                        let succeeded = (res["ok"] as? Bool) == true
                        store.recordEvent(
                            actor: "keychain", action: "autofill_login", target: targetOrigin,
                            status: succeeded ? "allowed" : "blocked",
                            detail: "Secret kept hidden from LLM", tokens: 0, owasp: "ASI03",
                            originatingPrompt: "autofill_login", approvedAt: approvedTs
                        )
                        store.recordDataAccess(
                            origin: targetOrigin,
                            keychain: succeeded,
                            cookiesSpace: succeeded ? store.activeSpace.name : nil,
                            blocked: !succeeded
                        )
                        finish(res)
                    }
                }
            case "handoff_to_human":
                let tabID: UUID
                if let rawID = handoffTabID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
                    guard let parsed = UUID(uuidString: rawID),
                          store.tabs.contains(where: { $0.id == parsed }) else {
                        finish(["ok": false, "error": "Tab not found"]); return
                    }
                    tabID = parsed
                } else if let activeID = store.activeTab?.id {
                    tabID = activeID
                } else {
                    finish(["ok": false, "error": "No active tab for human handoff"]); return
                }
                let reason = handoffReason.flatMap {
                    let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.isEmpty ? nil : t
                } ?? "Human action required"
                if let wc = self.windowController {
                    wc.surfaceTabForHumanHandoff(tabID: tabID, reason: reason)
                } else if let tab = store.tabs.first(where: { $0.id == tabID }) {
                    _ = store.beginHandoff(tabID: tab.id, url: tab.urlString, reason: reason)
                }
                guard let state = store.activeHandoff else {
                    finish(["ok": false, "error": "Failed to start human handoff"]); return
                }
                finish(AgentEngine.handoffPayload(state))
            case "handoff_status":
                guard let state = store.activeHandoff else {
                    finish(["ok": true, "status": "none"]); return
                }
                if let rawFilter = handoffIDFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !rawFilter.isEmpty {
                    guard let filterUUID = UUID(uuidString: rawFilter), state.id == filterUUID else {
                        finish(["ok": false, "error": "Handoff not found", "status": "none"]); return
                    }
                }
                finish(AgentEngine.handoffPayload(state))
            case "filters_update":
                Task { @MainActor [weak self] in
                    let raw = await Task.detached(priority: .userInitiated) {
                        KestrelCoreBridge.filtersUpdateJSON()
                    }.value
                    guard self != nil else { return }
                    store.compileContentRuleLists {
                        if let d = raw.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                            finish(obj)
                        } else {
                            finish(["ok": true])
                        }
                    }
                }
            default:
                finish(["ok": false, "error": "Unsupported live tool: \(tool)"])
            }
        }
    }

    /// Dual-Lane Adaptive Router (PRD FR-07): runs Zero-Paint batch first, then automatically
    /// promotes any `fallback_required` URLs into the offscreen Visual WKWebView lane using the
    /// proxy-attached ephemeral Agent Sandbox store, compiled adblock rule lists, and real didFinish wait.
    func runBatchWithVisualFallback(
        urls: [String],
        profile: String,
        completion: @escaping @MainActor ([String: Any]) -> Void
    ) {
        beginAgentRun(label: "batch_extract(\(urls.count))")
        Task { @MainActor [weak self] in
            let raw = await Task.detached(priority: .userInitiated) {
                KestrelCoreBridge.poolRunJSON(urls: urls, maxWorkers: 5, profile: profile)
            }.value
            guard let self,
                  let data = raw.data(using: .utf8),
                  var summary = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                self?.endAgentRun(label: "batch_extract")
                completion(["ok": false, "error": "Worker pool JSON parse failed"])
                return
            }

            if var results = summary["results"] as? [[String: Any]], let store = self.store {
                let sandboxSpace = store.spaces.first(where: { $0.isEphemeral })
                    ?? SpaceModel(id: UUID(), name: "Agent Sandbox", dataStoreID: nil, policy: .lockdown, isEphemeral: true, shieldEnabled: true)
                let sandboxStore = store.dataStore(for: sandboxSpace)
                let ruleLists = store.compiledRuleLists
                let shieldWorld = WKContentWorld.world(name: "kestrel-shield")
                let scriptletJS = TabWebViewHost.cachedScriptletJS
                var sharedFallbackWV: WKWebView?
                defer {
                    sharedFallbackWV?.stopLoading()
                    sharedFallbackWV?.navigationDelegate = nil
                    self.offscreenWindow?.contentView = nil
                }

                var promotedCount = 0
                for i in results.indices {
                    guard (results[i]["status"] as? String) == "fallback_required",
                          let urlStr = results[i]["url"] as? String,
                          promotedCount < 3 else { continue }
                    let check = KestrelCoreBridge.validateURL(urlStr, profile: profile)
                    guard check.allowed, let norm = check.normalized_url, let url = URL(string: norm) else {
                        results[i]["visual_promoted"] = false
                        results[i]["fallback_reason"] = check.reason ?? "Blocked by URL Guard"
                        continue
                    }

                    promotedCount += 1
                    let reason = (results[i]["fallback_reason"] as? String) ?? "Adaptive visual fallback"
                    store.recordEvent(actor: "router", action: "visual_fallback", target: norm, status: "ok", detail: reason, tokens: 0, owasp: "ASI08")

                    // Reuse one warm offscreen WKWebView across fallback URLs in the same batch.
                    let wv: WKWebView
                    if let existing = sharedFallbackWV {
                        existing.stopLoading()
                        wv = existing
                    } else {
                        let cfg = WKWebViewConfiguration()
                        cfg.websiteDataStore = sandboxStore
                        cfg.preferences.inactiveSchedulingPolicy = .none
                        cfg.defaultWebpagePreferences.allowsContentJavaScript = (profile != "lockdown")
                        for list in ruleLists { cfg.userContentController.add(list) }
                        cfg.userContentController.addUserScript(
                            WKUserScript(source: "if (location.protocol !== 'kestrel:') {\n\(scriptletJS)\n}", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: shieldWorld)
                        )
                        wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: cfg)
                        sharedFallbackWV = wv
                        self.ensureOffscreenVisualHost(webView: wv)
                    }
                    self.onLiveFrameUpdated?(nil, "LIVE · VISUAL LANE", norm, true)
                    let waiter = NavigationWaiter()
                    await waiter.wait(on: wv, url: url, profile: profile, timeoutSeconds: 5.0)
                    let snapImage = try? await wv.takeSnapshot(configuration: nil)
                    self.onLiveFrameUpdated?(snapImage, "CAPTURED · VISUAL LANE", norm, true)
                    if let snap = try? await wv.evaluateJavaScript(KestrelWebScripts.axSnapshotJS) as? String,
                       let sd = snap.data(using: .utf8),
                       let sobj = try? JSONSerialization.jsonObject(with: sd) as? [String: Any] {
                        let rawAX = (sobj["ax_text"] as? String) ?? (results[i]["ax_text"] as? String) ?? ""
                        let safeAX = KestrelCoreBridge.quarantineMarkdown(rawAX, sourceOrigin: norm)
                        results[i]["visual_promoted"] = true
                        results[i]["proxy_isolated"] = store.isProxyActive
                        results[i]["shield_slots"] = ruleLists.count
                        results[i]["lane"] = "authenticated_visual"
                        results[i]["ax_text"] = safeAX.markdown
                        results[i]["stripped_injections"] = ((results[i]["stripped_injections"] as? Int) ?? 0) + safeAX.stripped_injections
                        results[i]["token_estimate"] = sobj["token_estimate"] ?? results[i]["token_estimate"] ?? 0
                    }
                }
                summary["results"] = results
                summary["visual_promoted_count"] = promotedCount
                store.recordWorkerRun(
                    urlCount: urls.count,
                    zeroPaintOk: (summary["zero_paint_ok"] as? Int) ?? 0,
                    visualPromoted: promotedCount,
                    blockedCount: (summary["blocked_count"] as? Int) ?? 0,
                    totalTokens: (summary["total_tokens_est"] as? Int) ?? 0,
                    wallTimeMs: (summary["wall_time_ms"] as? Int) ?? 0
                )
            }

            self.endAgentRun(label: "batch_extract")
            if self.activeAgentTasks == 0 {
                self.onLiveFrameUpdated?(nil, "IDLE · NO ACTIVE LANE", nil, false)
            }
            completion(summary)
        }
    }

    var activeTaskCount: Int { activeAgentTasks }

    struct TabScopeError: Error, Equatable {
        let message: String
        let isCrossSpace: Bool
    }

    nonisolated static func resolveSpaceScopedTabID(
        rawTabID: String?,
        tabs: [BrowserTabModel],
        activeSpaceID: UUID,
        activeTabID: UUID?
    ) -> Result<UUID, TabScopeError> {
        guard let raw = rawTabID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            if let fallback = activeTabID,
               tabs.contains(where: { $0.id == fallback && $0.spaceID == activeSpaceID }) {
                return .success(fallback)
            }
            return .failure(TabScopeError(message: "Missing tab_id and no active tab in Space", isCrossSpace: false))
        }
        guard let parsed = UUID(uuidString: raw) else {
            return .failure(TabScopeError(message: "Invalid tab_id UUID", isCrossSpace: false))
        }
        guard let tab = tabs.first(where: { $0.id == parsed }) else {
            return .failure(TabScopeError(message: "Tab not found", isCrossSpace: false))
        }
        guard tab.spaceID == activeSpaceID else {
            return .failure(TabScopeError(message: "Cross-Space tab access denied", isCrossSpace: true))
        }
        return .success(tab.id)
    }

    nonisolated static func mcpTimeoutSeconds(for tool: String) -> Double {
        switch tool {
        case "click_ref", "fill_ref", "select_option", "press_key", "autofill_login":
            return 30
        case "cdp_navigate", "cdp_create_target", "cdp_reload", "cdp_screenshot", "cdp_print_pdf", "screenshot", "record_stop":
            return 15
        case "navigate", "tab_new", "batch_extract", "filters_update", "handoff_to_human", "wait_for_selector":
            return 12
        case "cdp_eval", "cdp_get_content", "cdp_set_viewport", "cdp_clear_viewport":
            return 10
        default:
            return 6
        }
    }

    nonisolated static func classifyRunSensitivity(keychainUsed: Bool, originsRead: Set<String>) -> String {
        if keychainUsed { return "secret" }
        let sensitiveKeywords = ["mail.", "gmail.", "outlook.", "slack.", "notion.", "linear.", "jira.", "bank", "billing.", "console.", "admin.", "internal", "localhost", "127.0.0.1"]
        for host in originsRead {
            let hl = host.lowercased()
            if sensitiveKeywords.contains(where: { hl.contains($0) }) || hl.hasSuffix(".local") {
                return "internal"
            }
        }
        return "public"
    }

    /// Bounded adaptive settle replacing blind 300 ms sleeps after click/fill.
    /// Exits early as soon as a navigation or network event fires, capped at 350 ms.
    @MainActor
    private static func waitForActionSettle(
        store: BrowserStore,
        sinceSeq: UInt64,
        urlBefore: String,
        webView: WKWebView,
        maxWaitMs: Int = 350
    ) async {
        let stepNs: UInt64 = 30_000_000 // 30 ms
        let maxSteps = max(1, maxWaitMs / 30)
        for step in 0..<maxSteps {
            try? await Task.sleep(nanoseconds: stepNs)
            let urlChanged = (webView.url?.absoluteString ?? "") != urlBefore
            let hasNetDelta = store.networkSeq > sinceSeq
            if urlChanged || hasNetDelta {
                // Give one brief trailing tick for companion XHR statuses to arrive.
                try? await Task.sleep(nanoseconds: 30_000_000)
                return
            }
            if step >= 4 && !webView.isLoading {
                return
            }
        }
    }

    nonisolated static func parseEpochArg(_ raw: Any?) -> Int? {
        (raw as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue }
    }

    nonisolated static func parseActionResult(_ raw: Any?) -> [String: Any] {
        guard let str = raw as? String,
              let data = str.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["ok"] is Bool else {
            return ["ok": false, "reason": "invalid_script_result"]
        }
        return obj
    }

    nonisolated static func mergeHITLApproval(_ parsed: [String: Any]) -> [String: Any] {
        var merged = parsed
        merged["approved_hitl"] = true
        return merged
    }

    nonisolated static func sanitizeDeltaURL(_ raw: String) -> String {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme, !scheme.isEmpty else {
            let base: String
            if let cutIdx = raw.firstIndex(where: { $0 == "?" || $0 == "#" }) {
                base = String(raw[..<cutIdx])
            } else {
                base = raw
            }
            let prefix: String
            let remainder: String
            if let schemeRange = base.range(of: "://"),
               !base[..<schemeRange.lowerBound].contains("/") {
                prefix = String(base[..<schemeRange.upperBound])
                remainder = String(base[schemeRange.upperBound...])
            } else if base.hasPrefix("//") {
                prefix = "//"
                remainder = String(base.dropFirst(2))
            } else {
                prefix = ""
                remainder = base
            }
            let stripped: String
            if let slashIdx = remainder.firstIndex(of: "/") {
                let authority = remainder[..<slashIdx]
                let path = remainder[slashIdx...]
                if let atIdx = authority.lastIndex(of: "@") {
                    let cleanAuthority = authority[authority.index(after: atIdx)...]
                    stripped = (cleanAuthority.isEmpty ? "" : prefix + String(cleanAuthority)) + String(path)
                } else {
                    stripped = base
                }
            } else if let atIdx = remainder.lastIndex(of: "@") {
                let cleanAuthority = String(remainder[remainder.index(after: atIdx)...])
                stripped = cleanAuthority.isEmpty ? "" : (prefix + cleanAuthority)
            } else {
                stripped = base
            }
            return stripped.isEmpty ? "" : stripped
        }
        var sanitized = URLComponents()
        sanitized.scheme = scheme
        sanitized.host = components.host
        sanitized.port = components.port
        sanitized.percentEncodedPath = components.percentEncodedPath
        return sanitized.string ?? ""
    }

    nonisolated static func handoffPayload(_ state: HandoffState) -> [String: Any] {
        return [
            "ok": true,
            "handoff_id": state.id.uuidString,
            "tab_id": state.tabID.uuidString,
            "url": sanitizeDeltaURL(state.url),
            "reason": state.reason,
            "status": state.status.rawValue,
            "created_at": KestrelCoreBridge.isoTimestamp(state.createdAt),
        ]
    }

    nonisolated static func buildVerificationPayload(
        urlBefore: String,
        urlAfter: String,
        delta: [NetworkLogEntry]
    ) -> [String: Any] {
        let requests: [[String: String]] = delta.map { entry in
            [
                "url": sanitizeDeltaURL(entry.url),
                "method": entry.method,
                "status": entry.status,
                "source": entry.source,
            ]
        }
        let hasServerError = delta.contains { entry in
            guard let token = entry.status.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").first,
                  let code = Int(token) else {
                return false
            }
            return code >= 400
        }
        let model = ActionVerificationDelta(
            urlBefore: sanitizeDeltaURL(urlBefore),
            urlAfter: sanitizeDeltaURL(urlAfter),
            urlChanged: urlBefore != urlAfter,
            networkRequests: requests,
            hasServerError: hasServerError
        )
        return model.dictionary
    }

    deinit {
        if let source = socketSource {
            source.cancel()
        } else if socketFD >= 0 {
            close(socketFD)
        }
    }
}
