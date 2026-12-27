#ifndef KESTREL_CORE_H
#define KESTREL_CORE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Memory returned by kestrel_* functions returning char* MUST be freed with kestrel_free_string. */
void kestrel_free_string(char *ptr);

/* Health & version metadata JSON. */
char *kestrel_version_json(void);

/* --- Shield (3-Layer Adblock Engine via brave/adblock-rust) --- */
/* Initialize/reload shield engine from newline-delimited filter rules. Returns JSON summary. */
char *kestrel_shield_init(const char *rules_text, bool use_defaults);

/* Returns JSON array of up to 5 WKContentRuleList JSON slot strings (max 150,000 rules each). */
char *kestrel_shield_content_rule_slots(void);

/* Single-slot fetch & heap release helpers (avoids double-encoding giant rule JSON over FFI). */
uint32_t kestrel_shield_slot_count(void);
char *kestrel_shield_content_rule_slot(uint32_t index);
void kestrel_shield_release_slots(void);

/* Evaluates a single network request against adblock-rust engine. Returns JSON BlockerResult. */
char *kestrel_shield_check_url(const char *url, const char *source_url, const char *request_type);

/* Returns JSON { css: String, scriptlet_js: String } for cosmetic hides and anti-adblock/YouTube scriptlets. */
char *kestrel_shield_cosmetic_resources(const char *page_url);

/* Returns shield telemetry JSON (rule counts, slot distribution, blocked count, latency estimate). */
char *kestrel_shield_stats(void);

/* --- Strict URL Guard (OWASP ASI01 / ASI05) --- */
/* Validates URL against RFC rules, rejects userinfo@ bypasses and prompt-smuggling query params. */
char *kestrel_url_validate(const char *raw_url, const char *policy_profile);
char *kestrel_url_validate_ex(const char *raw_url, const char *policy_profile, bool allow_private_network);

/* Runs adblock-rust lookup microbenchmark inside core (no per-lookup JSON/FFI overhead). */
char *kestrel_shield_bench(uint32_t iterations);

/* Zero-paint HTTP fetch checked against URL Guard & redirect rules. */
char *kestrel_http_fetch(const char *url, const char *policy_profile, bool allow_private_network, uint32_t max_time_secs);

/* Converts sanitized HTML into readable markdown text. */
char *kestrel_html_to_markdown(const char *html, uint32_t max_chars);

/* Strips known tracking query params ($removeparam). Returns cleaned URL string. */
char *kestrel_url_clean_tracking(const char *raw_url);

/* --- Loopback Egress DLP Proxy --- */
/* Starts the Layer-3 loopback proxy on 127.0.0.1:<ephemeral>. Returns JSON { port, token, status }. */
char *kestrel_proxy_start(const char *allowlist_json, const char *profile);

/* Stops the active loopback proxy if running. Returns JSON { stopped: bool }. */
char *kestrel_proxy_stop(void);

/* Updates proxy allowlist and profile dynamically. */
char *kestrel_proxy_configure(const char *allowlist_json, const char *profile);

/* Returns DLP proxy stats & recent blocked egress events JSON. */
char *kestrel_proxy_stats(void);

/* --- CaMeL Capability Security Engine & Hash-Chained Audit Log --- */
/* Evaluates a proposed agent tool call against taint tags & policy profile.
 * Input JSON: { session_id, profile, action, target_url, payload, source_origins[], source_sensitivity, prompt_text }
 * Returns JSON decision: { allowed, requires_hitl, verdict, reason, owasp_id, hitl_sheet }
 */
char *kestrel_camel_evaluate(const char *request_json);

/* Extracts sanitized, schema-validated fields for Q-LLM quarantine boundary (strips prompt injection). */
char *kestrel_camel_quarantine_extract(const char *raw_dom_text, const char *allowed_keys_json, const char *source_origin);

/* Detects indirect prompt injection patterns (CometJacking, base64 exfil, hidden instruction overrides). */
char *kestrel_camel_scan_text(const char *text, const char *source_origin);

/* Quarantines readable markdown line-by-line, replacing flagged instruction patterns with a redaction marker. */
char *kestrel_camel_quarantine_markdown(const char *markdown, const char *source_origin);

/* Returns the active audit JSONL log file path (respects KESTREL_AUDIT_PATH). */
char *kestrel_audit_log_path(void);

/* Appends a deterministic audit entry and returns the hash-chained record JSON. */
char *kestrel_audit_log_append(const char *session_id, const char *actor, const char *action, const char *target, const char *status, const char *detail);

/* Returns recent audit entries + chain integrity verification JSON. */
char *kestrel_audit_log_read(uint32_t limit);

/* Verifies SHA-256 hash chain integrity across the entire audit log. */
char *kestrel_audit_log_verify(void);

/* Prunes audit entries older than max_age_days and/or exceeding max_bytes, re-anchoring to GENESIS. */
char *kestrel_audit_log_prune(uint32_t max_age_days, uint64_t max_bytes);

/* Clears the active audit log file cleanly under cross-process lock. */
char *kestrel_audit_log_clear(void);

/* Returns disk footprint JSON for Rust-managed files (audit log, downloaded filters, custom rules). */
char *kestrel_storage_stats(void);

/* --- Zero-Paint Worker Pool & Adaptive Task Router --- */
/* Runs a public research extraction request with adaptive fallback classification.
 * Returns JSON: { status, lane, needs_visual_fallback, fallback_reason, ax_tree, markdown, token_estimate, latency_ms }
 */
char *kestrel_router_classify(const char *url, uint32_t http_status, const char *html_or_text, bool requires_auth, bool has_overlay);

/* Converts sanitized HTML into compact semantic AXTree refs + markdown summary. */
char *kestrel_html_to_axtree(const char *html, const char *page_url, uint32_t max_elements);

/* --- Offline Local Browser Importer --- */
/* Scans local browser profiles (Arc, Chrome, Safari, Brave, Firefox, Zen, Dia) with zero network access. */
char *kestrel_importer_detect(void);

/* Imports bookmarks, Spaces, and pinned tabs from a detected browser id ("arc","chrome","safari","brave","firefox","zen","dia"). */
char *kestrel_importer_run(const char *browser_id);

/* --- Extension Manifest Auditor (WKWebExtension macOS 15.4+) --- */
/* Scans a manifest.json string for unsupported APIs (e.g. chrome.debugger, devtools) and curated verification. */
char *kestrel_extension_audit_manifest(const char *manifest_json);

/* --- Filter List Pack Manager (EasyList / EasyPrivacy / Peter Lowe / uBO Annoyances) --- */
char *kestrel_filters_status(void);
char *kestrel_filters_update(void);
char *kestrel_filters_append_custom(const char *rule);
char *kestrel_filters_clear_downloaded(void);

/* --- Zero-Paint Headless Worker Pool (up to 5+ concurrent public research tasks) --- */
char *kestrel_pool_run(const char *urls_json, uint32_t max_workers, const char *profile);

/* --- Zero-Knowledge E2EE Vault (AES-256-GCM) --- */
char *kestrel_vault_encrypt(const char *plaintext_json, const char *passphrase);
char *kestrel_vault_decrypt(const char *envelope_json, const char *passphrase);

/* --- ASI08 Circuit Breaker --- */
char *kestrel_breaker_record_failure(const char *session_id, const char *signature);
void kestrel_breaker_reset(const char *session_id);

/* --- CaMeL Dual-LLM Pipeline (P-LLM -> Q-LLM -> Taint Gate -> HITL) --- */
char *kestrel_camel_run_pipeline(const char *session_id, const char *goal, const char *target_url, const char *dom_text, const char *keys_json, const char *profile);

#ifdef __cplusplus
}
#endif

#endif /* KESTREL_CORE_H */
