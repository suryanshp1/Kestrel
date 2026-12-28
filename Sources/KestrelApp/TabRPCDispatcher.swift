import Foundation
import WebKit

/// Extracted WKScriptMessageHandler RPC router and feedback helper for `TabWebViewHost`.
/// Keeps `TabWebView.swift` focused on WebKit lifecycle, navigation policy, and downloads.
@MainActor
extension TabWebViewHost {
    private static func isTrustedInternalMessage(_ message: WKScriptMessage) -> Bool {
        guard message.frameInfo.isMainFrame,
              let url = message.frameInfo.request.url,
              url.scheme?.lowercased() == "kestrel" else {
            return false
        }
        let host = (url.host ?? "").lowercased()
        return host == "start" || host == "webmcp-demo"
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }

        if message.name == "kestrelAutofill" {
            guard message.frameInfo.isMainFrame,
                  let store, !store.isPrivate,
                  let tab = store.tabs.first(where: { $0.id == tabID }), !tab.isAgentOwned,
                  (body["type"] as? String) == "offerSave",
                  let username = body["username"] as? String,
                  let password = body["password"] as? String else {
                return
            }
            let sec = message.frameInfo.securityOrigin
            guard sec.protocol.lowercased() == "https", !sec.host.isEmpty else { return }
            let rawOrigin = sec.port > 0 ? "https://\(sec.host):\(sec.port)" : "https://\(sec.host)"
            let origin = KeychainAutofill.normalizeOrigin(rawOrigin)
            guard !origin.isEmpty else { return }
            actionHandler?.requestSavePasswordPrompt(
                tabID: tabID,
                origin: origin,
                username: String(username.prefix(160)),
                password: String(password.prefix(512))
            )
            return
        }

        if message.name == "kestrelWebMCP",
           let tool = body["tool"] as? [String: Any],
           let name = tool["name"] as? String {
            let desc = String((tool["description"] as? String ?? "").prefix(240))
            let readOnlyHint = (tool["readOnlyHint"] as? Bool) ?? false
            let schemaHash = String((tool["schemaHash"] as? String ?? "").prefix(64))
            // Derive origin authoritatively from WebKit securityOrigin instead of trusting page JSON.
            let secOrigin = message.frameInfo.securityOrigin
            let origin = "\(secOrigin.protocol)://\(secOrigin.host)" + (secOrigin.port > 0 ? ":\(secOrigin.port)" : "")
            if let idx = store?.tabs.firstIndex(where: { $0.id == tabID }) {
                let entry = WebMCPTool(
                    name: String(name.prefix(80)),
                    description: desc,
                    origin: origin,
                    readOnlyHint: readOnlyHint,
                    schemaHash: schemaHash
                )
                if !(store!.tabs[idx].webMCPTools.contains(where: { $0.name == entry.name && $0.origin == entry.origin })) {
                    store?.tabs[idx].webMCPTools.append(entry)
                    store?.recordEvent(actor: "webmcp", action: "register_tool", target: entry.name, status: "ok", detail: "Same-origin tool on \(origin) readOnly=\(readOnlyHint)", tokens: 0, owasp: "ASI04")
                } else {
                    store?.recordEvent(actor: "webmcp", action: "register_blocked", target: entry.name, status: "blocked", detail: "Blocked duplicate WebMCP tool registration on \(origin)", tokens: 0, owasp: "ASI04")
                }
            }
            return
        }

        guard let type = body["type"] as? String else { return }

        // Gate privileged native RPC handlers strictly to kestrel:// main frames (blocks website/iframe escalation).
        let webPageAllowedTypes: Set<String> = [
            "consoleLog", "networkEvent", "networkEventBatch", "devtoolsPickCoords", "devtoolsPickerCancelled",
            "zapRule", "enterElementFullscreen", "exitElementFullscreen", "mediaState", "passkeyUnavailable"
        ]
        if !webPageAllowedTypes.contains(type) && !Self.isTrustedInternalMessage(message) {
            store?.recordEvent(
                actor: "security",
                action: "rpc_blocked",
                target: message.frameInfo.request.url?.absoluteString ?? "unknown",
                status: "blocked",
                detail: "Blocked privileged RPC '\(type)' from untrusted frame",
                tokens: 0,
                owasp: "ASI05"
            )
            return
        }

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
        case "requestFavicons":
            guard let store,
                  webView.url?.absoluteString.hasPrefix("kestrel://") == true,
                  let rawHosts = body["hosts"] as? [String] else { return }
            var seen = Set<String>()
            var result: [String: String] = [:]
            for raw in rawHosts.prefix(24) {
                let h = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !h.isEmpty, h.count <= 253, seen.insert(h).inserted else { continue }
                if let dataURL = store.faviconService.cachedIconDataURL(forHost: h) {
                    result[h] = dataURL
                }
            }
            guard !result.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: result),
                  let json = String(data: data, encoding: .utf8) else { return }
            webView.evaluateJavaScript("window.__kestrelUpdateFavicons && window.__kestrelUpdateFavicons(\(json));")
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
        case "setSearchEngine":
            guard let store, !store.isPrivate else {
                sendFeedback(id: "search-engine-feedback", message: "Switch to a normal window to change the search engine.", kind: "warn")
                return
            }
            guard let presetRaw = body["preset"] as? String,
                  let preset = SearchEnginePreset(rawValue: presetRaw) else {
                sendFeedback(id: "search-engine-feedback", message: "Choose a valid search engine preset.", kind: "err")
                return
            }
            let customTemplate = (body["customTemplate"] as? String) ?? ""
            let nextConfig = SearchEngineConfig(preset: preset, customTemplate: customTemplate)
            guard store.setSearchEngine(nextConfig) else {
                sendFeedback(id: "search-engine-feedback", message: "Custom template must use https://, have a valid host, contain no userinfo@, and include %s in the path or query.", kind: "err")
                return
            }
            pushSearchEngineToInternalPage()
            sendFeedback(id: "search-engine-feedback", message: "Search engine set to \(store.searchEngine.activeDisplayName).", kind: "ok")
        case "isDefaultBrowser":
            pushDefaultBrowserToInternalPage()
        case "passwordAction":
            guard let store, !store.isPrivate else {
                sendFeedback(id: "passwords-feedback", message: "Switch to a normal window to manage saved logins.", kind: "warn")
                return
            }
            guard let action = body["action"] as? String else { return }
            switch action {
            case "list":
                pushPasswordsToInternalPage()
            case "save":
                let origin = (body["origin"] as? String) ?? ""
                let username = (body["username"] as? String) ?? ""
                let password = (body["password"] as? String) ?? ""
                let normalized = KeychainAutofill.normalizeOrigin(origin)
                guard !normalized.isEmpty else {
                    sendFeedback(id: "passwords-feedback", message: "Enter a valid https:// origin (for example https://example.com).", kind: "err")
                    return
                }
                guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !password.isEmpty else {
                    sendFeedback(id: "passwords-feedback", message: "Enter both a username and password.", kind: "err")
                    return
                }
                guard KeychainAutofill.save(origin: normalized, username: username, password: password) else {
                    sendFeedback(id: "passwords-feedback", message: "Could not save login to macOS Keychain.", kind: "err")
                    return
                }
                store.recordEvent(actor: "keychain", action: "password_saved", target: normalized, status: "ok", detail: "Saved credential in macOS Keychain (secret omitted)", tokens: 0, owasp: "ASI03")
                pushPasswordsToInternalPage()
                sendFeedback(id: "passwords-feedback", message: "Saved login for \(normalized) in macOS Keychain.", kind: "ok")
            case "delete":
                let origin = (body["origin"] as? String) ?? ""
                let username = (body["username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let scopedUsername = (username?.isEmpty == false) ? username : nil
                guard KeychainAutofill.delete(origin: origin, username: scopedUsername) else {
                    sendFeedback(id: "passwords-feedback", message: "Could not remove login from macOS Keychain.", kind: "err")
                    return
                }
                let normalized = KeychainAutofill.normalizeOrigin(origin)
                store.recordEvent(actor: "keychain", action: "password_deleted", target: normalized, status: "ok", detail: "Removed credential from macOS Keychain", tokens: 0, owasp: "ASI03")
                pushPasswordsToInternalPage()
                sendFeedback(id: "passwords-feedback", message: "Removed login for \(normalized).", kind: "ok")
            default:
                break
            }
        case "setDefaultBrowser":
            guard let store, !store.isPrivate else {
                sendFeedback(id: "default-browser-feedback", message: "Switch to a normal window to change the default browser.", kind: "warn")
                return
            }
            sendFeedback(id: "default-browser-feedback", message: "Confirm the macOS prompt to set Kestrel as your default browser…", kind: "warn")
            AppDelegate.setDefaultBrowser { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    self.store?.recordEvent(
                        actor: "system",
                        action: "default_browser_set",
                        target: "http/https",
                        status: "ok",
                        detail: "Requested Kestrel as default browser for http and https",
                        tokens: 0,
                        owasp: nil
                    )
                    self.pushDefaultBrowserToInternalPage()
                    let isDefault = AppDelegate.isDefaultBrowser()
                    self.sendFeedback(
                        id: "default-browser-feedback",
                        message: isDefault
                            ? "Kestrel is now your default browser."
                            : "Default browser request sent. Confirm in the macOS prompt if shown.",
                        kind: isDefault ? "ok" : "warn"
                    )
                case .failure(let error):
                    self.sendFeedback(
                        id: "default-browser-feedback",
                        message: "Could not set default browser: \(error.localizedDescription)",
                        kind: "err"
                    )
                }
            }
        case "setTheme":
            let accentHex = body["accentHex"] as? String
            let appearance = (body["appearance"] as? String).flatMap(ThemeAppearance.init(rawValue:))
            store?.setTheme(accentHex: accentHex, appearance: appearance)
            if let accentHex, KestrelTheme.normalizeHex(accentHex) != nil {
                sendFeedback(id: "theme-feedback", message: "Theme color updated to \(KestrelTheme.currentAccentHex).", kind: "ok")
            } else if let appearance {
                sendFeedback(id: "theme-feedback", message: "Appearance set to \(appearance.displayName).", kind: "ok")
            }
        case "downloadAction":
            guard let dm = store?.downloadManager, let action = body["action"] as? String else { return }
            let uuid = (body["id"] as? String).flatMap(UUID.init(uuidString:))
            switch action {
            case "open": if let uuid { dm.openFile(id: uuid) }
            case "reveal": if let uuid { dm.revealInFinder(id: uuid) }
            case "cancel": if let uuid { dm.cancel(id: uuid) }
            case "retry": if let uuid { actionHandler?.requestRetryDownload(id: uuid) }
            case "remove": if let uuid { dm.remove(id: uuid) }
            case "clearFinished": dm.clearFinished()
            case "openFolder": dm.openDownloadsFolder()
            case "resetFolder": dm.setDownloadDirectory(nil)
            case "chooseFolder":
                actionHandler?.requestChooseDownloadFolder { [weak self] url in
                    if let url { dm.setDownloadDirectory(url) }
                    self?.pushDownloadsToInternalPage()
                }
                return
            case "setAskBefore":
                if let enabled = body["enabled"] as? Bool { dm.askBeforeDownload = enabled }
            default: break
            }
            pushDownloadsToInternalPage()
        case "bookmarkAction":
            guard let bm = store?.bookmarksStore, let action = body["action"] as? String else { return }
            let uuid = (body["id"] as? String).flatMap(UUID.init(uuidString:))
            switch action {
            case "add":
                let url = (body["url"] as? String) ?? ""
                let title = (body["title"] as? String) ?? ""
                let folder = (body["folder"] as? String) ?? "Bookmarks"
                if bm.add(title: title, url: url, folder: folder) == nil {
                    sendFeedback(id: "bookmarks-feedback", message: "Enter a valid http:// or https:// URL.", kind: "err")
                    return
                }
                sendFeedback(id: "bookmarks-feedback", message: "Bookmark saved.", kind: "ok")
            case "update":
                guard let uuid else { return }
                let title = (body["title"] as? String) ?? ""
                let folder = (body["folder"] as? String) ?? "Bookmarks"
                bm.update(id: uuid, title: title, folder: folder)
                sendFeedback(id: "bookmarks-feedback", message: "Bookmark updated.", kind: "ok")
            case "remove":
                let removed: Bool
                if let uuid {
                    removed = bm.remove(id: uuid)
                } else if let url = body["url"] as? String {
                    removed = bm.remove(url: url)
                } else {
                    removed = false
                }
                guard removed else { return }
            case "open":
                guard let url = body["url"] as? String,
                      let validated = BookmarksStore.validateHTTPURL(url),
                      KestrelCoreBridge.validateURL(validated.normalized, profile: "human").allowed else {
                    sendFeedback(id: "bookmarks-feedback", message: "Blocked invalid bookmark URL.", kind: "err")
                    return
                }
                actionHandler?.requestOpenNewTab(url: validated.normalized)
                return
            case "exportHTML":
                actionHandler?.requestExportBookmarks { [weak self] msg, ok in
                    self?.sendFeedback(id: "bookmarks-feedback", message: msg, kind: ok ? "ok" : "warn")
                }
                return
            case "importHTML":
                actionHandler?.requestImportBookmarks { [weak self] msg, ok in
                    self?.sendFeedback(id: "bookmarks-feedback", message: msg, kind: ok ? "ok" : "warn")
                    self?.pushBookmarksToInternalPage()
                }
                return
            default:
                break
            }
            store?.markDirty(.bookmarks)
            pushBookmarksToInternalPage()
        case "historyAction":
            guard let store, !store.isPrivate, let action = body["action"] as? String else { return }
            let uuid = (body["id"] as? String).flatMap(UUID.init(uuidString:))
            switch action {
            case "open":
                guard let url = body["url"] as? String,
                      let validated = BookmarksStore.validateHTTPURL(url),
                      KestrelCoreBridge.validateURL(validated.normalized, profile: "human").allowed else {
                    sendFeedback(id: "history-feedback", message: "Blocked invalid history URL.", kind: "err")
                    return
                }
                actionHandler?.requestOpenNewTab(url: validated.normalized)
                return
            case "remove":
                guard let uuid, store.historyStore.remove(id: uuid) else { return }
            case "clear":
                let range = (body["range"] as? String).flatMap(ClearTimeRange.init(rawValue:)) ?? .allTime
                let cutoff: Date? = range == .allTime ? nil : range.cutoffDate()
                let removed = store.historyStore.clear(since: cutoff)
                sendFeedback(
                    id: "history-feedback",
                    message: removed > 0 ? "Cleared \(removed) history entr\(removed == 1 ? "y" : "ies")." : "History is already clear for that range.",
                    kind: "ok"
                )
            default:
                return
            }
            store.markDirty(.history)
            pushHistoryToInternalPage()
        case "getStorageUsage":
            pushStorageUsageToInternalPage()
        case "setRetentionPolicy":
            guard let store else { return }
            if store.isPrivate {
                sendFeedback(id: "data-feedback", message: "Retention settings apply to normal profiles (Private mode clears itself on close).", kind: "warn")
                return
            }
            var next = store.dataMaintenance.policy
            if let v = body["autoCleanEnabled"] as? Bool { next.autoCleanEnabled = v }
            if let v = (body["cacheRetentionDays"] as? NSNumber)?.intValue { next.cacheRetentionDays = v }
            if let v = (body["downloadHistoryDays"] as? NSNumber)?.intValue { next.downloadHistoryDays = v }
            if let v = (body["auditRetentionDays"] as? NSNumber)?.intValue { next.auditRetentionDays = v }
            if let v = (body["auditMaxBytes"] as? NSNumber)?.uint64Value { next.auditMaxBytes = v }
            if let v = (body["idleSiteDataDays"] as? NSNumber)?.intValue { next.idleSiteDataDays = v }
            if let v = body["clearLogsOnQuit"] as? Bool { next.clearLogsOnQuit = v }
            if let v = (body["historyRetentionDays"] as? NSNumber)?.intValue { next.historyRetentionDays = v }
            store.dataMaintenance.updatePolicy(next)
            sendFeedback(id: "data-feedback", message: "Saved retention policy.", kind: "ok")
            pushStorageUsageToInternalPage()
        case "runRetentionNow":
            guard let store else { return }
            if store.isPrivate {
                sendFeedback(id: "data-feedback", message: "Private windows already clear automatically on close.", kind: "warn")
                return
            }
            sendFeedback(id: "data-feedback", message: "Running retention cleanup…", kind: "warn")
            Task { @MainActor [weak self] in
                let res = await store.dataMaintenance.runAutoRetentionIfDue(force: true)
                self?.sendFeedback(id: "data-feedback", message: res.formattedSummary(prefix: "Cleaned"), kind: "ok")
                self?.pushStorageUsageToInternalPage()
            }
        case "clearBrowsingData":
            guard let store else { return }
            let range = (body["range"] as? String).flatMap(ClearTimeRange.init(rawValue:)) ?? .allTime
            let req = ClearDataRequest(
                range: range,
                allProfiles: (body["allProfiles"] as? Bool) ?? false,
                caches: (body["caches"] as? Bool) ?? false,
                runtimeLogsAndClosedTabs: (body["runtimeLogsAndClosedTabs"] as? Bool) ?? false,
                downloadHistory: (body["downloadHistory"] as? Bool) ?? false,
                siteDataAndCookies: (body["siteDataAndCookies"] as? Bool) ?? false,
                auditLog: (body["auditLog"] as? Bool) ?? false,
                downloadedFilters: (body["downloadedFilters"] as? Bool) ?? false,
                history: (body["history"] as? Bool) ?? false
            )
            sendFeedback(id: "data-feedback", message: "Deleting selected browsing data…", kind: "warn")
            Task { @MainActor [weak self] in
                let res = await store.dataMaintenance.clear(request: req)
                self?.sendFeedback(
                    id: "data-feedback",
                    message: res.formattedSummary(prefix: "Deleted"),
                    kind: res.auditBlockedByMDM ? "warn" : "ok"
                )
                self?.hydrateInternalDashboard()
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
                Task { @MainActor [weak self] in
                    await Task.detached(priority: .userInitiated) {
                        _ = KestrelCoreBridge.initShield(extraRules: rules, useDefaults: true)
                        for line in rules.split(separator: "\n") {
                            _ = KestrelCoreBridge.filtersAppendCustom(String(line))
                        }
                    }.value
                    self?.store?.compileContentRuleLists { [weak self] in
                        self?.hydrateInternalDashboard()
                        self?.sendFeedback(id: "rules-feedback", message: "Custom rules saved and compiled into WebKit slots.", kind: "ok")
                    }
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
            guard message.frameInfo.isMainFrame,
                  let rule = body["rule"] as? String,
                  rule.count <= 512,
                  !rule.contains("\n"), !rule.contains("\r"), !rule.contains("\0") else { return }
            let isInternal = Self.isTrustedInternalMessage(message)
            // Block untrusted pages from injecting exception rules (#@#) or scriptlets (#+js / script:inject).
            if !isInternal && (rule.contains("#@#") || rule.contains("#+js(") || rule.contains("script:inject")) {
                return
            }
            let frameHost = message.frameInfo.securityOrigin.host.lowercased()
            let ruleHost = rule.split(separator: "#", maxSplits: 1).first.map { String($0).lowercased() } ?? ""
            if isInternal || (!frameHost.isEmpty && ruleHost == frameHost) {
                let s = store
                Task.detached(priority: .utility) {
                    _ = KestrelCoreBridge.filtersAppendCustom(rule)
                }
                s?.recordEvent(actor: "zapper", action: "save_rule", target: rule, status: "ok", detail: "Persisted cosmetic rule to filters/custom.txt", tokens: 0, owasp: nil)
            }
        case "setPolicy":
            if store?.mdm.disableAgentMode == true {
                sendFeedback(id: "agent-feedback", message: "Agent mode is disabled by MDM policy.", kind: "err")
                return
            }
            if let p = body["policy"] as? String, let policy = AgentPolicy(rawValue: p) {
                store?.setActivePolicy(policy)
                hydrateInternalDashboard()
            }
        case "verifyAudit":
            Task { @MainActor [weak self] in
                let v = await Task.detached(priority: .userInitiated) {
                    KestrelCoreBridge.auditVerify()
                }.value
                self?.sendFeedback(id: "agent-feedback", message: v.valid ? "SHA-256 chain intact across \(v.entry_count) entries." : "Integrity error at \(v.broken_at_id ?? "unknown").", kind: v.valid ? "ok" : "err")
            }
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
            if store?.mdm.disableAgentMode == true {
                sendFeedback(id: "pool-result", message: "Agent mode is disabled by MDM policy.", kind: "err")
                return
            }
            let rawURLs = (body["urls"] as? String ?? "")
                .split(whereSeparator: { $0.isNewline || $0 == "," })
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            sendFeedback(id: "pool-result", message: "Running \(rawURLs.count) zero-paint workers (with visual fallback)…", kind: "warn")
            actionHandler?.requestRunBatch(urls: rawURLs, profile: store?.activeSpace.policy.rawValue ?? "readonly") { [weak self] obj in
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
            if store?.mdm.disableAgentMode == true {
                sendFeedback(id: "ai-feedback", message: "Agent mode is disabled by MDM policy.", kind: "err")
                return
            }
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
        case "extensionAction":
            guard let action = body["action"] as? String,
                  let path = body["path"] as? String, !path.isEmpty else { return }
            switch action {
            case "toggle":
                let enabled = (body["enabled"] as? Bool) ?? false
                actionHandler?.requestSetExtensionEnabled(path: path, enabled: enabled) { [weak self] msg, ok in
                    self?.sendFeedback(id: "manifest-result", message: msg, kind: ok ? "ok" : "err")
                }
            case "remove":
                if let res = actionHandler?.requestRemoveExtension(path: path) {
                    sendFeedback(id: "manifest-result", message: res.message, kind: res.ok ? "ok" : "err")
                }
            default:
                break
            }
        case "consoleLog":
            guard message.frameInfo.isMainFrame,
                  consoleRateLimiter.allow() > 0 else { return }
            let rawLvl = (body["level"] as? String ?? "warn").lowercased()
            let allowedLevels: Set<String> = ["log", "warn", "error", "info", "debug"]
            let lvl = allowedLevels.contains(rawLvl) ? rawLvl : "warn"
            let msg = String((body["message"] as? String ?? "").prefix(240))
            let src = String((body["source"] as? String ?? "").prefix(128))
            store?.recordConsoleEvent(level: lvl, message: msg, source: src, tabID: tabID)
        case "devtoolsPickCoords":
            if let x = (body["x"] as? NSNumber)?.intValue,
               let y = (body["y"] as? NSNumber)?.intValue {
                actionHandler?.requestInspectElement(tabID: tabID, x: x, y: y)
            }
        case "devtoolsPickerCancelled":
            actionHandler?.devtoolsPickerCancelled(tabID: tabID)
        case "enterElementFullscreen":
            guard message.frameInfo.isMainFrame else { return }
            if actionHandler?.requestEnterElementFullscreen(tabID: tabID) != true {
                exitElementFullscreenInJS()
            }
        case "exitElementFullscreen":
            guard message.frameInfo.isMainFrame else { return }
            actionHandler?.requestExitElementFullscreen(tabID: tabID)
        case "mediaState":
            guard let state = Self.parseMediaStatePayload(body) else { return }
            let prefix = message.frameInfo.isMainFrame ? "main" : "sub"
            let sec = message.frameInfo.securityOrigin
            let safeID = state.frameID ?? (message.frameInfo.isMainFrame ? "main" : "unknown")
            let frameKey = "\(prefix):\(sec.protocol)://\(sec.host):\(sec.port):\(safeID)"
            let anyPlaying = recordMediaFrameState(key: frameKey, playing: state.playing, frameInfo: message.frameInfo)
            applyMuteIfNeeded(to: message.frameInfo)
            scheduleMediaStateCommit(anyPlaying: anyPlaying)
        case "networkEvent":
            guard message.frameInfo.isMainFrame,
                  networkEventRateLimiter.allow() > 0,
                  let normalized = Self.normalizeNetworkEvent(body) else { return }
            store?.recordNetworkEvent(
                url: normalized.url,
                method: normalized.method,
                status: normalized.status,
                source: normalized.source,
                detail: "",
                tabID: tabID
            )
        case "networkEventBatch":
            guard message.frameInfo.isMainFrame,
                  let events = body["events"] as? [[String: Any]],
                  !events.isEmpty else { return }
            let capped = Array(events.prefix(40))
            let budget = networkEventRateLimiter.allow(cost: capped.count)
            guard budget > 0 else { return }
            for entry in capped.prefix(budget) {
                guard let normalized = Self.normalizeNetworkEvent(entry) else { continue }
                store?.recordNetworkEvent(
                    url: normalized.url,
                    method: normalized.method,
                    status: normalized.status,
                    source: normalized.source,
                    detail: "",
                    tabID: tabID
                )
            }
        case "passkeyUnavailable":
            guard !KestrelPasskeySupport.hasBrowserPasskeyEntitlement,
                  let store,
                  let tab = store.tabs.first(where: { $0.id == tabID }), !tab.isAgentOwned,
                  let pageURL = webView.url,
                  pageURL.scheme?.lowercased() == "https",
                  message.frameInfo.securityOrigin.protocol.lowercased() == "https" else {
                return
            }
            let sec = message.frameInfo.securityOrigin
            guard !sec.host.isEmpty else { return }
            let originKey = sec.port > 0 ? "https://\(sec.host.lowercased()):\(sec.port)" : "https://\(sec.host.lowercased())"
            let now = Date()
            if let last = lastPasskeyHintByOrigin[originKey],
               now.timeIntervalSince(last) < Self.passkeyHintCooldown {
                return
            }
            lastPasskeyHintByOrigin[originKey] = now
            let op = (body["operation"] as? String) == "create" ? "create" : "get"
            let errName = String(((body["errorName"] as? String) ?? "NotAllowedError").prefix(48))
            store.recordEvent(
                actor: "auth",
                action: "passkey_unavailable",
                target: originKey,
                status: "blocked",
                detail: "WebAuthn \(op) unavailable (\(errName)); missing browser passkey entitlement",
                tokens: 0,
                owasp: nil
            )
            actionHandler?.suggestPasskeyFallback(url: pageURL, operation: op)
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

    /// Strictly validates `mediaState` RPC payloads so integers/strings cannot spoof booleans,
    /// and sanitizes optional `frameId` to ASCII `[A-Za-z0-9-]` (max 40 chars).
    nonisolated static func parseMediaStatePayload(_ body: [String: Any]) -> (playing: Bool, muted: Bool, frameID: String?)? {
        guard let rawPlaying = body["playing"], let rawMuted = body["muted"],
              CFGetTypeID(rawPlaying as CFTypeRef) == CFBooleanGetTypeID(),
              CFGetTypeID(rawMuted as CFTypeRef) == CFBooleanGetTypeID(),
              let playing = rawPlaying as? Bool,
              let muted = rawMuted as? Bool else {
            return nil
        }
        let sanitizedID: String?
        if let rawID = body["frameId"] as? String {
            let filtered = String(rawID.unicodeScalars.filter {
                ($0.value >= 48 && $0.value <= 57) ||
                ($0.value >= 65 && $0.value <= 90) ||
                ($0.value >= 97 && $0.value <= 122) ||
                $0.value == 45
            }.prefix(40))
            sanitizedID = filtered.isEmpty ? nil : filtered
        } else {
            sanitizedID = nil
        }
        return (playing: playing, muted: muted, frameID: sanitizedID)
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

    func sendFeedback(id: String, message: String, kind: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [id, message, kind]),
              let arr = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("(() => { const a = \(arr); window.__kestrelFeedback && window.__kestrelFeedback(a[0], a[1], a[2]); })();")
    }
}
