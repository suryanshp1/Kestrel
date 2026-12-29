import Foundation
import Security
import WebKit

/// Origin-scoped macOS Keychain credential autofill (PRD ADR-03 / OWASP ASI03).
/// Supports multiple accounts per origin while remaining backward-compatible with legacy
/// origin-only Keychain items. Raw usernames and passwords NEVER enter the LLM context,
/// MCP responses, or audit logs; they are written directly into matching same-origin DOM
/// inputs after Touch ID HITL approval.
enum KeychainAutofill {
    private static let service = "dev.kestrel.browser.autofill"
    /// ASCII Unit Separator: cannot occur in normalized URL origins.
    private nonisolated static let accountSeparator = "\u{1F}"

    struct Credential: Equatable, Sendable {
        let username: String
        let password: String
    }

    struct StoredCredentialSummary: Equatable, Sendable {
        let origin: String
        let username: String

        func toPayloadDictionary() -> [String: String] {
            ["origin": origin, "username": username]
        }
    }

    nonisolated static func storageAccountKey(origin: String, username: String) -> String {
        let normalized = normalizeOrigin(origin)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              !trimmedUser.isEmpty,
              !trimmedUser.contains(accountSeparator) else { return "" }
        return "\(normalized)\(accountSeparator)\(trimmedUser)"
    }

    nonisolated static func parseStorageAccountKey(_ raw: String) -> (origin: String, username: String?) {
        if let idx = raw.firstIndex(of: Character(accountSeparator)) {
            let origin = String(raw[..<idx])
            let user = String(raw[raw.index(after: idx)...])
            return (origin, user.isEmpty ? nil : user)
        }
        return (raw, nil)
    }

    nonisolated static func matchesOrigin(_ storedAccount: String, origin: String) -> Bool {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty else { return false }
        let parsed = parseStorageAccountKey(storedAccount)
        return parsed.origin == normalized
    }

    static func save(origin: String, username: String, password: String) -> Bool {
        let normalized = normalizeOrigin(origin)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let compositeKey = storageAccountKey(origin: normalized, username: trimmedUser)
        guard !compositeKey.isEmpty,
              !password.isEmpty,
              let payload = try? JSONSerialization.data(withJSONObject: ["u": trimmedUser, "p": password]) else {
            return false
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: compositeKey
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecAttrLabel as String] = trimmedUser
        add[kSecValueData as String] = payload
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { return false }

        // Upgrade legacy origin-only item ONLY when its username matches the saved account.
        if let legacy = loadLegacy(origin: normalized), legacy.username == trimmedUser {
            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: normalized
            ]
            SecItemDelete(legacyQuery as CFDictionary)
        }
        return true
    }

    static func delete(origin: String, username: String? = nil) -> Bool {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty else { return false }
        let trimmedUser = username?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedUser, !trimmedUser.isEmpty {
            let compositeKey = storageAccountKey(origin: normalized, username: trimmedUser)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: compositeKey
            ]
            let status = SecItemDelete(query as CFDictionary)
            var legacyOK = true
            if let legacy = loadLegacy(origin: normalized), legacy.username == trimmedUser {
                let legacyQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: normalized
                ]
                let legacyStatus = SecItemDelete(legacyQuery as CFDictionary)
                legacyOK = legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound
            }
            return (status == errSecSuccess || status == errSecItemNotFound) && legacyOK
        }

        // Delete all entries (composite + legacy) belonging to this origin.
        let matchingAccounts = listRawAttributes().compactMap { item -> String? in
            guard let account = item[kSecAttrAccount as String] as? String,
                  matchesOrigin(account, origin: normalized) else { return nil }
            return account
        }
        var ok = true
        for account in matchingAccounts {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                ok = false
            }
        }
        return ok
    }

    /// Returns origin + username metadata ONLY; passwords are never returned from this helper.
    static func listEntries() -> [StoredCredentialSummary] {
        var byKey: [String: StoredCredentialSummary] = [:]
        var isCompositeByKey: [String: Bool] = [:]
        for item in listRawAttributes() {
            guard let rawAccount = item[kSecAttrAccount as String] as? String, !rawAccount.isEmpty else { continue }
            let parsed = parseStorageAccountKey(rawAccount)
            guard !parsed.origin.isEmpty else { continue }
            let label = (item[kSecAttrLabel as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let username = parsed.username ?? ((label?.isEmpty == false) ? label! : "(saved login)")
            let dedupeKey = "\(parsed.origin)\(accountSeparator)\(username)"
            let isComposite = parsed.username != nil
            if byKey[dedupeKey] == nil || (isComposite && isCompositeByKey[dedupeKey] == false) {
                byKey[dedupeKey] = StoredCredentialSummary(origin: parsed.origin, username: username)
                isCompositeByKey[dedupeKey] = isComposite
            }
        }
        return byKey.values.sorted {
            let cmp = $0.origin.localizedCaseInsensitiveCompare($1.origin)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending
        }
    }

    static func loadAll(origin: String) -> [Credential] {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty else { return [] }
        // Query attributes only first so unrelated origins' passwords are never decrypted into memory.
        let attrs = listRawAttributes()
        let matchingAccounts = attrs.compactMap { item -> String? in
            guard let rawAccount = item[kSecAttrAccount as String] as? String,
                  matchesOrigin(rawAccount, origin: normalized) else {
                return nil
            }
            return rawAccount
        }
        guard !matchingAccounts.isEmpty else { return [] }

        var byUser: [String: Credential] = [:]
        var isCompositeByUser: [String: Bool] = [:]
        for rawAccount in matchingAccounts {
            let itemQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: rawAccount,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(itemQuery as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let u = obj["u"], !u.isEmpty,
                  let p = obj["p"], !p.isEmpty else {
                continue
            }
            let isComposite = parseStorageAccountKey(rawAccount).username != nil
            if byUser[u] == nil || (isComposite && isCompositeByUser[u] == false) {
                byUser[u] = Credential(username: u, password: p)
                isCompositeByUser[u] = isComposite
            }
        }
        return byUser.values.sorted {
            $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending
        }
    }

    static func load(origin: String, username: String? = nil) -> Credential? {
        let all = loadAll(origin: origin)
        if let username = username?.trimmingCharacters(in: .whitespacesAndNewlines), !username.isEmpty {
            return all.first { $0.username == username }
        }
        return all.first
    }

    private static func loadLegacy(origin: String) -> Credential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: origin,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let u = obj["u"],
              let p = obj["p"] else {
            return nil
        }
        return Credential(username: u, password: p)
    }

    private static func listRawAttributes() -> [[String: Any]] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else {
            return []
        }
        return items
    }

    /// Metadata-only check: returns true if at least one credential exists for the normalized
    /// https:// origin without decrypting or loading any password into memory.
    static func hasCredential(forOrigin origin: String) -> Bool {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty else { return false }
        return listRawAttributes().contains { item in
            guard let rawAccount = item[kSecAttrAccount as String] as? String else { return false }
            return matchesOrigin(rawAccount, origin: normalized)
        }
    }

    nonisolated static func shouldOfferSavePrompt(
        origin: String,
        username: String,
        password: String,
        isPrivate: Bool,
        isAgentOwned: Bool,
        existing: Credential?
    ) -> Bool {
        guard !isPrivate, !isAgentOwned else { return false }
        let normalized = normalizeOrigin(origin)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !cleanUser.isEmpty, !password.isEmpty else { return false }
        if let existing, existing.username == cleanUser, existing.password == password {
            return false
        }
        return true
    }

    /// Isolated `kestrel-autofill` content-world observer detecting user-submitted HTTPS login forms.
    /// Page JS cannot inspect, hook, or spoof messages sent from this world.
    static let savePromptObserverJS = #"""
    (() => {
      if (location.protocol !== 'https:' || window.__kestrelAutofillObserver) return;
      window.__kestrelAutofillObserver = true;
      const isVisible = (el) => {
        if (!el) return false;
        const r = el.getBoundingClientRect();
        const cs = getComputedStyle(el);
        return r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden';
      };
      const captureFromScope = (scope) => {
        if (!scope || !window.webkit?.messageHandlers?.kestrelAutofill) return;
        const pwList = Array.from(scope.querySelectorAll('input[type="password"]')).filter(isVisible);
        const pw = pwList[0];
        if (!pw || !pw.value) return;
        const user = scope.querySelector('input[type="email"], input[autocomplete="username"], input[name*="user" i], input[name*="email" i], input[type="text"]');
        const username = user && user.value ? user.value.trim() : '';
        if (!username) return;
        try {
          window.webkit.messageHandlers.kestrelAutofill.postMessage({
            type: 'offerSave',
            username: username.slice(0, 160),
            password: pw.value.slice(0, 512)
          });
        } catch (_) {}
      };
      document.addEventListener('submit', (ev) => {
        captureFromScope(ev.target && ev.target.querySelectorAll ? ev.target : document);
      }, true);
    })();
    """#

    static func normalizeOrigin(_ raw: String, allowLoopbackHTTP: Bool = false) -> String {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            return ""
        }
        let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (allowLoopbackHTTP && scheme == "http" && isLoopback) else {
            return ""
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// Injects stored credentials strictly into visible same-origin HTTPS inputs inside an isolated
    /// WKContentWorld so page JS cannot hook DOM setters/querySelector to intercept secrets.
    @MainActor
    static func fillActivePage(
        webView: WKWebView,
        expectedOrigin: String? = nil,
        credential selectedCredential: Credential? = nil
    ) async -> [String: Any] {
        guard let currentURL = webView.url?.absoluteString else {
            return ["ok": false, "injected": false, "reason": "No active URL", "secret_exposed_to_llm": false]
        }
        let origin = normalizeOrigin(currentURL)
        guard !origin.isEmpty else {
            return ["ok": false, "injected": false, "reason": "Autofill restricted to https:// origins", "secret_exposed_to_llm": false]
        }
        if let expected = expectedOrigin, origin != expected {
            return ["ok": false, "injected": false, "origin": origin, "reason": "Origin changed after approval; autofill aborted", "secret_exposed_to_llm": false]
        }
        let cred: Credential
        if let selectedCredential {
            cred = selectedCredential
        } else {
            let all = loadAll(origin: origin)
            guard !all.isEmpty else {
                return ["ok": false, "injected": false, "origin": origin, "reason": "No Keychain credential stored for \(origin)", "secret_exposed_to_llm": false]
            }
            if all.count > 1 {
                return ["ok": false, "injected": false, "origin": origin, "reason": "Multiple accounts saved for \(origin) (\(all.count)); choose an account manually in Kestrel.", "secret_exposed_to_llm": false]
            }
            cred = all[0]
        }

        let js = """
        if (location.origin !== expectedOrigin) {
          return JSON.stringify({ ok: false, injected: false, reason: 'Origin mismatch' });
        }
        const isVisible = (el) => {
          if (!el) return false;
          const r = el.getBoundingClientRect();
          const cs = getComputedStyle(el);
          return r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden';
        };
        const pwCandidates = Array.from(document.querySelectorAll('input[type="password"]')).filter(isVisible);
        const pw = pwCandidates[0];
        if (!pw) {
          return JSON.stringify({ ok: false, injected: false, reason: 'No visible password input found' });
        }
        const scope = pw.form || document;
        const user = scope.querySelector('input[type="email"], input[autocomplete="username"], input[name*="user" i], input[name*="email" i]');
        const setVal = (el, val) => {
          const proto = Object.getPrototypeOf(el);
          const desc = Object.getOwnPropertyDescriptor(proto, 'value') || Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
          if (desc && desc.set) desc.set.call(el, val); else el.value = val;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
        };
        if (user && isVisible(user)) setVal(user, username);
        setVal(pw, password);
        return JSON.stringify({ ok: true, injected: true, filled_username: Boolean(user && isVisible(user)) });
        """
        do {
            let autofillWorld = WKContentWorld.world(name: "kestrel-autofill")
            let val = try await webView.callAsyncJavaScript(
                js,
                arguments: [
                    "expectedOrigin": origin,
                    "username": cred.username,
                    "password": cred.password
                ],
                in: nil,
                contentWorld: autofillWorld
            )
            if let s = val as? String,
               let d = s.data(using: .utf8),
               var obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                obj["origin"] = origin
                obj["secret_exposed_to_llm"] = false
                return obj
            }
            return ["ok": true, "injected": true, "origin": origin, "secret_exposed_to_llm": false]
        } catch {
            return ["ok": false, "injected": false, "origin": origin, "reason": error.localizedDescription, "secret_exposed_to_llm": false]
        }
    }
}
