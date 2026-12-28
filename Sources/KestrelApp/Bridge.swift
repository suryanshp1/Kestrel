import CKestrelCore
import Foundation

/// Safe Swift wrapper around the Rust `kestrel-core` C-ABI static library.
enum KestrelCoreBridge {
    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()

    static func isoTimestamp(_ date: Date = Date()) -> String {
        date.ISO8601Format()
    }

    static func decodeJSON<T: Decodable>(_ type: T.Type, data: Data) -> T? {
        try? decoder.decode(type, from: data)
    }

    private static func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "{}" }
        defer { kestrel_free_string(ptr) }
        return String(cString: ptr)
    }

    private static func decode<T: Decodable>(_ type: T.Type, json: String) -> T? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private static func encodeJSON<T: Encodable>(_ value: T, fallback: String = "[]") -> String {
        guard let data = try? encoder.encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return fallback
        }
        return str
    }

    static func versionJSON() -> String {
        takeString(kestrel_version_json())
    }

    static func initShield(extraRules: String, useDefaults: Bool = true) -> String {
        extraRules.withCString { cRules in
            takeString(kestrel_shield_init(cRules, useDefaults))
        }
    }

    static func contentRuleSlots() -> [String] {
        let count = contentRuleSlotCount()
        guard count > 0 else { return ["[]"] }
        return (0..<count).map { contentRuleSlot(at: $0) }
    }

    static func contentRuleSlotCount() -> Int {
        Int(kestrel_shield_slot_count())
    }

    static func contentRuleSlot(at index: Int) -> String {
        takeString(kestrel_shield_content_rule_slot(UInt32(index)))
    }

    static func releaseContentRuleSlots() {
        kestrel_shield_release_slots()
    }

    static func checkShieldURL(url: String, sourceURL: String, type: String = "script") -> ShieldCheckDTO {
        let raw = url.withCString { cUrl in
            sourceURL.withCString { cSrc in
                type.withCString { cType in
                    takeString(kestrel_shield_check_url(cUrl, cSrc, cType))
                }
            }
        }
        return decode(ShieldCheckDTO.self, json: raw)
            ?? ShieldCheckDTO(blocked: false, exception: nil, filter: nil, redirect: nil, latency_us: 0)
    }

    static func cosmeticResources(for pageURL: String) -> CosmeticDTO {
        let raw = pageURL.withCString { cUrl in
            takeString(kestrel_shield_cosmetic_resources(cUrl))
        }
        return decode(CosmeticDTO.self, json: raw)
            ?? CosmeticDTO(css: "", scriptlet_js: "", hide_selector_count: 0)
    }

    static func shieldStats() -> ShieldStatsDTO {
        let raw = takeString(kestrel_shield_stats())
        return decode(ShieldStatsDTO.self, json: raw)
            ?? ShieldStatsDTO(
                raw_rule_count: 0, compiled_rule_count: 0, skipped_rule_count: 0,
                slot_count: 1, rules_hash: nil, max_capacity: 750_000, blocked_requests: 0,
                total_checks: 0, avg_lookup_us: 0, backend: "adblock-rust 0.13"
            )
    }

    static func validateURL(
        _ rawURL: String,
        profile: String = "human",
        allowPrivateNetwork: Bool = false
    ) -> UrlValidationDTO {
        let raw = rawURL.withCString { cUrl in
            profile.withCString { cProf in
                takeString(kestrel_url_validate_ex(cUrl, cProf, allowPrivateNetwork))
            }
        }
        return decode(UrlValidationDTO.self, json: raw)
            ?? UrlValidationDTO(
                allowed: false, normalized_url: nil, host: nil, scheme: nil,
                cleaned_tracking_count: 0, reason: "URL validation failed", owasp_id: "ASI05"
            )
    }

    static func cleanTracking(_ rawURL: String) -> String {
        rawURL.withCString { cUrl in
            takeString(kestrel_url_clean_tracking(cUrl))
        }
    }

    static func startProxy(allowlist: [String], profile: String) -> ProxyStartDTO? {
        let allowJSON = encodeJSON(allowlist)
        let raw = allowJSON.withCString { cAllow in
            profile.withCString { cProf in
                takeString(kestrel_proxy_start(cAllow, cProf))
            }
        }
        guard let dto = decode(ProxyStartDTO.self, json: raw), dto.running else { return nil }
        return dto
    }

    static func stopProxy() {
        _ = takeString(kestrel_proxy_stop())
    }

    static func evaluateCamel(
        sessionID: String,
        profile: String,
        action: String,
        targetURL: String,
        payload: String,
        sourceOrigins: [String],
        sensitivity: String,
        stepCount: Int = 1
    ) -> CamelDecisionDTO {
        let dict: [String: Any] = [
            "session_id": sessionID,
            "profile": profile,
            "action": action,
            "target_url": targetURL,
            "payload": payload,
            "source_origins": sourceOrigins,
            "source_sensitivity": sensitivity,
            "prompt_text": "",
            "step_count": stepCount
        ]
        let reqData = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
        let reqJSON = String(data: reqData, encoding: .utf8) ?? "{}"
        let raw = reqJSON.withCString { cReq in
            takeString(kestrel_camel_evaluate(cReq))
        }
        return decode(CamelDecisionDTO.self, json: raw)
            ?? CamelDecisionDTO(
                allowed: false, requires_hitl: false, verdict: "deny",
                reason: "CaMeL evaluation error", owasp_id: "ASI02", taint_detected: false, hitl_sheet: nil
            )
    }

    static func auditLogPath() -> String {
        takeString(kestrel_audit_log_path())
    }

    static func auditAppend(sessionID: String, actor: String, action: String, target: String, status: String, detail: String) {
        sessionID.withCString { cS in
            actor.withCString { cA in
                action.withCString { cAct in
                    target.withCString { cT in
                        status.withCString { cSt in
                            detail.withCString { cD in
                                _ = takeString(kestrel_audit_log_append(cS, cA, cAct, cT, cSt, cD))
                            }
                        }
                    }
                }
            }
        }
    }

    static func auditRead(limit: UInt32 = 30) -> AuditReadDTO? {
        decode(AuditReadDTO.self, json: takeString(kestrel_audit_log_read(limit)))
    }

    static func auditVerify() -> AuditVerifyDTO {
        decode(AuditVerifyDTO.self, json: takeString(kestrel_audit_log_verify()))
            ?? AuditVerifyDTO(valid: false, entry_count: 0, broken_at_id: "decode-error", head_hash: "")
    }

    static func auditPrune(maxAgeDays: UInt32, maxBytes: UInt64) -> AuditPruneDTO {
        decode(AuditPruneDTO.self, json: takeString(kestrel_audit_log_prune(maxAgeDays, maxBytes)))
            ?? AuditPruneDTO(pruned_entries: 0, kept_entries: 0, reclaimed_bytes: 0, prior_head_hash: "", new_head_hash: "")
    }

    static func auditClear() -> AuditPruneDTO {
        decode(AuditPruneDTO.self, json: takeString(kestrel_audit_log_clear()))
            ?? AuditPruneDTO(pruned_entries: 0, kept_entries: 0, reclaimed_bytes: 0, prior_head_hash: "", new_head_hash: "GENESIS")
    }

    static func storageStats() -> RustStorageStatsDTO {
        decode(RustStorageStatsDTO.self, json: takeString(kestrel_storage_stats()))
            ?? RustStorageStatsDTO(audit_bytes: 0, filter_cache_bytes: 0, custom_rules_bytes: 0, audit_path: "")
    }

    static func detectBrowsers() -> [DetectedBrowserDTO] {
        decode([DetectedBrowserDTO].self, json: takeString(kestrel_importer_detect())) ?? []
    }

    static func runImport(browserID: String) -> ImportResultDTO? {
        browserID.withCString { cID in
            decode(ImportResultDTO.self, json: takeString(kestrel_importer_run(cID)))
        }
    }

    static func auditExtensionManifest(_ manifestJSON: String) -> ExtensionAuditDTO? {
        manifestJSON.withCString { cMan in
            decode(ExtensionAuditDTO.self, json: takeString(kestrel_extension_audit_manifest(cMan)))
        }
    }

    static func filtersStatus() -> [[String: Any]] {
        let raw = takeString(kestrel_filters_status())
        guard let data = raw.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return arr
    }

    static func filtersUpdateJSON() -> String {
        takeString(kestrel_filters_update())
    }

    static func filtersAppendCustom(_ rule: String) -> String {
        rule.withCString { cRule in
            takeString(kestrel_filters_append_custom(cRule))
        }
    }

    static func filtersClearDownloaded() -> FilterClearDTO {
        decode(FilterClearDTO.self, json: takeString(kestrel_filters_clear_downloaded()))
            ?? FilterClearDTO(removed_files: 0, reclaimed_bytes: 0)
    }

    static func poolRunJSON(urls: [String], maxWorkers: UInt32 = 5, profile: String = "agent_readonly") -> String {
        let urlsJSON = encodeJSON(urls)
        return urlsJSON.withCString { cUrls in
            profile.withCString { cProf in
                takeString(kestrel_pool_run(cUrls, maxWorkers, cProf))
            }
        }
    }

    static func vaultEncrypt(plaintextJSON: String, passphrase: String) -> String {
        plaintextJSON.withCString { cPt in
            passphrase.withCString { cPass in
                takeString(kestrel_vault_encrypt(cPt, cPass))
            }
        }
    }

    static func vaultDecrypt(envelopeJSON: String, passphrase: String) -> String {
        envelopeJSON.withCString { cEnv in
            passphrase.withCString { cPass in
                takeString(kestrel_vault_decrypt(cEnv, cPass))
            }
        }
    }

    static func breakerRecordFailure(sessionID: String, signature: String) -> Bool {
        let raw = sessionID.withCString { cSid in
            signature.withCString { cSig in
                takeString(kestrel_breaker_record_failure(cSid, cSig))
            }
        }
        guard let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (dict["tripped"] as? Bool) ?? false
    }

    static func breakerReset(sessionID: String) {
        sessionID.withCString { cSid in
            kestrel_breaker_reset(cSid)
        }
    }

    static func camelRunPipelineJSON(
        sessionID: String,
        goal: String,
        targetURL: String,
        domText: String,
        keys: [String],
        profile: String
    ) -> String {
        let keysJSON = encodeJSON(keys)
        return sessionID.withCString { cSid in
            goal.withCString { cGoal in
                targetURL.withCString { cURL in
                    domText.withCString { cDom in
                        keysJSON.withCString { cKeys in
                            profile.withCString { cProf in
                                takeString(kestrel_camel_run_pipeline(cSid, cGoal, cURL, cDom, cKeys, cProf))
                            }
                        }
                    }
                }
            }
        }
    }

    struct QuarantineMarkdownResult: Codable, Sendable {
        let markdown: String
        let stripped_injections: Int
    }

    static func quarantineMarkdown(_ markdown: String, sourceOrigin: String) -> QuarantineMarkdownResult {
        let raw = markdown.withCString { cMd in
            sourceOrigin.withCString { cOrig in
                takeString(kestrel_camel_quarantine_markdown(cMd, cOrig))
            }
        }
        return decode(QuarantineMarkdownResult.self, json: raw)
            ?? QuarantineMarkdownResult(markdown: "", stripped_injections: 1)
    }
}
