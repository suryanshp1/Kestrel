import Foundation
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

enum AIProviderTier: String, Codable, CaseIterable, Sendable {
    case appleOnDevice = "apple_on_device"
    case ollamaLocal = "ollama_local"
    case anthropicBYO = "anthropic_byo"
    case openaiBYO = "openai_byo"
    case geminiBYO = "gemini_byo"

    var label: String {
        switch self {
        case .appleOnDevice: return "Apple FoundationModels (On-Device)"
        case .ollamaLocal: return "Local MLX / Ollama (127.0.0.1)"
        case .anthropicBYO: return "Claude (BYO Keychain)"
        case .openaiBYO: return "OpenAI (BYO Keychain)"
        case .geminiBYO: return "Gemini (BYO Keychain)"
        }
    }
}

/// Tiered Local + BYO AI adapter (PRD FR-10).
/// Raw API keys are stored strictly in macOS Keychain and never enter LLM contexts or web DOMs.
enum KestrelAI {
    private static let service = "dev.kestrel.browser.ai-keys"

    static func saveKey(_ key: String, for tier: AIProviderTier) -> Bool {
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tier.rawValue
        ]
        SecItemDelete(query as CFDictionary)
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func hasKey(for tier: AIProviderTier) -> Bool {
        loadKey(for: tier) != nil
    }

    static func loadKey(for tier: AIProviderTier) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tier.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else {
            return nil
        }
        return key
    }

    static func statusSummary() -> [[String: Any]] {
        let appleReady: Bool = {
            if #available(macOS 26.0, *) { return true }
            return false
        }()
        return AIProviderTier.allCases.map { tier in
            let available: Bool
            switch tier {
            case .appleOnDevice: available = appleReady
            case .ollamaLocal: available = true
            default: available = hasKey(for: tier)
            }
            return [
                "id": tier.rawValue,
                "label": tier.label,
                "configured": available,
                "keychainStored": tier != .appleOnDevice && tier != .ollamaLocal && hasKey(for: tier)
            ]
        }
    }

    /// Selects the highest-priority configured local or Keychain-backed BYO model tier.
    static func preferredTier() -> AIProviderTier {
        if #available(macOS 26.0, *) {
            #if canImport(FoundationModels)
            return .appleOnDevice
            #endif
        }
        if hasKey(for: .anthropicBYO) { return .anthropicBYO }
        if hasKey(for: .openaiBYO) { return .openaiBYO }
        if hasKey(for: .geminiBYO) { return .geminiBYO }
        return .ollamaLocal
    }

    /// Runs a quick local Tier-0/Tier-1 prompt triage without sending user cookies or secrets.
    static func triageLocal(prompt: String, completion: @escaping @Sendable (String) -> Void) {
        if #available(macOS 26.0, *) {
            #if canImport(FoundationModels)
            Task {
                do {
                    let session = LanguageModelSession()
                    let resp = try await session.respond(to: prompt)
                    completion(resp.content)
                } catch {
                    completion("FoundationModels error: \(error.localizedDescription)")
                }
            }
            return
            #else
            completion("Tier-0 macOS 26+ FoundationModels adapter ready (build with macOS 26 SDK to bind SystemLanguageModel).")
            return
            #endif
        }
        // Fallback probe to local Ollama/MLX endpoint on loopback only.
        guard let url = URL(string: "http://127.0.0.1:11434/api/tags") else {
            completion("Local AI unavailable; configure a BYO key in Keychain.")
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200, data != nil {
                completion("Local Ollama/MLX detected on 127.0.0.1:11434 (ready for offline Q-LLM parsing).")
            } else {
                completion("No local model server running on 127.0.0.1:11434. Running deterministic Rust CaMeL parser.")
            }
        }.resume()
    }

    private struct ProviderRequestSpec {
        let endpoint: String
        let body: [String: Any]
        let headers: [String: String]
        let timeout: TimeInterval
        let extract: @Sendable ([String: Any]) -> String?
    }

    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    /// Resolves the model ID for a provider tier, allowing UserDefaults override so deployments
    /// are never pinned to stale hardcoded model strings.
    static func modelName(for tier: AIProviderTier, defaults: UserDefaults = .standard) -> String {
        let key = "kestrel.ai.model.\(tier.rawValue)"
        if let custom = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        switch tier {
        case .appleOnDevice: return "system"
        case .ollamaLocal: return "llama3.2"
        case .anthropicBYO: return "claude-3-5-sonnet-latest"
        case .openaiBYO: return "gpt-4o-mini"
        case .geminiBYO: return "gemini-2.0-flash"
        }
    }

    private static func requestSpec(for tier: AIProviderTier, prompt: String, apiKey: String?) -> ProviderRequestSpec? {
        let model = modelName(for: tier)
        switch tier {
        case .appleOnDevice:
            return nil
        case .ollamaLocal:
            return ProviderRequestSpec(
                endpoint: "http://127.0.0.1:11434/api/generate",
                body: ["model": model, "prompt": prompt, "stream": false],
                headers: [:],
                timeout: 10,
                extract: { $0["response"] as? String }
            )
        case .anthropicBYO:
            guard let key = apiKey, !key.isEmpty else { return nil }
            return ProviderRequestSpec(
                endpoint: "https://api.anthropic.com/v1/messages",
                body: [
                    "model": model,
                    "max_tokens": 512,
                    "messages": [["role": "user", "content": prompt]]
                ],
                headers: ["x-api-key": key, "anthropic-version": "2023-06-01"],
                timeout: 25,
                extract: { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
            )
        case .openaiBYO:
            guard let key = apiKey, !key.isEmpty else { return nil }
            return ProviderRequestSpec(
                endpoint: "https://api.openai.com/v1/chat/completions",
                body: [
                    "model": model,
                    "messages": [["role": "user", "content": prompt]]
                ],
                headers: ["Authorization": "Bearer \(key)"],
                timeout: 25,
                extract: {
                    (($0["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
                }
            )
        case .geminiBYO:
            guard let key = apiKey, !key.isEmpty else { return nil }
            // Always send Gemini API key in header (never in URL query string).
            return ProviderRequestSpec(
                endpoint: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent",
                body: ["contents": [["parts": [["text": prompt]]]]],
                headers: ["x-goog-api-key": key],
                timeout: 25,
                extract: {
                    ((($0["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]])?.first?["text"] as? String
                }
            )
        }
    }

    /// Builds a typed, header-authenticated `URLRequest` with explicit timeouts (no secrets in URLs).
    static func buildRequest(for tier: AIProviderTier, prompt: String, apiKey: String?) -> URLRequest? {
        guard let spec = requestSpec(for: tier, prompt: prompt, apiKey: apiKey),
              let url = URL(string: spec.endpoint) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = spec.timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in spec.headers {
            req.setValue(value, forHTTPHeaderField: name)
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: spec.body)
        return req
    }

    /// Runs a real prompt against local Ollama (127.0.0.1) or a Keychain-backed BYO cloud provider.
    /// Raw API keys remain strictly inside URLRequest headers and never touch URLs or web DOMs.
    static func runPrompt(tier: AIProviderTier, prompt: String, completion: @escaping @Sendable (String) -> Void) {
        if tier == .appleOnDevice {
            triageLocal(prompt: prompt, completion: completion)
            return
        }
        let apiKey: String? = (tier == .ollamaLocal) ? nil : loadKey(for: tier)
        guard let spec = requestSpec(for: tier, prompt: prompt, apiKey: apiKey),
              let req = buildRequest(for: tier, prompt: prompt, apiKey: apiKey) else {
            completion("No \(tier.label) key stored in Keychain.")
            return
        }
        let extract = spec.extract
        sharedSession.dataTask(with: req) { data, _, err in
            if let err {
                completion("\(tier.label) error: \(err.localizedDescription)")
                return
            }
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = extract(obj) {
                completion(text)
            } else {
                completion(data.flatMap { String(data: $0, encoding: .utf8) } ?? "Empty response")
            }
        }.resume()
    }
}
