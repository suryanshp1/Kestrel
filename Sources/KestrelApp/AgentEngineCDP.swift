import AppKit
import Foundation
import WebKit

/// Native Kestrel CDP bridge over the existing 0600 Unix `mcp.sock` IPC channel.
/// Lets Playwright (`connectOverCDP`) and Puppeteer (`puppeteer.connect`) drive
/// Kestrel's own `WKWebView` tabs directly — zero external browser installs required.
@MainActor
extension AgentEngine {
    func resolveBundledKestrelCLI() -> URL? {
        if let exeURL = Bundle.main.executableURL {
            let sibling = exeURL.deletingLastPathComponent().appendingPathComponent("kestrel")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        #if DEBUG
        let devRelease = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("target/release/kestrel")
        if FileManager.default.isExecutableFile(atPath: devRelease.path) {
            return devRelease
        }
        #endif
        return nil
    }

    private func resolveCDPCookieStore(
        args: [String: Any],
        targetIDStr: String?,
        targetUUID: UUID?,
        store: BrowserStore
    ) -> Result<(dataStore: WKWebsiteDataStore, contextID: String?), CDPCookieStoreError> {
        let rawContextID = (args["browser_context_id"] as? String) ?? (args["browserContextId"] as? String)
        if let rawContextID {
            let trimmed = rawContextID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return .failure(.invalidContext("Empty browserContextId"))
            }
            if trimmed == "kestrel-default-context" {
                return .success((store.dataStore(for: store.activeSpace), nil))
            }
            guard store.hasCDPContext(id: trimmed) else {
                return .failure(.invalidContext("Browser context not found: \(trimmed)"))
            }
            return .success((store.dataStore(forContextID: trimmed), trimmed))
        }
        if let targetIDStr, !targetIDStr.isEmpty {
            guard let id = targetUUID, let tab = store.tabs.first(where: { $0.id == id }) else {
                return .failure(.targetNotFound)
            }
            if let ctxID = tab.browserContextID, !ctxID.isEmpty, ctxID != "kestrel-default-context" {
                guard store.hasCDPContext(id: ctxID) else {
                    return .failure(.invalidContext("Browser context not found: \(ctxID)"))
                }
                return .success((store.dataStore(forContextID: ctxID), ctxID))
            }
            let space = store.spaces.first(where: { $0.id == tab.spaceID }) ?? store.activeSpace
            return .success((store.dataStore(for: space), nil))
        }
        return .success((store.dataStore(for: store.activeSpace), nil))
    }

    private enum CDPCookieStoreError: Error {
        case targetNotFound
        case invalidContext(String)

        var message: String {
            switch self {
            case .targetNotFound: return "Target not found"
            case .invalidContext(let msg): return msg
            }
        }
    }

    static func isPrivateOrLoopbackHost(_ rawHost: String?) -> Bool {
        guard let rawHost else { return false }
        var hl = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hl.hasPrefix("[") && hl.hasSuffix("]") {
            hl.removeFirst()
            hl.removeLast()
        }
        while hl.hasSuffix(".") { hl.removeLast() }
        if hl == "localhost"
            || hl.hasSuffix(".localhost")
            || hl.hasSuffix(".local")
            || hl.hasSuffix(".internal")
            || hl.hasSuffix(".home.arpa")
            || hl == "0.0.0.0" {
            return true
        }
        var addr4 = in_addr()
        if hl.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            let a = (ip >> 24) & 0xff
            let b = (ip >> 16) & 0xff
            return a == 127
                || a == 10
                || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168)
                || (a == 100 && (64...127).contains(b))
                || (a == 169 && b == 254)
                || a == 0
        }
        var addr6 = in6_addr()
        if hl.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isLoopback6 = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMapped4 = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            if isMapped4 {
                let mapped = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                return isPrivateOrLoopbackHost(mapped)
            }
            let isULA = (bytes[0] & 0xfe) == 0xfc
            let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
            return isLoopback6 || isULA || isLinkLocal
        }
        return false
    }

    func handleCDPCommand(
        tool: String,
        args: [String: Any],
        store: BrowserStore,
        finish: @escaping @Sendable ([String: Any]) -> Void
    ) -> Bool {
        guard tool.hasPrefix("cdp_") else { return false }

        // Accept both snake_case (`target_id`) and CDP camelCase (`targetId`).
        let rawTargetID = (args["target_id"] as? String) ?? (args["targetId"] as? String)
        let targetIDStr = rawTargetID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetUUID = targetIDStr.flatMap { $0.isEmpty ? nil : UUID(uuidString: $0) }

        switch tool {
        case "cdp_create_context":
            guard let rawCID = (args["context_id"] as? String) ?? (args["browserContextId"] as? String) else {
                finish(["ok": false, "error": "Missing context_id"])
                return true
            }
            let cid = rawCID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cid.isEmpty else {
                finish(["ok": false, "error": "Empty context_id"])
                return true
            }
            if cid != "kestrel-default-context" {
                _ = store.createCDPContext(id: cid)
            }
            finish(["ok": true, "browserContextId": cid])
            return true

        case "cdp_dispose_context":
            guard let rawCID = (args["context_id"] as? String) ?? (args["browserContextId"] as? String) else {
                finish(["ok": false, "error": "Missing context_id"])
                return true
            }
            let cid = rawCID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cid.isEmpty else {
                finish(["ok": false, "error": "Empty context_id"])
                return true
            }
            if cid != "kestrel-default-context" {
                let tabIDsToClose = store.tabs.filter { $0.browserContextID == cid }.map(\.id)
                for tid in tabIDsToClose {
                    cleanupCDPInteractionState(for: tid)
                    evidenceRecorder.cancelForTab(tabID: tid)
                    closeCDPViewportWindow(for: tid)
                    store.closeTab(id: tid)
                }
                store.disposeCDPContext(id: cid)
            }
            finish(["ok": true])
            return true

        case "cdp_list_targets":
            let tabs = store.tabsInActiveSpace.map { t -> [String: Any] in
                [
                    "targetId": t.id.uuidString,
                    "title": t.title,
                    "url": t.urlString,
                    "type": "page",
                    "attached": t.id == store.activeTabID,
                ]
            }
            finish(["ok": true, "space": store.activeSpace.name, "targets": tabs])
            return true

        case "cdp_create_target":
            let rawURL = ((args["url"] as? String) ?? "about:blank").trimmingCharacters(in: .whitespacesAndNewlines)
            let isBlank = rawURL.isEmpty || rawURL == "about:blank" || rawURL == "kestrel://start"
            let finalURL: String
            let usedAllowPrivate: Bool
            if isBlank {
                finalURL = "about:blank"
                usedAllowPrivate = false
            } else {
                let allowPrivate = ((args["allow_private_network"] as? Bool) == true) || store.activeSpace.allowPrivateNetwork
                let check = KestrelCoreBridge.validateURL(rawURL, profile: store.activeSpace.policy.rawValue, allowPrivateNetwork: allowPrivate)
                guard check.allowed, let norm = check.normalized_url else {
                    store.recordDataAccess(origin: rawURL, cookiesSpace: nil, blocked: true)
                    finish(["ok": false, "blocked": true, "error": check.reason ?? "Blocked by URL Guard", "owasp": check.owasp_id ?? "ASI01"])
                    return true
                }
                finalURL = norm
                usedAllowPrivate = allowPrivate && Self.isPrivateOrLoopbackHost(check.host)
            }
            let bg = (args["background"] as? Bool) ?? false
            let previousActive = store.activeTabID
            let openURL = rawURL == "kestrel://start" ? "kestrel://start" : finalURL
            let rawCtxID = ((args["browser_context_id"] as? String) ?? (args["browserContextId"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let browserContextID = (rawCtxID?.isEmpty == false && rawCtxID != "kestrel-default-context") ? rawCtxID : nil
            if let ctxID = browserContextID, !store.hasCDPContext(id: ctxID) {
                finish(["ok": false, "error": "Browser context not found: \(ctxID)"])
                return true
            }
            let tab = store.openTab(urlString: openURL, agentOwned: true, browserContextID: browserContextID)
            if bg, let prev = previousActive {
                store.activeTabID = prev
            }
            if let wc = windowController, openURL != "about:blank" {
                Task { @MainActor in
                    let loaded = await wc.awaitExistingTabLoad(tabID: tab.id, timeoutSeconds: 10.0)
                    let liveURL = wc.webView(forTabID: tab.id)?.url?.absoluteString ?? openURL
                    let liveTitle = wc.webView(forTabID: tab.id)?.title ?? tab.title
                    let detail = usedAllowPrivate ? "CDP target created allow_private=true" : "CDP target created"
                    store.recordEvent(actor: "cdp", action: "create_target", target: liveURL, status: "ok", detail: detail, tokens: 0, owasp: nil)
                    finish(["ok": true, "targetId": tab.id.uuidString, "url": liveURL, "title": liveTitle, "loaded": loaded])
                }
            } else {
                let baseDetail = openURL == "about:blank" ? "CDP blank target created" : "CDP target created"
                let detail = usedAllowPrivate ? "\(baseDetail) allow_private=true" : baseDetail
                store.recordEvent(actor: "cdp", action: "create_target", target: openURL, status: "ok", detail: detail, tokens: 0, owasp: nil)
                finish(["ok": true, "targetId": tab.id.uuidString, "url": openURL, "title": tab.title, "loaded": true])
            }
            return true

        case "cdp_close_target":
            guard let id = targetUUID, store.tabs.contains(where: { $0.id == id }) else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
            cleanupCDPInteractionState(for: id)
            evidenceRecorder.cancelForTab(tabID: id)
            closeCDPViewportWindow(for: id)
            store.closeTab(id: id)
            finish(["ok": true, "success": true])
            return true

        case "cdp_activate_target":
            guard let id = targetUUID, let tab = store.tabs.first(where: { $0.id == id }) else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
            store.activeSpaceID = tab.spaceID
            store.activeTabID = tab.id
            windowController?.window?.makeKeyAndOrderFront(nil)
            finish(["ok": true, "targetId": id.uuidString])
            return true

        case "cdp_navigate":
            guard let rawURL = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
                finish(["ok": false, "error": "Missing url"])
                return true
            }
            let isBlank = rawURL == "about:blank" || rawURL == "kestrel://start"
            let finalURL: String
            let usedAllowPrivate: Bool
            if isBlank {
                finalURL = "about:blank"
                usedAllowPrivate = false
            } else {
                let allowPrivate = ((args["allow_private_network"] as? Bool) == true) || store.activeSpace.allowPrivateNetwork
                let check = KestrelCoreBridge.validateURL(rawURL, profile: store.activeSpace.policy.rawValue, allowPrivateNetwork: allowPrivate)
                guard check.allowed, let norm = check.normalized_url else {
                    store.recordDataAccess(origin: rawURL, cookiesSpace: nil, blocked: true)
                    finish(["ok": false, "blocked": true, "error": check.reason ?? "Blocked by URL Guard", "owasp": check.owasp_id ?? "ASI01"])
                    return true
                }
                finalURL = norm
                usedAllowPrivate = allowPrivate && Self.isPrivateOrLoopbackHost(check.host)
            }
            let resolvedID = targetUUID ?? store.activeTabID
            guard let wc = windowController, let id = resolvedID else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            clearCDPQueuedFiles(for: id)
            Task { @MainActor in
                let navURL = rawURL == "kestrel://start" ? "kestrel://start" : finalURL
                if navURL.hasPrefix("kestrel://"), self.closeCDPViewportWindow(for: id) {
                    wc.restoreTabFromCDPViewport(tabID: id)
                }
                let loaded = await wc.navigateAndAwaitLoad(tabID: id, urlString: navURL, timeoutSeconds: 12.0)
                let wv = wc.webView(forTabID: id)
                let liveURL = wv?.url?.absoluteString ?? finalURL
                let liveTitle = wv?.title ?? ""
                store.recordDataAccess(origin: liveURL, cookiesSpace: store.activeSpace.name)
                let detail = usedAllowPrivate ? "loaded=\(loaded) allow_private=true" : "loaded=\(loaded)"
                store.recordEvent(actor: "cdp", action: "navigate", target: liveURL, status: "ok", detail: detail, tokens: 0, owasp: nil)
                finish([
                    "ok": true,
                    "targetId": id.uuidString,
                    "frameId": id.uuidString,
                    "url": liveURL,
                    "title": liveTitle,
                    "loaded": loaded,
                ])
            }
            return true

        case "cdp_reload":
            let resolvedID = targetUUID ?? store.activeTabID
            guard let wc = windowController, let id = resolvedID else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            clearCDPQueuedFiles(for: id)
            Task { @MainActor in
                let loaded = await wc.reloadAndAwaitLoad(tabID: id, timeoutSeconds: 12.0)
                let wv = wc.webView(forTabID: id)
                finish([
                    "ok": true,
                    "url": wv?.url?.absoluteString ?? "",
                    "title": wv?.title ?? "",
                    "loaded": loaded,
                ])
            }
            return true

        case "cdp_eval":
            guard let expression = args["expression"] as? String else {
                finish(["ok": false, "error": "Missing expression"])
                return true
            }
            guard let wv = windowController?.webView(forTabID: targetUUID) else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            if wv.url?.scheme?.lowercased() == "kestrel" {
                store.recordEvent(actor: "cdp", action: "eval_blocked", target: wv.url?.absoluteString ?? "kestrel://", status: "blocked", detail: "Blocked cdp_eval on privileged internal kestrel:// origin", tokens: 0, owasp: "ASI05")
                finish(["ok": false, "blocked": true, "error": "CDP script evaluation is prohibited on internal kestrel:// pages"])
                return true
            }
            store.recordEvent(actor: "cdp", action: "eval", target: wv.url?.absoluteString ?? "unknown", status: "ok", detail: "CDP script eval (\(expression.count) chars)", tokens: 0, owasp: nil)
            let awaitPromise = (args["await_promise"] as? Bool) ?? false
            let returnByValue = (args["return_by_value"] as? Bool) ?? true
            let callThisObjectID = (args["object_id"] as? String) ?? ""
            let helperJS = """
            window.__kestrelCdpObjs = window.__kestrelCdpObjs || Object.create(null);
            window.__kestrelCdpObjKeys = window.__kestrelCdpObjKeys || [];
            window.__kestrelCdpSeq = window.__kestrelCdpSeq || 1;
            const __pack = (__val, __rbv) => {
                if (__val === undefined) return JSON.stringify({ ok: true, type: 'undefined', isUndefined: true });
                if (__val === null) return JSON.stringify({ ok: true, type: 'object', subtype: 'null', value: null });
                const __t = typeof __val;
                if (__t === 'boolean' || __t === 'number' || __t === 'string') {
                    return JSON.stringify({ ok: true, type: __t, value: __val });
                }
                if (__rbv) {
                    try {
                        const __json = JSON.stringify(__val);
                        if (__json !== undefined) {
                            return JSON.stringify({ ok: true, type: __t, value: JSON.parse(__json) });
                        }
                    } catch (_) {}
                }
                const __oid = 'kestrel-obj-' + (window.__kestrelCdpSeq++);
                if (window.__kestrelCdpObjKeys.length >= 256) {
                    const __evict = window.__kestrelCdpObjKeys.shift();
                    delete window.__kestrelCdpObjs[__evict];
                }
                window.__kestrelCdpObjs[__oid] = __val;
                window.__kestrelCdpObjKeys.push(__oid);
                let __desc = '';
                try { __desc = String(__val); } catch (_) { __desc = __t; }
                const __sub = Array.isArray(__val) ? 'array' : (typeof Node !== 'undefined' && __val instanceof Node ? 'node' : undefined);
                return JSON.stringify({ ok: true, type: __t, subtype: __sub, objectId: __oid, description: __desc });
            };
            const __thisObj = (__thisId && window.__kestrelCdpObjs[__thisId]) ? window.__kestrelCdpObjs[__thisId] : globalThis;
            """
            let wrapper: String
            if awaitPromise {
                wrapper = """
                \(helperJS)
                try {
                    const __val = await (async function() { return (\(expression)); }).call(__thisObj);
                    return __pack(__val, __rbv);
                } catch (__err) {
                    return JSON.stringify({ ok: false, error: String(__err), stack: (__err && __err.stack) ? String(__err.stack) : '' });
                }
                """
            } else {
                wrapper = """
                \(helperJS)
                try {
                    const __val = (function() { return (\(expression)); }).call(__thisObj);
                    return __pack(__val, __rbv);
                } catch (__err) {
                    return JSON.stringify({ ok: false, error: String(__err), stack: (__err && __err.stack) ? String(__err.stack) : '' });
                }
                """
            }
            let fallbackStmtWrapper = """
            \(helperJS)
            try {
                const __val = \(awaitPromise ? "await (async function() { \(expression) }).call(__thisObj)" : "eval(__expr)");
                return __pack(__val, __rbv);
            } catch (__err) {
                return JSON.stringify({ ok: false, error: String(__err), stack: (__err && __err.stack) ? String(__err.stack) : '' });
            }
            """
            let jsArgs: [String: Any] = ["__rbv": returnByValue, "__thisId": callThisObjectID]
            Task { @MainActor in
                do {
                    let raw = try await wv.callAsyncJavaScript(wrapper, arguments: jsArgs, in: nil, contentWorld: .page)
                    if let s = raw as? String, let data = s.data(using: .utf8),
                       var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        obj["returnByValue"] = returnByValue
                        finish(obj)
                        return
                    }
                    finish(["ok": true, "type": "undefined", "isUndefined": true, "value": NSNull()])
                } catch {
                    var fbArgs = jsArgs
                    fbArgs["__expr"] = expression
                    do {
                        let raw = try await wv.callAsyncJavaScript(
                            fallbackStmtWrapper,
                            arguments: fbArgs,
                            in: nil,
                            contentWorld: .page
                        )
                        if let s = raw as? String, let data = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            finish(obj)
                            return
                        }
                        finish(["ok": true, "type": "undefined", "isUndefined": true, "value": NSNull()])
                    } catch {
                        finish(["ok": false, "error": error.localizedDescription])
                    }
                }
            }
            return true

        case "cdp_screenshot":
            guard let wv = windowController?.webView(forTabID: targetUUID) else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            let fmt = ((args["format"] as? String) ?? "png").lowercased()
            let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 80.0
            let beyondViewport = (args["capture_beyond_viewport"] as? Bool) == true
            let rawClip = args["clip"] as? [String: Any]
            Task { @MainActor in
                await self.awaitPaintFrames(on: wv)
                let image: NSImage?
                var snapErr: Error?
                if beyondViewport {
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
                guard let image else {
                    finish(["ok": false, "error": snapErr?.localizedDescription ?? "Snapshot failed"])
                    return
                }
                guard let bytes = Self.encodeSnapshotImage(image, format: fmt, quality: quality) else {
                    finish(["ok": false, "error": "Failed to encode screenshot"])
                    return
                }
                finish(["ok": true, "data": bytes.base64EncodedString()])
            }
            return true

        case "cdp_layout_metrics":
            guard let wv = windowController?.webView(forTabID: targetUUID) else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            if wv.url?.scheme?.lowercased() == "kestrel" {
                let w = max(0.0, Double(wv.bounds.width))
                let h = max(0.0, Double(wv.bounds.height))
                let dpr = max(1.0, Double(wv.window?.backingScaleFactor ?? 1.0))
                finish([
                    "ok": true,
                    "innerWidth": w,
                    "innerHeight": h,
                    "scrollWidth": w,
                    "scrollHeight": h,
                    "scrollX": 0.0,
                    "scrollY": 0.0,
                    "devicePixelRatio": dpr,
                ])
                return true
            }
            Task { @MainActor in
                let metrics = await self.readLayoutMetrics(on: wv)
                finish([
                    "ok": true,
                    "innerWidth": metrics.innerWidth,
                    "innerHeight": metrics.innerHeight,
                    "scrollWidth": metrics.scrollWidth,
                    "scrollHeight": metrics.scrollHeight,
                    "scrollX": metrics.scrollX,
                    "scrollY": metrics.scrollY,
                    "devicePixelRatio": metrics.devicePixelRatio,
                ])
            }
            return true

        case "cdp_print_pdf":
            guard let wv = windowController?.webView(forTabID: targetUUID) else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            wv.createPDF { result in
                switch result {
                case .success(let data):
                    finish(["ok": true, "data": data.base64EncodedString()])
                case .failure(let err):
                    finish(["ok": false, "error": err.localizedDescription])
                }
            }
            return true

        case "cdp_get_content":
            guard let wv = windowController?.webView(forTabID: targetUUID) else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            if wv.url?.scheme?.lowercased() == "kestrel" {
                finish(["ok": false, "blocked": true, "error": "CDP content read is prohibited on internal kestrel:// pages"])
                return true
            }
            Task { @MainActor in
                let html = (try? await wv.evaluateJavaScript("document.documentElement ? document.documentElement.outerHTML : ''")) as? String ?? ""
                store.recordEvent(actor: "cdp", action: "get_content", target: wv.url?.absoluteString ?? "unknown", status: "ok", detail: "CDP DOM read (\(html.count) chars)", tokens: 0, owasp: nil)
                finish([
                    "ok": true,
                    "url": wv.url?.absoluteString ?? "",
                    "title": wv.title ?? "",
                    "html": html,
                ])
            }
            return true

        case "cdp_cookies_get":
            let dataStore: WKWebsiteDataStore
            let contextID: String?
            switch resolveCDPCookieStore(args: args, targetIDStr: targetIDStr, targetUUID: targetUUID, store: store) {
            case .success(let resolved):
                dataStore = resolved.dataStore
                contextID = resolved.contextID
            case .failure(let err):
                finish(["ok": false, "error": err.message])
                return true
            }
            let filterURLs = (args["urls"] as? [String])?.compactMap { URL(string: $0) } ?? []
            dataStore.httpCookieStore.getAllCookies { cookies in
                let filtered = filterURLs.isEmpty ? cookies : cookies.filter { c in
                    let dom = c.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                    return filterURLs.contains { u in
                        guard let host = u.host?.lowercased() else { return false }
                        let hostMatch = host == dom || host.hasSuffix("." + dom)
                        let schemeMatch = !c.isSecure || u.scheme?.lowercased() == "https"
                        return hostMatch && schemeMatch
                    }
                }
                let items = filtered.map { c -> [String: Any] in
                    [
                        "name": c.name,
                        "value": c.value,
                        "domain": c.domain,
                        "path": c.path,
                        "secure": c.isSecure,
                        "httpOnly": c.isHTTPOnly,
                        "session": c.isSessionOnly,
                        "expires": c.expiresDate?.timeIntervalSince1970 ?? -1,
                    ]
                }
                Task { @MainActor in
                    store.recordEvent(actor: "cdp", action: "cookies_get", target: filterURLs.isEmpty ? (contextID ?? "active-space") : "\(filterURLs.count) url(s)", status: "ok", detail: "Returned \(items.count) cookie(s)", tokens: 0, owasp: "ASI02")
                }
                finish(["ok": true, "cookies": items])
            }
            return true

        case "cdp_cookies_set":
            guard let list = args["cookies"] as? [[String: Any]] else {
                finish(["ok": false, "error": "Missing cookies array"])
                return true
            }
            let cookieStore: WKHTTPCookieStore
            let contextID: String?
            switch resolveCDPCookieStore(args: args, targetIDStr: targetIDStr, targetUUID: targetUUID, store: store) {
            case .success(let resolved):
                cookieStore = resolved.dataStore.httpCookieStore
                contextID = resolved.contextID
            case .failure(let err):
                finish(["ok": false, "error": err.message])
                return true
            }
            let group = DispatchGroup()
            var setCount = 0
            for item in list {
                guard let name = item["name"] as? String,
                      let value = item["value"] as? String else { continue }
                let domain = (item["domain"] as? String)
                    ?? (item["url"] as? String).flatMap { URL(string: $0)?.host }
                    ?? ""
                guard !domain.isEmpty else { continue }
                var props: [HTTPCookiePropertyKey: Any] = [
                    .name: name,
                    .value: value,
                    .domain: domain,
                    .path: (item["path"] as? String) ?? "/",
                ]
                if (item["secure"] as? Bool) == true { props[.secure] = "TRUE" }
                if (item["httpOnly"] as? Bool) == true {
                    props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
                }
                if let exp = (item["expires"] as? NSNumber)?.doubleValue, exp > 0 {
                    props[.expires] = Date(timeIntervalSince1970: exp)
                }
                if let cookie = HTTPCookie(properties: props) {
                    setCount += 1
                    group.enter()
                    cookieStore.setCookie(cookie) { group.leave() }
                }
            }
            store.recordEvent(actor: "cdp", action: "cookies_set", target: contextID ?? "active-space", status: "ok", detail: "Set \(setCount) cookie(s)", tokens: 0, owasp: "ASI02")
            group.notify(queue: .main) {
                finish(["ok": true, "success": true])
            }
            return true

        case "cdp_cookies_clear":
            let cookieStore: WKHTTPCookieStore
            switch resolveCDPCookieStore(args: args, targetIDStr: targetIDStr, targetUUID: targetUUID, store: store) {
            case .success(let resolved):
                cookieStore = resolved.dataStore.httpCookieStore
            case .failure(let err):
                finish(["ok": false, "error": err.message])
                return true
            }
            cookieStore.getAllCookies { cookies in
                let group = DispatchGroup()
                for cookie in cookies {
                    group.enter()
                    cookieStore.delete(cookie) { group.leave() }
                }
                group.notify(queue: .main) {
                    finish(["ok": true])
                }
            }
            return true

        case "cdp_set_viewport":
            guard let width = Self.parseViewportInt(args["width"]),
                  let height = Self.parseViewportInt(args["height"]),
                  let size = Self.validateViewport(width: width, height: height) else {
                finish(["ok": false, "error": "Invalid viewport dimensions; width must be in 200...3840 and height in 200...2160"])
                return true
            }
            let tab: BrowserTabModel
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, let found = store.tabs.first(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                tab = found
            } else if let active = store.activeTab {
                tab = active
            } else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
            guard tab.isAgentOwned else {
                finish(["ok": false, "error": "Refusing to resize human-owned tab; open a CDP target with Target.createTarget"])
                return true
            }
            guard let wc = windowController, let wv = wc.webView(forTabID: tab.id) else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            let mobile = (args["mobile"] as? Bool) ?? false
            let dsf = (args["device_scale_factor"] as? NSNumber)?.doubleValue
            wc.detachTabForCDPViewport(tabID: tab.id)
            let win: NSWindow
            if let existing = cdpViewportWindows[tab.id] {
                win = existing
            } else {
                let created = NSWindow(
                    contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                created.isReleasedWhenClosed = false
                cdpViewportWindows[tab.id] = created
                win = created
            }
            wv.removeFromSuperview()
            wv.layer?.borderWidth = 0
            wv.layer?.borderColor = nil
            wv.translatesAutoresizingMaskIntoConstraints = true
            wv.autoresizingMask = [.width, .height]
            win.setContentSize(size)
            win.contentView = wv
            wv.frame = NSRect(origin: .zero, size: size)
            win.orderBack(nil)
            win.layoutIfNeeded()
            wv.layoutSubtreeIfNeeded()
            Task { @MainActor in
                await self.awaitPaintFrames(on: wv)
                guard self.cdpViewportWindows[tab.id] === win else {
                    finish(["ok": false, "error": "Viewport closed during resize"])
                    return
                }
                var detail = "viewport=\(width)x\(height) mobile=\(mobile)"
                if let dsf, dsf.isFinite, dsf > 0 {
                    detail += " dsf=\(dsf)"
                }
                store.recordEvent(actor: "cdp", action: "set_viewport", target: wv.url?.absoluteString ?? tab.urlString, status: "ok", detail: detail, tokens: 0, owasp: nil)
                var resp: [String: Any] = [
                    "ok": true,
                    "targetId": tab.id.uuidString,
                    "width": width,
                    "height": height,
                    "mobile": mobile,
                ]
                if let dsf, dsf.isFinite, dsf > 0 {
                    resp["deviceScaleFactor"] = dsf
                }
                finish(resp)
            }
            return true

        case "cdp_clear_viewport":
            let tab: BrowserTabModel
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, let found = store.tabs.first(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                tab = found
            } else if let active = store.activeTab {
                tab = active
            } else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
            if closeCDPViewportWindow(for: tab.id) {
                windowController?.restoreTabFromCDPViewport(tabID: tab.id)
            }
            store.recordEvent(actor: "cdp", action: "clear_viewport", target: tab.urlString, status: "ok", detail: "Cleared offscreen viewport override", tokens: 0, owasp: nil)
            finish(["ok": true, "targetId": tab.id.uuidString])
            return true

        case "cdp_screencast_start":
            let resolvedID: UUID
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, store.tabs.contains(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                resolvedID = id
            } else if let active = store.activeTabID {
                resolvedID = active
            } else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
            guard let wv = windowController?.webView(forTabID: resolvedID) else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            let fmt = ((args["format"] as? String) ?? "jpeg").lowercased()
            let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 70.0
            let maxW = EvidenceRecorder.clampMaxWidth(Self.parseViewportInt(args["max_width"]))
            let maxH = EvidenceRecorder.clampMaxWidth(Self.parseViewportInt(args["max_height"]))
            evidenceRecorder.startScreencast(
                tabID: resolvedID,
                webView: wv,
                format: fmt,
                quality: quality,
                maxWidth: maxW,
                maxHeight: maxH
            )
            store.recordEvent(
                actor: "cdp",
                action: "screencast_start",
                target: wv.url?.absoluteString ?? resolvedID.uuidString,
                status: "ok",
                detail: "format=\(fmt) max=\(maxW)x\(maxH)",
                tokens: 0,
                owasp: nil
            )
            finish(["ok": true, "targetId": resolvedID.uuidString, "format": fmt, "maxWidth": maxW, "maxHeight": maxH])
            return true

        case "cdp_screencast_stop":
            let resolvedStopID: UUID?
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, store.tabs.contains(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                resolvedStopID = id
            } else {
                resolvedStopID = nil
            }
            evidenceRecorder.stopScreencast(tabID: resolvedStopID)
            finish(["ok": true])
            return true

        case "cdp_screencast_poll":
            let resolvedPollID: UUID?
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, store.tabs.contains(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                resolvedPollID = id
            } else {
                resolvedPollID = nil
            }
            let ackID = Self.parseViewportInt(args["ack_session_id"])
            let frames = evidenceRecorder.pollScreencastFrames(tabID: resolvedPollID, ackSessionID: ackID)
            finish(["ok": true, "frames": frames.map(\.dictionary)])
            return true

        case "cdp_poll_events":
            let scopedTargetID: UUID?
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, store.tabs.contains(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                scopedTargetID = id
            } else {
                scopedTargetID = nil
            }
            let cursorOnly = (args["cursor_only"] as? Bool) == true
            if cursorOnly {
                finish([
                    "ok": true,
                    "console_seq": store.consoleSeq,
                    "network_seq": store.networkSeq,
                    "console": [],
                    "network": [],
                    "dialogs": [],
                ])
                return true
            }
            let includeDialogs = (args["include_dialogs"] as? Bool) == true
            let consoleSince = Self.parseUInt64(args["console_since"]) ?? 0
            let networkSince = Self.parseUInt64(args["network_since"]) ?? 0
            let consoleRaw = store.consoleDelta(sinceSeq: consoleSince)
            let networkRaw = store.networkDelta(sinceSeq: networkSince)
            let consoleFiltered = scopedTargetID.map { tid in
                consoleRaw.filter { $0.tabID == tid }
            } ?? consoleRaw
            let networkFiltered = scopedTargetID.map { tid in
                networkRaw.filter { $0.tabID == tid }
            } ?? networkRaw
            let consoleItems: [[String: Any]] = consoleFiltered.map { e in
                [
                    "level": e.level,
                    "message": e.message,
                    "source": e.source,
                    "timestamp": e.timestamp.timeIntervalSince1970,
                    "tabId": e.tabID?.uuidString ?? "",
                ]
            }
            let networkItems: [[String: Any]] = networkFiltered.map { e in
                [
                    "url": e.url,
                    "method": e.method,
                    "status": e.status,
                    "source": e.source,
                    "detail": e.detail,
                    "timestamp": e.timestamp.timeIntervalSince1970,
                    "tabId": e.tabID?.uuidString ?? "",
                ]
            }
            let dialogItems: [[String: Any]]
            if includeDialogs {
                if let tid = scopedTargetID {
                    let tidStr = tid.uuidString
                    dialogItems = cdpDialogOpeningEvents.filter { ($0["targetId"] as? String) == tidStr }
                    cdpDialogOpeningEvents.removeAll { ($0["targetId"] as? String) == tidStr }
                } else {
                    dialogItems = cdpDialogOpeningEvents
                    cdpDialogOpeningEvents.removeAll()
                }
            } else {
                dialogItems = []
            }
            finish([
                "ok": true,
                "console_seq": store.consoleSeq,
                "network_seq": store.networkSeq,
                "console": consoleItems,
                "network": networkItems,
                "dialogs": dialogItems,
            ])
            return true

        case "cdp_handle_dialog":
            let resolvedID: UUID
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, store.tabs.contains(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                resolvedID = id
            } else if let active = store.activeTabID {
                resolvedID = active
            } else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
            guard let pending = cdpPendingDialogHandlers.removeValue(forKey: resolvedID) else {
                finish(["ok": false, "error": "No JavaScript dialog is currently open"])
                return true
            }
            let accept = (args["accept"] as? Bool) ?? false
            let promptText = (args["prompt_text"] as? String) ?? (args["promptText"] as? String)
            pending.resolve(accept: accept, promptText: promptText)
            store.recordEvent(
                actor: "cdp",
                action: "handle_dialog",
                target: pending.url.isEmpty ? resolvedID.uuidString : pending.url,
                status: "ok",
                detail: "Handled \(pending.type) dialog accept=\(accept)",
                tokens: 0,
                owasp: nil
            )
            finish(["ok": true, "handled": true, "targetId": resolvedID.uuidString])
            return true

        case "cdp_set_file_input":
            let tab: BrowserTabModel
            if let targetIDStr, !targetIDStr.isEmpty {
                guard let id = targetUUID, let found = store.tabs.first(where: { $0.id == id }) else {
                    finish(["ok": false, "error": "Target not found"])
                    return true
                }
                tab = found
            } else if let active = store.activeTab {
                tab = active
            } else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
            guard tab.isAgentOwned else {
                finish(["ok": false, "error": "Refusing to set file input on human-owned tab"])
                return true
            }
            guard let rawFiles = args["files"] as? [String], !rawFiles.isEmpty, rawFiles.count <= 32 else {
                finish(["ok": false, "error": "files must be a non-empty array of at most 32 paths"])
                return true
            }
            var validatedURLs: [URL] = []
            validatedURLs.reserveCapacity(rawFiles.count)
            for rawPath in rawFiles {
                switch Self.validateUploadFilePath(rawPath) {
                case .success(let url):
                    validatedURLs.append(url)
                case .failure(let err):
                    store.recordEvent(
                        actor: "security",
                        action: "file_upload_blocked",
                        target: String(rawPath.prefix(200)),
                        status: "blocked",
                        detail: err.message,
                        tokens: 0,
                        owasp: "ASI05"
                    )
                    finish(["ok": false, "blocked": true, "error": err.message])
                    return true
                }
            }
            cdpPendingFileQueue[tab.id] = CDPQueuedFiles(urls: validatedURLs, queuedAt: Date())
            let selector = ((args["selector"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "input[type=\"file\"]"
            let index = Self.parseViewportInt(args["index"]) ?? 0
            guard let wv = windowController?.webView(forTabID: tab.id) else {
                finish(["ok": true, "queued": validatedURLs.count, "targetId": tab.id.uuidString])
                return true
            }
            if wv.url?.scheme?.lowercased() == "kestrel" {
                cdpPendingFileQueue.removeValue(forKey: tab.id)
                finish(["ok": false, "blocked": true, "error": "File upload is prohibited on internal kestrel:// pages"])
                return true
            }
            Task { @MainActor in
                let js = """
                const list = document.querySelectorAll(selector);
                const el = list[idx];
                if (!el || el.tagName !== 'INPUT' || String(el.type).toLowerCase() !== 'file') return false;
                el.click();
                return true;
                """
                let clicked = (try? await wv.callAsyncJavaScript(
                    js,
                    arguments: ["selector": selector, "idx": index],
                    in: nil,
                    contentWorld: .page
                )) as? Bool ?? false
                if !clicked {
                    self.cdpPendingFileQueue.removeValue(forKey: tab.id)
                    finish(["ok": false, "error": "File input element not found for selector"])
                    return
                }
                store.recordEvent(
                    actor: "cdp",
                    action: "set_file_input",
                    target: wv.url?.absoluteString ?? tab.urlString,
                    status: "ok",
                    detail: "Queued \(validatedURLs.count) file(s) for upload",
                    tokens: 0,
                    owasp: nil
                )
                finish(["ok": true, "queued": validatedURLs.count, "targetId": tab.id.uuidString])
            }
            return true

        default:
            finish(["ok": false, "error": "Unsupported CDP RPC: \(tool)"])
            return true
        }
    }

    @discardableResult
    func interceptCDPDialog(
        tabID: UUID,
        type: String,
        message: String,
        defaultPrompt: String?,
        url: String,
        timeoutSeconds: Double = 10.0,
        completion: @escaping @MainActor @Sendable (Bool, String?) -> Void
    ) -> Bool {
        guard let tab = storeTab(id: tabID), tab.isAgentOwned else {
            return false
        }
        if let existing = cdpPendingDialogHandlers.removeValue(forKey: tabID) {
            existing.resolve(accept: false, promptText: nil)
        }
        let safePrompt = defaultPrompt ?? ""
        let pending = CDPPendingDialog(
            tabID: tabID,
            type: type,
            message: message,
            defaultPrompt: safePrompt,
            url: url,
            completion: completion
        )
        cdpPendingDialogHandlers[tabID] = pending
        pending.timeoutTask = Task { @MainActor [weak self, weak pending] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeoutSeconds) * 1_000_000_000))
            guard !Task.isCancelled, let pending else { return }
            if let self, self.cdpPendingDialogHandlers[tabID] === pending {
                self.cdpPendingDialogHandlers.removeValue(forKey: tabID)
            }
            pending.resolve(accept: false, promptText: nil)
        }
        if cdpDialogOpeningEvents.count >= 64 {
            cdpDialogOpeningEvents.removeFirst(cdpDialogOpeningEvents.count - 63)
        }
        cdpDialogOpeningEvents.append([
            "targetId": tabID.uuidString,
            "url": url,
            "message": String(message.prefix(1000)),
            "type": type,
            "defaultPrompt": String(safePrompt.prefix(500)),
        ])
        store?.recordEvent(
            actor: "cdp",
            action: "dialog_opening",
            target: url.isEmpty ? tabID.uuidString : url,
            status: "ok",
            detail: "Intercepted JS \(type) dialog on agent-owned tab",
            tokens: 0,
            owasp: nil
        )
        return true
    }

    func consumeCDPQueuedFiles(tabID: UUID) -> [URL]? {
        guard let entry = cdpPendingFileQueue.removeValue(forKey: tabID) else {
            return nil
        }
        guard Date().timeIntervalSince(entry.queuedAt) <= 10.0 else {
            return nil
        }
        var revalidated: [URL] = []
        revalidated.reserveCapacity(entry.urls.count)
        for url in entry.urls {
            switch Self.validateUploadFilePath(url.path) {
            case .success(let validURL):
                revalidated.append(validURL)
            case .failure:
                return nil
            }
        }
        return revalidated.isEmpty ? nil : revalidated
    }

    func clearCDPQueuedFiles(for tabID: UUID) {
        cdpPendingFileQueue.removeValue(forKey: tabID)
    }

    func cleanupCDPInteractionState(for tabID: UUID) {
        if let pending = cdpPendingDialogHandlers.removeValue(forKey: tabID) {
            pending.resolve(accept: false, promptText: nil)
        }
        cdpPendingFileQueue.removeValue(forKey: tabID)
        let tidStr = tabID.uuidString
        cdpDialogOpeningEvents.removeAll { ($0["targetId"] as? String) == tidStr }
    }

    private func storeTab(id: UUID) -> BrowserTabModel? {
        store?.tabs.first(where: { $0.id == id })
    }

    struct CDPLayoutMetrics: Sendable {
        let innerWidth: Double
        let innerHeight: Double
        let scrollWidth: Double
        let scrollHeight: Double
        let scrollX: Double
        let scrollY: Double
        let devicePixelRatio: Double
    }

    @discardableResult
    func closeCDPViewportWindow(for tabID: UUID) -> Bool {
        guard let win = cdpViewportWindows.removeValue(forKey: tabID) else { return false }
        win.contentView = nil
        win.close()
        return true
    }

    nonisolated static func validateViewport(width: Int, height: Int) -> CGSize? {
        guard (200...3840).contains(width), (200...2160).contains(height) else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    nonisolated static func parseViewportInt(_ raw: Any?) -> Int? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = num.doubleValue
        guard d.isFinite, d >= 0, d <= 100_000, d.rounded() == d else {
            return nil
        }
        return Int(d)
    }

    nonisolated static func parseUInt64(_ raw: Any?) -> UInt64? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = num.doubleValue
        guard d.isFinite, d >= 0, d.rounded() == d else {
            return nil
        }
        return num.uint64Value
    }

    struct UploadPathError: Error, Sendable {
        let message: String
    }

    nonisolated static func validateUploadFilePath(_ rawPath: String) -> Result<URL, UploadPathError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            return .failure(UploadPathError(message: "Invalid empty or malformed file path"))
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            return .failure(UploadPathError(message: "Upload file path must be absolute"))
        }
        let originalURL = URL(fileURLWithPath: expanded).standardizedFileURL
        let resolvedURL = originalURL.resolvingSymlinksInPath().standardizedFileURL

        let blockedFilenames: Set<String> = [
            "mcp.token", "cdp.token", "state.json", "history.json",
            "bookmarks.json", "downloads.json", "reading_list.json",
            "session_audit.jsonl", ".netrc", ".npmrc", ".pypirc", "credentials",
        ]
        if blockedFilenames.contains(originalURL.lastPathComponent.lowercased())
            || blockedFilenames.contains(resolvedURL.lastPathComponent.lowercased()) {
            return .failure(UploadPathError(message: "Refusing to upload sensitive credential or browser state file"))
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let homeResolved = home.resolvingSymlinksInPath().standardizedFileURL
        let appSupportDir = KestrelPaths.appSupportDirectory.standardizedFileURL
        let appSupportResolved = appSupportDir.resolvingSymlinksInPath().standardizedFileURL
        let relativeSensitiveDirs = [
            "Library/Keychains",
            "Library/Safari",
            "Library/Application Support/Google/Chrome",
            "Library/Application Support/Arc",
            "Library/Application Support/BraveSoftware",
            "Library/Application Support/Firefox",
            "Library/Application Support/Kestrel",
            ".ssh",
            ".aws",
            ".gnupg",
            ".kube",
            ".docker",
            ".config/gcloud",
            ".config/gh",
        ]
        var blockedPrefixes: [String] = [
            "/etc",
            "/private/etc",
            "/var/db",
            "/private/var/db",
            "/System",
            "/Library/Keychains",
            appSupportDir.path,
            appSupportResolved.path,
        ]
        for rel in relativeSensitiveDirs {
            blockedPrefixes.append(home.appendingPathComponent(rel).path)
            blockedPrefixes.append(homeResolved.appendingPathComponent(rel).path)
        }
        blockedPrefixes = blockedPrefixes.map { $0.lowercased() }

        let origLower = originalURL.path.lowercased()
        let resLower = resolvedURL.path.lowercased()
        for prefix in blockedPrefixes {
            if origLower == prefix || origLower.hasPrefix(prefix + "/")
                || resLower == prefix || resLower.hasPrefix(prefix + "/") {
                return .failure(UploadPathError(message: "Refusing to upload file from restricted system/credential path"))
            }
        }

        // Check symlink escape: if the target file itself is a symlink, require its resolved target
        // to stay inside the symlink's canonical parent directory.
        var lst = stat()
        if lstat(originalURL.path, &lst) != 0 {
            return .failure(UploadPathError(message: "Upload file does not exist or cannot be stat'd"))
        }
        if (lst.st_mode & S_IFMT) == S_IFLNK {
            let parentCanonical = originalURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedURL.path.hasPrefix(parentCanonical + "/") else {
                return .failure(UploadPathError(message: "Refusing symlink escaping its parent directory"))
            }
        }

        var st = stat()
        guard stat(resolvedURL.path, &st) == 0 else {
            return .failure(UploadPathError(message: "Upload file does not exist"))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(UploadPathError(message: "Upload path must be a regular file"))
        }
        guard st.st_nlink == 1 else {
            return .failure(UploadPathError(message: "Refusing hardlinked file for upload"))
        }
        guard access(resolvedURL.path, R_OK) == 0 else {
            return .failure(UploadPathError(message: "Upload file is not readable"))
        }
        return .success(resolvedURL)
    }

    nonisolated static let maxSnapshotDimension = 8192
    nonisolated static let maxSnapshotPixels = 16_777_216

    struct ClipConfiguration: Equatable, Sendable {
        let rect: CGRect
        let snapshotWidth: Double
        let targetWidth: Int
        let targetHeight: Int
    }

    struct ClipConfigError: Error, Equatable, Sendable {
        let message: String
    }

    nonisolated static func makeClipConfiguration(
        parsedClip: CGRect,
        scale: CGFloat,
        bounds: CGSize,
        backingScaleFactor: CGFloat
    ) -> Result<ClipConfiguration, ClipConfigError> {
        guard let clamped = clampClipRect(parsedClip, to: bounds) else {
            return .failure(ClipConfigError(message: "Clip rect lies outside viewport bounds"))
        }
        let rawW = (clamped.width * scale).rounded()
        let rawH = (clamped.height * scale).rounded()
        guard rawW.isFinite, rawH.isFinite,
              rawW <= Double(maxSnapshotDimension),
              rawH <= Double(maxSnapshotDimension) else {
            return .failure(ClipConfigError(message: "Clip pixel dimensions exceed 16 MP cap"))
        }
        let targetW = max(1, Int(rawW))
        let targetH = max(1, Int(rawH))
        let (pixels, overflow) = targetW.multipliedReportingOverflow(by: targetH)
        guard !overflow, pixels <= maxSnapshotPixels else {
            return .failure(ClipConfigError(message: "Clip pixel dimensions exceed 16 MP cap"))
        }
        let backingScale = max(1.0, Double(backingScaleFactor))
        return .success(ClipConfiguration(
            rect: clamped,
            snapshotWidth: max(1.0, Double(targetW) / backingScale),
            targetWidth: targetW,
            targetHeight: targetH
        ))
    }

    nonisolated static func computeFullPageCanvasSize(
        innerWidth: Double,
        scrollHeight: Double,
        maxHeight: CGFloat
    ) -> (width: Int, height: Int)? {
        guard innerWidth.isFinite, scrollHeight.isFinite, innerWidth > 0, scrollHeight > 0 else {
            return nil
        }
        let rawW = ceil(CGFloat(innerWidth))
        let rawH = ceil(min(CGFloat(scrollHeight), maxHeight))
        guard rawW.isFinite, rawH.isFinite, rawW > 0, rawH > 0 else {
            return nil
        }
        let canvasW = min(maxSnapshotDimension, max(1, Int(rawW)))
        let maxHeightForPixels = maxSnapshotPixels / canvasW
        guard maxHeightForPixels > 0 else { return nil }
        let canvasH = min(maxHeightForPixels, max(1, Int(rawH)))
        guard canvasW > 0 && canvasH > 0 else { return nil }
        return (canvasW, canvasH)
    }

    nonisolated static func parseClipRect(_ raw: [String: Any]?) -> CGRect? {
        guard let raw else { return nil }
        let x = (raw["x"] as? NSNumber)?.doubleValue ?? 0.0
        let y = (raw["y"] as? NSNumber)?.doubleValue ?? 0.0
        guard let w = (raw["width"] as? NSNumber)?.doubleValue,
              let h = (raw["height"] as? NSNumber)?.doubleValue else {
            return nil
        }
        guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    nonisolated static func parseClipScale(_ raw: [String: Any]?) -> CGFloat {
        guard let s = (raw?["scale"] as? NSNumber)?.doubleValue, s.isFinite else {
            return 1.0
        }
        return CGFloat(max(0.25, min(3.0, s)))
    }

    nonisolated static func clampClipRect(_ rect: CGRect, to bounds: CGSize) -> CGRect? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let clamped = rect.intersection(CGRect(origin: .zero, size: bounds))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
            return nil
        }
        return clamped
    }

    nonisolated static func resampleCGImage(_ cgImage: CGImage, toPixelWidth width: Int, pixelHeight height: Int) -> CGImage? {
        let targetW = max(1, width)
        let targetH = max(1, height)
        if cgImage.width == targetW && cgImage.height == targetH {
            return cgImage
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: targetW,
                  height: targetH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }

    nonisolated static func resampleSnapshotImage(_ image: NSImage, toPixelWidth width: Int, pixelHeight height: Int) -> NSImage? {
        let targetW = max(1, width)
        let targetH = max(1, height)
        let sourceCG: CGImage?
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            sourceCG = cg
        } else if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            sourceCG = rep.cgImage
        } else {
            sourceCG = nil
        }
        guard let sourceCG,
              let resampled = resampleCGImage(sourceCG, toPixelWidth: targetW, pixelHeight: targetH) else {
            return nil
        }
        let out = NSImage(size: NSSize(width: targetW, height: targetH))
        let rep = NSBitmapImageRep(cgImage: resampled)
        rep.size = NSSize(width: targetW, height: targetH)
        out.addRepresentation(rep)
        return out
    }

    nonisolated static func encodeSnapshotImage(_ image: NSImage, format: String, quality: Double) -> Data? {
        let rep: NSBitmapImageRep
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            rep = NSBitmapImageRep(cgImage: cg)
        } else if let tiff = image.tiffRepresentation, let fallback = NSBitmapImageRep(data: tiff) {
            rep = fallback
        } else {
            return nil
        }
        if format == "jpeg" || format == "jpg" {
            let q = max(0.05, min(1.0, quality / 100.0))
            return rep.representation(using: .jpeg, properties: [.compressionFactor: q])
        }
        return rep.representation(using: .png, properties: [:])
    }

    func takeSnapshotImage(on wv: WKWebView, configuration: WKSnapshotConfiguration) async -> (image: NSImage?, error: Error?) {
        await withCheckedContinuation { cont in
            wv.takeSnapshot(with: configuration) { image, err in
                cont.resume(returning: (image, err))
            }
        }
    }

    func awaitPaintFrames(on wv: WKWebView) async {
        guard wv.url?.scheme?.lowercased() != "kestrel" else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var finished = false
            var timeoutTask: Task<Void, Never>?
            let finishOnce: @MainActor () -> Void = {
                guard !finished else { return }
                finished = true
                timeoutTask?.cancel()
                timeoutTask = nil
                cont.resume()
            }
            timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                finishOnce()
            }
            Task { @MainActor in
                let js = """
                return await new Promise(resolve => {
                    let done = false;
                    const doneFn = () => { if (!done) { done = true; resolve(true); } };
                    setTimeout(doneFn, 450);
                    if (typeof requestAnimationFrame === 'function') {
                        requestAnimationFrame(() => requestAnimationFrame(doneFn));
                    } else {
                        doneFn();
                    }
                });
                """
                _ = try? await wv.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
                finishOnce()
            }
        }
    }

    func readLayoutMetrics(on wv: WKWebView) async -> CDPLayoutMetrics {
        let fallbackW = max(0.0, Double(wv.bounds.width))
        let fallbackH = max(0.0, Double(wv.bounds.height))
        let fallbackDPR = max(1.0, Double(wv.window?.backingScaleFactor ?? 1.0))
        let js = """
        (() => {
            const de = document.documentElement;
            const b = document.body;
            const iw = Number(window.innerWidth) || 0;
            const ih = Number(window.innerHeight) || 0;
            const sw = Math.max(de ? (Number(de.scrollWidth) || 0) : 0, b ? (Number(b.scrollWidth) || 0) : 0, iw);
            const sh = Math.max(de ? (Number(de.scrollHeight) || 0) : 0, b ? (Number(b.scrollHeight) || 0) : 0, ih);
            const sx = Number(window.scrollX) || 0;
            const sy = Number(window.scrollY) || 0;
            const dpr = Number(window.devicePixelRatio) || 1;
            return JSON.stringify({ innerWidth: iw, innerHeight: ih, scrollWidth: sw, scrollHeight: sh, scrollX: sx, scrollY: sy, devicePixelRatio: dpr });
        })()
        """
        guard let raw = (try? await wv.evaluateJavaScript(js)) as? String,
              let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return CDPLayoutMetrics(
                innerWidth: fallbackW,
                innerHeight: fallbackH,
                scrollWidth: fallbackW,
                scrollHeight: fallbackH,
                scrollX: 0,
                scrollY: 0,
                devicePixelRatio: fallbackDPR
            )
        }
        func finite(_ key: String, fallback: Double) -> Double {
            guard let v = (dict[key] as? NSNumber)?.doubleValue, v.isFinite else { return fallback }
            return v
        }
        let iw = max(0.0, finite("innerWidth", fallback: fallbackW))
        let ih = max(0.0, finite("innerHeight", fallback: fallbackH))
        return CDPLayoutMetrics(
            innerWidth: iw,
            innerHeight: ih,
            scrollWidth: max(iw, finite("scrollWidth", fallback: iw)),
            scrollHeight: max(ih, finite("scrollHeight", fallback: ih)),
            scrollX: max(0.0, finite("scrollX", fallback: 0.0)),
            scrollY: max(0.0, finite("scrollY", fallback: 0.0)),
            devicePixelRatio: max(1.0, finite("devicePixelRatio", fallback: fallbackDPR))
        )
    }

    func captureFullPagePNG(on wv: WKWebView, maxHeight: CGFloat = 16000, maxSlices: Int = 16) async -> NSImage? {
        if wv.url?.scheme?.lowercased() == "kestrel" {
            let cfg = WKSnapshotConfiguration()
            cfg.afterScreenUpdates = true
            return await takeSnapshotImage(on: wv, configuration: cfg).image
        }

        let metrics = await readLayoutMetrics(on: wv)
        guard metrics.innerWidth.isFinite, metrics.innerHeight.isFinite, metrics.scrollHeight.isFinite,
              metrics.innerWidth > 0, metrics.innerHeight > 0, metrics.scrollHeight > 0 else {
            let cfg = WKSnapshotConfiguration()
            cfg.afterScreenUpdates = true
            return await takeSnapshotImage(on: wv, configuration: cfg).image
        }

        let origX = metrics.scrollX.isFinite ? metrics.scrollX : 0.0
        let origY = metrics.scrollY.isFinite ? metrics.scrollY : 0.0

        if metrics.scrollHeight <= metrics.innerHeight + 1.0 {
            let cfg = WKSnapshotConfiguration()
            cfg.afterScreenUpdates = true
            return await takeSnapshotImage(on: wv, configuration: cfg).image
        }

        let innerH = CGFloat(metrics.innerHeight)
        guard let canvasSize = Self.computeFullPageCanvasSize(
            innerWidth: metrics.innerWidth,
            scrollHeight: metrics.scrollHeight,
            maxHeight: maxHeight
        ) else {
            return nil
        }
        let canvasW = canvasSize.width
        let canvasH = canvasSize.height
        let totalH = min(min(CGFloat(metrics.scrollHeight), maxHeight), CGFloat(canvasH))

        let restoreScroll: @MainActor () async -> Void = {
            if Task.isCancelled {
                Task { @MainActor in
                    _ = try? await wv.callAsyncJavaScript(
                        "window.scrollTo({ left: x, top: y, behavior: 'instant' }); return true;",
                        arguments: ["x": origX, "y": origY],
                        in: nil,
                        contentWorld: .page
                    )
                }
            } else {
                _ = try? await wv.callAsyncJavaScript(
                    "window.scrollTo({ left: x, top: y, behavior: 'instant' }); return true;",
                    arguments: ["x": origX, "y": origY],
                    in: nil,
                    contentWorld: .page
                )
            }
        }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: canvasW,
            pixelsHigh: canvasH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else {
            await restoreScroll()
            return nil
        }

        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(canvasW), height: CGFloat(canvasH)))

        var coveredY: CGFloat = 0
        var sliceCount = 0
        while coveredY < totalH - 0.5 && sliceCount < maxSlices && !Task.isCancelled {
            sliceCount += 1
            let targetY = Double(coveredY)
            let scrolled = try? await wv.callAsyncJavaScript(
                "window.scrollTo({ left: 0, top: y, behavior: 'instant' }); return Number(window.scrollY) || 0;",
                arguments: ["y": targetY],
                in: nil,
                contentWorld: .page
            )
            let maxScrollY = max(0.0, metrics.scrollHeight - metrics.innerHeight)
            let rawActualY = (scrolled as? NSNumber)?.doubleValue ?? min(targetY, maxScrollY)
            let actualY = CGFloat(rawActualY.isFinite ? max(0.0, min(rawActualY, maxScrollY)) : min(targetY, maxScrollY))

            await awaitPaintFrames(on: wv)

            let cfg = WKSnapshotConfiguration()
            cfg.afterScreenUpdates = true
            guard let sliceImage = await takeSnapshotImage(on: wv, configuration: cfg).image,
                  let sliceCG = sliceImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  sliceCG.width > 0, sliceCG.height > 0 else {
                break
            }

            let visibleEnd = min(totalH, actualY + innerH)
            let cropH = visibleEnd - coveredY
            guard cropH > 0.5 else { break }

            let cropTop = max(0.0, coveredY - actualY)
            let scaleY = CGFloat(sliceCG.height) / innerH
            let pxY = max(0.0, floor(cropTop * scaleY))
            let pxH = min(CGFloat(sliceCG.height) - pxY, ceil(cropH * scaleY))
            guard pxH > 0 else { break }

            let cropRectPx = CGRect(x: 0, y: pxY, width: CGFloat(sliceCG.width), height: pxH)
            guard let cropped = sliceCG.cropping(to: cropRectPx) else { break }

            let destY = CGFloat(canvasH) - (coveredY + cropH)
            ctx.draw(cropped, in: CGRect(x: 0, y: destY, width: CGFloat(canvasW), height: cropH))
            coveredY += cropH
        }

        await restoreScroll()
        guard coveredY > 0 else { return nil }

        let stitched = NSImage(size: NSSize(width: canvasW, height: canvasH))
        stitched.addRepresentation(rep)
        return stitched
    }
}
