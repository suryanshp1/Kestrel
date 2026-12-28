import Foundation
import Security
import WebKit

/// Origin-scoped macOS Keychain credential autofill (PRD ADR-03 / OWASP ASI03).
/// Raw usernames and passwords NEVER enter the LLM context, MCP responses, or audit logs;
/// they are written directly into matching same-origin DOM inputs after Touch ID HITL approval.
enum KeychainAutofill {
    private static let service = "dev.kestrel.browser.autofill"

    struct Credential {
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

    static func save(origin: String, username: String, password: String) -> Bool {
        let normalized = normalizeOrigin(origin)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              !trimmedUser.isEmpty,
              !password.isEmpty,
              let payload = try? JSONSerialization.data(withJSONObject: ["u": trimmedUser, "p": password]) else {
            return false
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecAttrLabel as String] = trimmedUser
        add[kSecValueData as String] = payload
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(origin: String) -> Bool {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Returns origin + username metadata ONLY; passwords are never returned from this helper.
    static func listEntries() -> [StoredCredentialSummary] {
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
        return items.compactMap { item -> StoredCredentialSummary? in
            guard let origin = item[kSecAttrAccount as String] as? String, !origin.isEmpty else { return nil }
            let username = (item[kSecAttrLabel as String] as? String) ?? "(saved login)"
            return StoredCredentialSummary(origin: origin, username: username)
        }
        .sorted { $0.origin.localizedCaseInsensitiveCompare($1.origin) == .orderedAscending }
    }

    static func load(origin: String) -> Credential? {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized,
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

    /// Metadata-only check: returns true if a credential exists for the normalized https:// origin
    /// without decrypting or loading the password into memory.
    static func hasCredential(forOrigin origin: String) -> Bool {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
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
    static func fillActivePage(webView: WKWebView, expectedOrigin: String? = nil) async -> [String: Any] {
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
        guard let cred = load(origin: origin) else {
            return ["ok": false, "injected": false, "origin": origin, "reason": "No Keychain credential stored for \(origin)", "secret_exposed_to_llm": false]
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
