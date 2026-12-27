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
            if isBlank {
                finalURL = "about:blank"
            } else {
                let check = KestrelCoreBridge.validateURL(rawURL, profile: store.activeSpace.policy.rawValue)
                guard check.allowed, let norm = check.normalized_url else {
                    store.recordDataAccess(origin: rawURL, cookiesSpace: nil, blocked: true)
                    finish(["ok": false, "blocked": true, "error": check.reason ?? "Blocked by URL Guard", "owasp": check.owasp_id ?? "ASI01"])
                    return true
                }
                finalURL = norm
            }
            let bg = (args["background"] as? Bool) ?? false
            let previousActive = store.activeTabID
            let tab = store.openTab(urlString: finalURL == "about:blank" ? "kestrel://start" : finalURL, agentOwned: true)
            if bg, let prev = previousActive {
                store.activeTabID = prev
            }
            if let wc = windowController, finalURL != "about:blank" {
                Task { @MainActor in
                    let loaded = await wc.awaitExistingTabLoad(tabID: tab.id, timeoutSeconds: 10.0)
                    let liveURL = wc.webView(forTabID: tab.id)?.url?.absoluteString ?? finalURL
                    let liveTitle = wc.webView(forTabID: tab.id)?.title ?? tab.title
                    store.recordEvent(actor: "cdp", action: "create_target", target: liveURL, status: "ok", detail: "CDP target created", tokens: 0, owasp: nil)
                    finish(["ok": true, "targetId": tab.id.uuidString, "url": liveURL, "title": liveTitle, "loaded": loaded])
                }
            } else {
                store.recordEvent(actor: "cdp", action: "create_target", target: finalURL, status: "ok", detail: "CDP blank target created", tokens: 0, owasp: nil)
                finish(["ok": true, "targetId": tab.id.uuidString, "url": finalURL, "title": tab.title, "loaded": true])
            }
            return true

        case "cdp_close_target":
            guard let id = targetUUID, store.tabs.contains(where: { $0.id == id }) else {
                finish(["ok": false, "error": "Target not found"])
                return true
            }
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
            if isBlank {
                finalURL = "about:blank"
            } else {
                let check = KestrelCoreBridge.validateURL(rawURL, profile: store.activeSpace.policy.rawValue)
                guard check.allowed, let norm = check.normalized_url else {
                    store.recordDataAccess(origin: rawURL, cookiesSpace: nil, blocked: true)
                    finish(["ok": false, "blocked": true, "error": check.reason ?? "Blocked by URL Guard", "owasp": check.owasp_id ?? "ASI01"])
                    return true
                }
                finalURL = norm
            }
            let resolvedID = targetUUID ?? store.activeTabID
            guard let wc = windowController, let id = resolvedID else {
                finish(["ok": false, "error": "No WKWebView target available"])
                return true
            }
            Task { @MainActor in
                let loaded = await wc.navigateAndAwaitLoad(tabID: id, urlString: finalURL == "about:blank" ? "kestrel://start" : finalURL, timeoutSeconds: 12.0)
                let wv = wc.webView(forTabID: id)
                let liveURL = wv?.url?.absoluteString ?? finalURL
                let liveTitle = wv?.title ?? ""
                store.recordDataAccess(origin: liveURL, cookiesSpace: store.activeSpace.name)
                store.recordEvent(actor: "cdp", action: "navigate", target: liveURL, status: "ok", detail: "loaded=\(loaded)", tokens: 0, owasp: nil)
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
            wv.takeSnapshot(with: nil) { image, err in
                guard let image else {
                    finish(["ok": false, "error": err?.localizedDescription ?? "Snapshot failed"])
                    return
                }
                let rep: NSBitmapImageRep
                if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    rep = NSBitmapImageRep(cgImage: cg)
                } else if let tiff = image.tiffRepresentation, let fallback = NSBitmapImageRep(data: tiff) {
                    rep = fallback
                } else {
                    finish(["ok": false, "error": "Failed to materialize bitmap representation"])
                    return
                }
                let encoded: Data?
                if fmt == "jpeg" || fmt == "jpg" {
                    let q = ((args["quality"] as? NSNumber)?.doubleValue ?? 80.0) / 100.0
                    encoded = rep.representation(using: .jpeg, properties: [.compressionFactor: max(0.05, min(1.0, q))])
                } else {
                    encoded = rep.representation(using: .png, properties: [:])
                }
                guard let bytes = encoded else {
                    finish(["ok": false, "error": "Failed to encode screenshot"])
                    return
                }
                finish(["ok": true, "data": bytes.base64EncodedString()])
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
            let dataStore = store.dataStore(for: store.activeSpace)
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
                    store.recordEvent(actor: "cdp", action: "cookies_get", target: filterURLs.isEmpty ? "active-space" : "\(filterURLs.count) url(s)", status: "ok", detail: "Returned \(items.count) cookie(s)", tokens: 0, owasp: "ASI02")
                }
                finish(["ok": true, "cookies": items])
            }
            return true

        case "cdp_cookies_set":
            guard let list = args["cookies"] as? [[String: Any]] else {
                finish(["ok": false, "error": "Missing cookies array"])
                return true
            }
            let cookieStore = store.dataStore(for: store.activeSpace).httpCookieStore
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
            store.recordEvent(actor: "cdp", action: "cookies_set", target: "active-space", status: "ok", detail: "Set \(setCount) cookie(s)", tokens: 0, owasp: "ASI02")
            group.notify(queue: .main) {
                finish(["ok": true, "success": true])
            }
            return true

        case "cdp_cookies_clear":
            let cookieStore = store.dataStore(for: store.activeSpace).httpCookieStore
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

        default:
            finish(["ok": false, "error": "Unsupported CDP RPC: \(tool)"])
            return true
        }
    }
}
