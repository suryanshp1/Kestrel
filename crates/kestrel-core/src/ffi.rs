use crate::{camel, camel_pipeline, extension_audit, filters, importer, proxy, router, shield, url_guard, vault, worker_pool};
use serde_json::json;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s).unwrap_or_else(|_| CString::new("{}").unwrap()).into_raw()
}

fn from_c_str(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() }
}

/// Frees a NUL-terminated C string previously returned by a `kestrel_*` function.
///
/// # Safety
/// `ptr` must either be null or have been returned by `kestrel_*` via `CString::into_raw`
/// and must not be freed more than once.
#[no_mangle]
pub unsafe extern "C" fn kestrel_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[no_mangle]
pub extern "C" fn kestrel_version_json() -> *mut c_char {
    to_c_string(
        json!({
            "name": "Kestrel Core",
            "version": env!("CARGO_PKG_VERSION"),
            "adblock_backend": "brave/adblock-rust 0.13",
            "security": "CaMeL Dual-LLM + OWASP ASI01-ASI10",
            "telemetry_bytes": 0
        })
        .to_string(),
    )
}

fn ffi_guard_string<F>(f: F) -> *mut c_char
where
    F: FnOnce() -> String + std::panic::UnwindSafe,
{
    match std::panic::catch_unwind(f) {
        Ok(s) => to_c_string(s),
        Err(_) => to_c_string(json!({ "ok": false, "error": "internal_rust_panic" }).to_string()),
    }
}

#[no_mangle]
pub extern "C" fn kestrel_shield_init(rules_text: *const c_char, use_defaults: bool) -> *mut c_char {
    let rules = from_c_str(rules_text);
    ffi_guard_string(move || {
        let summary = shield::init_shield(&rules, use_defaults);
        serde_json::to_string(&summary).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_shield_content_rule_slots() -> *mut c_char {
    let slots = shield::get_content_rule_slots();
    to_c_string(serde_json::to_string(&slots).unwrap_or_else(|_| "[\"[]\"]".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_shield_slot_count() -> u32 {
    shield::get_slot_count() as u32
}

#[no_mangle]
pub extern "C" fn kestrel_shield_content_rule_slot(index: u32) -> *mut c_char {
    let slot = shield::get_content_rule_slot(index as usize).unwrap_or_else(|| "[]".to_string());
    to_c_string(slot)
}

#[no_mangle]
pub extern "C" fn kestrel_shield_release_slots() {
    shield::release_content_rule_slots();
}

#[no_mangle]
pub extern "C" fn kestrel_shield_check_url(
    url: *const c_char,
    source_url: *const c_char,
    request_type: *const c_char,
) -> *mut c_char {
    let u = from_c_str(url);
    let s = from_c_str(source_url);
    let t = from_c_str(request_type);
    ffi_guard_string(move || {
        let res = shield::check_url(&u, &s, &t);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_shield_cosmetic_resources(page_url: *const c_char) -> *mut c_char {
    let res = shield::get_cosmetic_resources(&from_c_str(page_url));
    to_c_string(serde_json::to_string(&res).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_shield_stats() -> *mut c_char {
    let stats = shield::get_stats();
    to_c_string(serde_json::to_string(&stats).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_url_validate(
    raw_url: *const c_char,
    policy_profile: *const c_char,
) -> *mut c_char {
    let res = url_guard::validate_url(&from_c_str(raw_url), &from_c_str(policy_profile));
    to_c_string(serde_json::to_string(&res).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_url_clean_tracking(raw_url: *const c_char) -> *mut c_char {
    to_c_string(url_guard::clean_tracking_url(&from_c_str(raw_url)))
}

fn ffi_json_call<F, T>(f: F) -> *mut c_char
where
    F: FnOnce() -> Result<T, String> + std::panic::UnwindSafe,
    T: serde::Serialize,
{
    match std::panic::catch_unwind(f) {
        Ok(Ok(val)) => to_c_string(serde_json::to_string(&val).unwrap_or_else(|_| "{}".into())),
        Ok(Err(err)) => to_c_string(json!({ "ok": false, "error": err }).to_string()),
        Err(_) => to_c_string(json!({ "ok": false, "error": "internal_rust_panic" }).to_string()),
    }
}

#[no_mangle]
pub extern "C" fn kestrel_proxy_start(
    allowlist_json: *const c_char,
    profile: *const c_char,
) -> *mut c_char {
    let allow_raw = from_c_str(allowlist_json);
    let prof = from_c_str(profile);
    ffi_json_call(move || {
        let allowlist: Vec<String> = serde_json::from_str(&allow_raw).unwrap_or_default();
        proxy::try_start_proxy(allowlist, &prof)
    })
}

#[no_mangle]
pub extern "C" fn kestrel_proxy_stop() -> *mut c_char {
    let stopped = proxy::stop_proxy();
    to_c_string(json!({ "stopped": stopped }).to_string())
}

#[no_mangle]
pub extern "C" fn kestrel_proxy_configure(
    allowlist_json: *const c_char,
    profile: *const c_char,
) -> *mut c_char {
    let allowlist: Vec<String> = serde_json::from_str(&from_c_str(allowlist_json)).unwrap_or_default();
    proxy::configure_proxy(allowlist, &from_c_str(profile));
    to_c_string(serde_json::to_string(&proxy::proxy_stats()).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_proxy_stats() -> *mut c_char {
    to_c_string(serde_json::to_string(&proxy::proxy_stats()).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_camel_evaluate(request_json: *const c_char) -> *mut c_char {
    let raw = from_c_str(request_json);
    ffi_guard_string(move || {
        let parsed: camel::CamelEvalRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return json!({
                    "allowed": false,
                    "requires_hitl": false,
                    "verdict": "deny",
                    "reason": format!("Invalid CaMeL request JSON: {}", e),
                    "owasp_id": "ASI02",
                    "taint_detected": false
                })
                .to_string();
            }
        };
        let decision = camel::evaluate_action(&parsed);
        serde_json::to_string(&decision).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_camel_quarantine_extract(
    raw_dom_text: *const c_char,
    allowed_keys_json: *const c_char,
    source_origin: *const c_char,
) -> *mut c_char {
    let keys: Vec<String> = serde_json::from_str(&from_c_str(allowed_keys_json)).unwrap_or_default();
    let res = camel::quarantine_extract(&from_c_str(raw_dom_text), &keys, &from_c_str(source_origin));
    to_c_string(serde_json::to_string(&res).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_camel_scan_text(
    text: *const c_char,
    source_origin: *const c_char,
) -> *mut c_char {
    let res = camel::scan_text(&from_c_str(text), &from_c_str(source_origin));
    to_c_string(serde_json::to_string(&res).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_audit_log_path() -> *mut c_char {
    to_c_string(camel::audit_log_path().to_string_lossy().into_owned())
}

#[no_mangle]
pub extern "C" fn kestrel_audit_log_append(
    session_id: *const c_char,
    actor: *const c_char,
    action: *const c_char,
    target: *const c_char,
    status: *const c_char,
    detail: *const c_char,
) -> *mut c_char {
    let e = camel::audit_append(
        &from_c_str(session_id),
        &from_c_str(actor),
        &from_c_str(action),
        &from_c_str(target),
        &from_c_str(status),
        &from_c_str(detail),
    );
    to_c_string(serde_json::to_string(&e).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_audit_log_read(limit: u32) -> *mut c_char {
    ffi_guard_string(move || {
        let entries = camel::audit_read(limit as usize);
        let verify = camel::audit_verify();
        json!({
            "verify": verify,
            "entries": entries
        })
        .to_string()
    })
}

#[no_mangle]
pub extern "C" fn kestrel_audit_log_verify() -> *mut c_char {
    let verify = camel::audit_verify();
    to_c_string(serde_json::to_string(&verify).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_audit_log_prune(max_age_days: u32, max_bytes: u64) -> *mut c_char {
    ffi_guard_string(move || {
        let res = camel::audit_prune(max_age_days, max_bytes);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_audit_log_clear() -> *mut c_char {
    ffi_guard_string(|| {
        let res = camel::audit_clear();
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_storage_stats() -> *mut c_char {
    ffi_guard_string(|| {
        json!({
            "audit_bytes": camel::audit_file_bytes(),
            "filter_cache_bytes": filters::downloaded_cache_bytes(),
            "custom_rules_bytes": filters::custom_rules_bytes(),
            "audit_path": camel::audit_log_path().to_string_lossy()
        })
        .to_string()
    })
}

#[no_mangle]
pub extern "C" fn kestrel_router_classify(
    url: *const c_char,
    http_status: u32,
    html_or_text: *const c_char,
    requires_auth: bool,
    has_overlay: bool,
) -> *mut c_char {
    let u = from_c_str(url);
    let h = from_c_str(html_or_text);
    ffi_guard_string(move || {
        let res = router::classify_route(&u, http_status, &h, requires_auth, has_overlay);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_html_to_axtree(
    html: *const c_char,
    page_url: *const c_char,
    max_elements: u32,
) -> *mut c_char {
    let res = router::html_to_axtree(&from_c_str(html), &from_c_str(page_url), max_elements as usize);
    to_c_string(serde_json::to_string(&res).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_importer_detect() -> *mut c_char {
    ffi_guard_string(|| {
        let res = importer::detect_browsers();
        serde_json::to_string(&res).unwrap_or_else(|_| "[]".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_importer_run(browser_id: *const c_char) -> *mut c_char {
    let bid = from_c_str(browser_id);
    ffi_guard_string(move || {
        let res = importer::run_import(&bid);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_extension_audit_manifest(manifest_json: *const c_char) -> *mut c_char {
    let res = extension_audit::audit_manifest(&from_c_str(manifest_json));
    to_c_string(serde_json::to_string(&res).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_filters_status() -> *mut c_char {
    to_c_string(serde_json::to_string(&filters::list_status()).unwrap_or_else(|_| "[]".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_filters_update() -> *mut c_char {
    ffi_guard_string(|| {
        let res = filters::update_filter_lists();
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_filters_append_custom(rule: *const c_char) -> *mut c_char {
    match filters::append_custom_rule(&from_c_str(rule)) {
        Ok(summary) => to_c_string(serde_json::to_string(&summary).unwrap_or_else(|_| "{}".into())),
        Err(e) => to_c_string(json!({ "error": e }).to_string()),
    }
}

#[no_mangle]
pub extern "C" fn kestrel_filters_clear_downloaded() -> *mut c_char {
    ffi_guard_string(|| {
        let res = filters::clear_downloaded_lists();
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_pool_run(
    urls_json: *const c_char,
    max_workers: u32,
    profile: *const c_char,
) -> *mut c_char {
    let urls_raw = from_c_str(urls_json);
    let prof = from_c_str(profile);
    ffi_guard_string(move || {
        let urls: Vec<String> = serde_json::from_str(&urls_raw).unwrap_or_default();
        let res = worker_pool::run_batch(urls, max_workers as usize, &prof);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_vault_encrypt(
    plaintext_json: *const c_char,
    passphrase: *const c_char,
) -> *mut c_char {
    let pt = from_c_str(plaintext_json);
    let pass = from_c_str(passphrase);
    ffi_guard_string(move || match vault::encrypt_vault(&pt, &pass) {
        Ok(env) => serde_json::to_string(&env).unwrap_or_else(|_| "{}".into()),
        Err(e) => json!({ "error": e }).to_string(),
    })
}

#[no_mangle]
pub extern "C" fn kestrel_vault_decrypt(
    envelope_json: *const c_char,
    passphrase: *const c_char,
) -> *mut c_char {
    let env_raw = from_c_str(envelope_json);
    let pass = from_c_str(passphrase);
    ffi_guard_string(move || {
        let parsed: Result<vault::VaultEnvelope, _> = serde_json::from_str(&env_raw);
        match parsed {
            Ok(env) => match vault::decrypt_vault(&env, &pass) {
                Ok(pt) => json!({ "ok": true, "plaintext": pt }).to_string(),
                Err(e) => json!({ "ok": false, "error": e }).to_string(),
            },
            Err(e) => json!({ "ok": false, "error": e.to_string() }).to_string(),
        }
    })
}

#[no_mangle]
pub extern "C" fn kestrel_breaker_record_failure(
    session_id: *const c_char,
    signature: *const c_char,
) -> *mut c_char {
    let st = camel::record_agent_failure(&from_c_str(session_id), &from_c_str(signature));
    to_c_string(serde_json::to_string(&st).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn kestrel_breaker_reset(session_id: *const c_char) {
    camel::reset_agent_breaker(&from_c_str(session_id));
}

#[no_mangle]
pub extern "C" fn kestrel_camel_run_pipeline(
    session_id: *const c_char,
    goal: *const c_char,
    target_url: *const c_char,
    dom_text: *const c_char,
    keys_json: *const c_char,
    profile: *const c_char,
) -> *mut c_char {
    let sid = from_c_str(session_id);
    let g = from_c_str(goal);
    let u = from_c_str(target_url);
    let d = from_c_str(dom_text);
    let kr = from_c_str(keys_json);
    let p = from_c_str(profile);
    ffi_guard_string(move || {
        let keys: Vec<String> = serde_json::from_str(&kr).unwrap_or_default();
        let report = camel_pipeline::execute_pipeline(&sid, &g, &u, &d, &keys, &p);
        serde_json::to_string(&report).unwrap_or_else(|_| "{}".into())
    })
}
