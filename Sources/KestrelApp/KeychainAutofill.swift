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

    static func save(origin: String, username: String, password: String) -> Bool {
        let normalized = normalizeOrigin(origin)
        guard !normalized.isEmpty,
              let payload = try? JSONSerialization.data(withJSONObject: ["u": username, "p": password]) else {
            return false
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = payload
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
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

    static func normalizeOrigin(_ raw: String) -> String {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else {
            return ""
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// Injects stored credentials strictly into matching same-origin inputs using callAsyncJavaScript
    /// arguments (zero string interpolation / JS injection surface, zero secret echoed back).
    @MainActor
    static func fillActivePage(webView: WKWebView) async -> [String: Any] {
        guard let currentURL = webView.url?.absoluteString else {
            return ["ok": false, "injected": false, "reason": "No active URL", "secret_exposed_to_llm": false]
        }
        let origin = normalizeOrigin(currentURL)
        guard !origin.isEmpty else {
            return ["ok": false, "injected": false, "reason": "Autofill restricted to http/https origins", "secret_exposed_to_llm": false]
        }
        guard let cred = load(origin: origin) else {
            return ["ok": false, "injected": false, "origin": origin, "reason": "No Keychain credential stored for \(origin)", "secret_exposed_to_llm": false]
        }

        let js = """
        if (location.origin !== expectedOrigin) {
          return JSON.stringify({ ok: false, injected: false, reason: 'Origin mismatch' });
        }
        const pw = document.querySelector('input[type="password"]');
        if (!pw) {
          return JSON.stringify({ ok: false, injected: false, reason: 'No password input found' });
        }
        const user = document.querySelector('input[type="email"], input[autocomplete="username"], input[name*="user" i], input[name*="email" i], input[type="text"]');
        const setVal = (el, val) => {
          const proto = Object.getPrototypeOf(el);
          const desc = Object.getOwnPropertyDescriptor(proto, 'value') || Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
          if (desc && desc.set) desc.set.call(el, val); else el.value = val;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
        };
        if (user) setVal(user, username);
        setVal(pw, password);
        return JSON.stringify({ ok: true, injected: true, filled_username: Boolean(user) });
        """
        do {
            let val = try await webView.callAsyncJavaScript(
                js,
                arguments: [
                    "expectedOrigin": origin,
                    "username": cred.username,
                    "password": cred.password
                ],
                in: nil,
                contentWorld: .page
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
