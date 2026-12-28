//! Thin C-ABI client for the shared `libkestrel_core.dylib` bundled at
//! `Kestrel.app/Contents/Frameworks/libkestrel_core.dylib`.
//! Eliminates static duplication of adblock-rust, psl, regex, idna, and Rust std across
//! `KestrelApp` and `kestrel` CLI while preserving identical schemas and panic safety.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};

extern "C" {
    fn kestrel_free_string(ptr: *mut c_char);
    fn kestrel_shield_check_url(
        url: *const c_char,
        source_url: *const c_char,
        request_type: *const c_char,
    ) -> *mut c_char;
    fn kestrel_shield_stats() -> *mut c_char;
    fn kestrel_shield_bench(iterations: u32) -> *mut c_char;
    fn kestrel_url_validate(raw_url: *const c_char, policy_profile: *const c_char) -> *mut c_char;
    fn kestrel_url_validate_ex(
        raw_url: *const c_char,
        policy_profile: *const c_char,
        allow_private_network: bool,
    ) -> *mut c_char;
    fn kestrel_camel_evaluate(request_json: *const c_char) -> *mut c_char;
    fn kestrel_camel_quarantine_extract(
        raw_dom_text: *const c_char,
        allowed_keys_json: *const c_char,
        source_origin: *const c_char,
    ) -> *mut c_char;
    fn kestrel_camel_scan_text(text: *const c_char, source_origin: *const c_char) -> *mut c_char;
    fn kestrel_camel_quarantine_markdown(
        markdown: *const c_char,
        source_origin: *const c_char,
    ) -> *mut c_char;
    fn kestrel_audit_log_append(
        session_id: *const c_char,
        actor: *const c_char,
        action: *const c_char,
        target: *const c_char,
        status: *const c_char,
        detail: *const c_char,
    ) -> *mut c_char;
    fn kestrel_audit_log_read(limit: u32) -> *mut c_char;
    fn kestrel_audit_log_verify() -> *mut c_char;
    fn kestrel_breaker_record_failure(
        session_id: *const c_char,
        signature: *const c_char,
    ) -> *mut c_char;
    fn kestrel_breaker_reset(session_id: *const c_char);
    fn kestrel_camel_run_pipeline(
        session_id: *const c_char,
        goal: *const c_char,
        target_url: *const c_char,
        dom_text: *const c_char,
        keys_json: *const c_char,
        profile: *const c_char,
    ) -> *mut c_char;
    fn kestrel_router_classify(
        url: *const c_char,
        http_status: u32,
        html_or_text: *const c_char,
        requires_auth: bool,
        has_overlay: bool,
    ) -> *mut c_char;
    fn kestrel_html_to_axtree(
        html: *const c_char,
        page_url: *const c_char,
        max_elements: u32,
    ) -> *mut c_char;
    fn kestrel_html_to_markdown(html: *const c_char, max_chars: u32) -> *mut c_char;
    fn kestrel_importer_detect() -> *mut c_char;
    fn kestrel_importer_run(browser_id: *const c_char) -> *mut c_char;
    fn kestrel_extension_audit_manifest(manifest_json: *const c_char) -> *mut c_char;
    fn kestrel_filters_status() -> *mut c_char;
    fn kestrel_filters_update() -> *mut c_char;
    fn kestrel_pool_run(
        urls_json: *const c_char,
        max_workers: u32,
        profile: *const c_char,
    ) -> *mut c_char;
    fn kestrel_vault_encrypt(
        plaintext_json: *const c_char,
        passphrase: *const c_char,
    ) -> *mut c_char;
    fn kestrel_vault_decrypt(
        envelope_json: *const c_char,
        passphrase: *const c_char,
    ) -> *mut c_char;
    fn kestrel_http_fetch(
        url: *const c_char,
        policy_profile: *const c_char,
        allow_private_network: bool,
        max_time_secs: u32,
    ) -> *mut c_char;
}

fn cstr(s: &str) -> CString {
    match CString::new(s) {
        Ok(c) => c,
        Err(_) => CString::new(s.replace('\0', "")).unwrap_or_default(),
    }
}

fn take_string(ptr: *mut c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    let out = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
    unsafe { kestrel_free_string(ptr) };
    out
}

fn parse_value(raw: String, fallback: Value) -> Value {
    serde_json::from_str(&raw).unwrap_or(fallback)
}

pub mod shield {
    use super::*;

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct BlockerResult {
        #[serde(default)]
        pub blocked: bool,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    pub fn check_url(url: &str, source_url: &str, request_type: &str) -> BlockerResult {
        let u = cstr(url);
        let s = cstr(source_url);
        let t = cstr(request_type);
        let raw = unsafe { take_string(kestrel_shield_check_url(u.as_ptr(), s.as_ptr(), t.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or(BlockerResult {
            blocked: false,
            extra: serde_json::Map::new(),
        })
    }

    pub fn get_stats() -> Value {
        let raw = unsafe { take_string(kestrel_shield_stats()) };
        parse_value(raw, json!({}))
    }

    pub fn bench(iterations: u32) -> Value {
        let raw = unsafe { take_string(kestrel_shield_bench(iterations)) };
        parse_value(raw, json!({}))
    }
}

pub mod url_guard {
    use super::*;

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct UrlGuardResult {
        #[serde(default)]
        pub allowed: bool,
        #[serde(default)]
        pub normalized_url: Option<String>,
        #[serde(default)]
        pub reason: Option<String>,
        #[serde(default)]
        pub owasp_id: Option<String>,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    fn deny_fallback() -> UrlGuardResult {
        UrlGuardResult {
            allowed: false,
            normalized_url: None,
            reason: Some("URL guard FFI returned invalid JSON".into()),
            owasp_id: Some("ASI05".into()),
            extra: serde_json::Map::new(),
        }
    }

    pub fn validate_url(raw_url: &str, profile: &str) -> UrlGuardResult {
        if raw_url.contains('\0') {
            return UrlGuardResult {
                allowed: false,
                normalized_url: None,
                reason: Some("Blocked NUL byte in URL".into()),
                owasp_id: Some("ASI05".into()),
                extra: serde_json::Map::new(),
            };
        }
        let u = cstr(raw_url);
        let p = cstr(profile);
        let raw = unsafe { take_string(kestrel_url_validate(u.as_ptr(), p.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or_else(|_| deny_fallback())
    }

    pub fn validate_url_with_options(
        raw_url: &str,
        profile: &str,
        allow_private_network: bool,
    ) -> UrlGuardResult {
        if raw_url.contains('\0') {
            return UrlGuardResult {
                allowed: false,
                normalized_url: None,
                reason: Some("Blocked NUL byte in URL".into()),
                owasp_id: Some("ASI05".into()),
                extra: serde_json::Map::new(),
            };
        }
        let u = cstr(raw_url);
        let p = cstr(profile);
        let raw = unsafe {
            take_string(kestrel_url_validate_ex(
                u.as_ptr(),
                p.as_ptr(),
                allow_private_network,
            ))
        };
        serde_json::from_str(&raw).unwrap_or_else(|_| deny_fallback())
    }
}

pub mod camel {
    use super::*;

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct CamelEvalRequest {
        pub session_id: String,
        pub profile: String,
        pub action: String,
        pub target_url: String,
        pub payload: String,
        pub source_origins: Vec<String>,
        pub source_sensitivity: String,
        pub prompt_text: String,
        pub step_count: usize,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct CamelEvalDecision {
        #[serde(default)]
        pub allowed: bool,
        #[serde(default)]
        pub requires_hitl: bool,
        #[serde(default)]
        pub verdict: String,
        #[serde(default)]
        pub reason: String,
        #[serde(default)]
        pub owasp_id: Option<String>,
        #[serde(default)]
        pub hitl_sheet: Option<Value>,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct QuarantineExtractResult {
        #[serde(default)]
        pub stripped_injection_count: usize,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct QuarantineMarkdownResult {
        #[serde(default)]
        pub markdown: String,
        #[serde(default)]
        pub stripped_injections: usize,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct ScanResult {
        #[serde(default)]
        pub clean: bool,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct BreakerState {
        #[serde(default)]
        pub tripped: bool,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct AuditVerifyResult {
        #[serde(default)]
        pub valid: bool,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    pub fn evaluate_action(req: &CamelEvalRequest) -> CamelEvalDecision {
        let req_json = serde_json::to_string(req).unwrap_or_else(|_| "{}".into());
        let c_req = cstr(&req_json);
        let raw = unsafe { take_string(kestrel_camel_evaluate(c_req.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or(CamelEvalDecision {
            allowed: false,
            requires_hitl: false,
            verdict: "deny".into(),
            reason: "CaMeL FFI returned invalid JSON".into(),
            owasp_id: Some("ASI03".into()),
            hitl_sheet: None,
            extra: serde_json::Map::new(),
        })
    }

    pub fn quarantine_extract(
        raw_dom_text: &str,
        allowed_keys: &[String],
        source_origin: &str,
    ) -> QuarantineExtractResult {
        let keys_json = serde_json::to_string(allowed_keys).unwrap_or_else(|_| "[]".into());
        let cd = cstr(raw_dom_text);
        let ck = cstr(&keys_json);
        let co = cstr(source_origin);
        let raw = unsafe {
            take_string(kestrel_camel_quarantine_extract(
                cd.as_ptr(),
                ck.as_ptr(),
                co.as_ptr(),
            ))
        };
        serde_json::from_str(&raw).unwrap_or(QuarantineExtractResult {
            stripped_injection_count: 0,
            extra: serde_json::Map::new(),
        })
    }

    pub fn quarantine_markdown(markdown: &str, source_origin: &str) -> QuarantineMarkdownResult {
        let cm = cstr(markdown);
        let co = cstr(source_origin);
        let raw = unsafe { take_string(kestrel_camel_quarantine_markdown(cm.as_ptr(), co.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or(QuarantineMarkdownResult {
            markdown: String::new(),
            stripped_injections: 0,
            extra: serde_json::Map::new(),
        })
    }

    pub fn scan_text(text: &str, source_origin: &str) -> ScanResult {
        let ct = cstr(text);
        let co = cstr(source_origin);
        let raw = unsafe { take_string(kestrel_camel_scan_text(ct.as_ptr(), co.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or(ScanResult {
            clean: false,
            extra: serde_json::Map::new(),
        })
    }

    pub fn audit_append(
        session_id: &str,
        actor: &str,
        action: &str,
        target: &str,
        status: &str,
        detail: &str,
    ) -> Value {
        let c_sid = cstr(session_id);
        let c_act = cstr(actor);
        let c_op = cstr(action);
        let c_tgt = cstr(target);
        let c_st = cstr(status);
        let c_det = cstr(detail);
        let raw = unsafe {
            take_string(kestrel_audit_log_append(
                c_sid.as_ptr(),
                c_act.as_ptr(),
                c_op.as_ptr(),
                c_tgt.as_ptr(),
                c_st.as_ptr(),
                c_det.as_ptr(),
            ))
        };
        parse_value(raw, json!({}))
    }

    pub fn audit_read(limit: usize) -> Value {
        let raw = unsafe { take_string(kestrel_audit_log_read(limit as u32)) };
        parse_value(raw, json!([]))
    }

    pub fn audit_verify() -> AuditVerifyResult {
        let raw = unsafe { take_string(kestrel_audit_log_verify()) };
        serde_json::from_str(&raw).unwrap_or(AuditVerifyResult {
            valid: false,
            extra: serde_json::Map::new(),
        })
    }

    pub fn record_agent_failure(session_id: &str, signature: &str) -> BreakerState {
        let cs = cstr(session_id);
        let cg = cstr(signature);
        let raw = unsafe { take_string(kestrel_breaker_record_failure(cs.as_ptr(), cg.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or(BreakerState {
            tripped: true,
            extra: serde_json::Map::new(),
        })
    }

    pub fn reset_agent_breaker(session_id: &str) {
        let cs = cstr(session_id);
        unsafe { kestrel_breaker_reset(cs.as_ptr()) };
    }
}

pub mod camel_pipeline {
    use super::*;

    pub fn execute_pipeline(
        session_id: &str,
        goal: &str,
        target_url: &str,
        dom_text: &str,
        keys: &[String],
        profile: &str,
    ) -> Value {
        let keys_json = serde_json::to_string(keys).unwrap_or_else(|_| "[]".into());
        let c_sid = cstr(session_id);
        let c_g = cstr(goal);
        let c_u = cstr(target_url);
        let c_d = cstr(dom_text);
        let c_k = cstr(&keys_json);
        let c_p = cstr(profile);
        let raw = unsafe {
            take_string(kestrel_camel_run_pipeline(
                c_sid.as_ptr(),
                c_g.as_ptr(),
                c_u.as_ptr(),
                c_d.as_ptr(),
                c_k.as_ptr(),
                c_p.as_ptr(),
            ))
        };
        parse_value(raw, json!({}))
    }
}

pub mod router {
    use super::*;

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct AxElement {
        #[serde(default)]
        pub role: String,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct AxTreeSnapshot {
        #[serde(default)]
        pub url: String,
        #[serde(default)]
        pub elements: Vec<AxElement>,
        #[serde(default)]
        pub ax_text: String,
        #[serde(default)]
        pub token_estimate: usize,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct RouteDecision {
        #[serde(default)]
        pub needs_visual_fallback: bool,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    pub fn html_to_markdown(html: &str, max_chars: usize) -> String {
        let ch = cstr(html);
        unsafe { take_string(kestrel_html_to_markdown(ch.as_ptr(), max_chars as u32)) }
    }

    pub fn html_to_axtree(html: &str, page_url: &str, max_elements: usize) -> AxTreeSnapshot {
        let ch = cstr(html);
        let cu = cstr(page_url);
        let raw = unsafe {
            take_string(kestrel_html_to_axtree(
                ch.as_ptr(),
                cu.as_ptr(),
                max_elements as u32,
            ))
        };
        serde_json::from_str(&raw).unwrap_or(AxTreeSnapshot {
            url: page_url.to_string(),
            elements: Vec::new(),
            ax_text: String::new(),
            token_estimate: 0,
            extra: serde_json::Map::new(),
        })
    }

    pub fn classify_route(
        url: &str,
        http_status: u32,
        html_or_text: &str,
        requires_auth: bool,
        has_overlay: bool,
    ) -> RouteDecision {
        let cu = cstr(url);
        let ch = cstr(html_or_text);
        let raw = unsafe {
            take_string(kestrel_router_classify(
                cu.as_ptr(),
                http_status,
                ch.as_ptr(),
                requires_auth,
                has_overlay,
            ))
        };
        serde_json::from_str(&raw).unwrap_or(RouteDecision {
            needs_visual_fallback: true,
            extra: serde_json::Map::new(),
        })
    }
}

pub mod extension_audit {
    use super::*;

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct ExtensionAuditResult {
        #[serde(default)]
        pub compatible: bool,
        #[serde(default)]
        pub unsupported_apis: Vec<String>,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    pub fn audit_manifest(manifest_json: &str) -> ExtensionAuditResult {
        let cm = cstr(manifest_json);
        let raw = unsafe { take_string(kestrel_extension_audit_manifest(cm.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or(ExtensionAuditResult {
            compatible: false,
            unsupported_apis: vec!["Invalid JSON".into()],
            extra: serde_json::Map::new(),
        })
    }
}

pub mod filters {
    use super::*;

    pub fn list_status() -> Vec<Value> {
        let raw = unsafe { take_string(kestrel_filters_status()) };
        serde_json::from_str(&raw).unwrap_or_default()
    }

    pub fn update_filter_lists() -> Value {
        let raw = unsafe { take_string(kestrel_filters_update()) };
        parse_value(raw, json!({}))
    }
}

pub mod worker_pool {
    use super::*;

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct PoolSummary {
        #[serde(default)]
        pub total_tasks: usize,
        #[serde(default)]
        pub zero_paint_ok: usize,
        #[serde(default)]
        pub visual_fallbacks: usize,
        #[serde(default)]
        pub blocked_count: usize,
        #[serde(flatten)]
        pub extra: serde_json::Map<String, Value>,
    }

    pub fn run_batch(urls: Vec<String>, max_workers: usize, profile: &str) -> PoolSummary {
        let uj = serde_json::to_string(&urls).unwrap_or_else(|_| "[]".into());
        let cu = cstr(&uj);
        let cp = cstr(profile);
        let raw = unsafe { take_string(kestrel_pool_run(cu.as_ptr(), max_workers as u32, cp.as_ptr())) };
        serde_json::from_str(&raw).unwrap_or(PoolSummary {
            total_tasks: 0,
            zero_paint_ok: 0,
            visual_fallbacks: 0,
            blocked_count: 0,
            extra: serde_json::Map::new(),
        })
    }
}

pub mod importer {
    use super::*;

    pub fn detect_browsers() -> Value {
        let raw = unsafe { take_string(kestrel_importer_detect()) };
        parse_value(raw, json!([]))
    }

    pub fn run_import(browser_id: &str) -> Value {
        let cb = cstr(browser_id);
        let raw = unsafe { take_string(kestrel_importer_run(cb.as_ptr())) };
        parse_value(raw, json!({}))
    }
}

pub mod vault {
    use super::*;

    pub type VaultEnvelope = Value;

    pub fn encrypt_vault(plaintext: &str, passphrase: &str) -> Result<Value, String> {
        let cpt = cstr(plaintext);
        let cpass = cstr(passphrase);
        let raw = unsafe { take_string(kestrel_vault_encrypt(cpt.as_ptr(), cpass.as_ptr())) };
        let val = parse_value(raw, json!({ "error": "invalid vault FFI response" }));
        if let Some(err) = val.get("error").and_then(Value::as_str) {
            Err(err.to_string())
        } else {
            Ok(val)
        }
    }

    pub fn decrypt_vault(envelope: &VaultEnvelope, passphrase: &str) -> Result<String, String> {
        let env_json = serde_json::to_string(envelope).map_err(|e| e.to_string())?;
        let ce = cstr(&env_json);
        let cpass = cstr(passphrase);
        let raw = unsafe { take_string(kestrel_vault_decrypt(ce.as_ptr(), cpass.as_ptr())) };
        let val = parse_value(raw, json!({ "ok": false, "error": "invalid vault FFI response" }));
        if val.get("ok").and_then(Value::as_bool) == Some(true) {
            Ok(val
                .get("plaintext")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string())
        } else {
            Err(val
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("decrypt failed")
                .to_string())
        }
    }
}

pub mod http_client {
    use super::*;

    pub struct HttpFetchOptions {
        pub profile: String,
        pub allow_private_network: bool,
        pub max_time_secs: u32,
    }

    impl HttpFetchOptions {
        pub fn zero_paint(profile: &str) -> Self {
            Self {
                profile: profile.to_string(),
                allow_private_network: false,
                max_time_secs: 15,
            }
        }
    }

    pub fn fetch_checked(url: &str, opts: &HttpFetchOptions) -> Result<(u16, String, String), String> {
        if url.contains('\0') || opts.profile.contains('\0') {
            return Err("Blocked NUL byte in fetch request".to_string());
        }
        let cu = cstr(url);
        let cp = cstr(&opts.profile);
        let raw = unsafe {
            take_string(kestrel_http_fetch(
                cu.as_ptr(),
                cp.as_ptr(),
                opts.allow_private_network,
                opts.max_time_secs,
            ))
        };
        let val = parse_value(raw, json!({ "ok": false, "error": "invalid http_fetch FFI response" }));
        if val.get("ok").and_then(Value::as_bool) == Some(true) {
            let status = val.get("status").and_then(Value::as_u64).unwrap_or(0) as u16;
            let final_url = val
                .get("final_url")
                .and_then(Value::as_str)
                .unwrap_or(url)
                .to_string();
            let body = val
                .get("body")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string();
            Ok((status, final_url, body))
        } else {
            Err(val
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("fetch failed")
                .to_string())
        }
    }
}
