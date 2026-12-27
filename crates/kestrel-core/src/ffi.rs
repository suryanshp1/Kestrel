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

fn ffi_guard_u32<F>(f: F, fallback: u32) -> u32
where
    F: FnOnce() -> u32 + std::panic::UnwindSafe,
{
    std::panic::catch_unwind(f).unwrap_or(fallback)
}

fn ffi_guard_void<F>(f: F)
where
    F: FnOnce() + std::panic::UnwindSafe,
{
    let _ = std::panic::catch_unwind(f);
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
    ffi_guard_string(|| {
        let slots = shield::get_content_rule_slots();
        serde_json::to_string(&slots).unwrap_or_else(|_| "[\"[]\"]".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_shield_slot_count() -> u32 {
    ffi_guard_u32(|| shield::get_slot_count() as u32, 0)
}

#[no_mangle]
pub extern "C" fn kestrel_shield_content_rule_slot(index: u32) -> *mut c_char {
    ffi_guard_string(move || shield::get_content_rule_slot(index as usize).unwrap_or_else(|| "[]".to_string()))
}

#[no_mangle]
pub extern "C" fn kestrel_shield_release_slots() {
    ffi_guard_void(shield::release_content_rule_slots);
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
    let u = from_c_str(page_url);
    ffi_guard_string(move || {
        let res = shield::get_cosmetic_resources(&u);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_shield_stats() -> *mut c_char {
    ffi_guard_string(|| {
        let stats = shield::get_stats();
        serde_json::to_string(&stats).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_url_validate(
    raw_url: *const c_char,
    policy_profile: *const c_char,
) -> *mut c_char {
    let u = from_c_str(raw_url);
    let p = from_c_str(policy_profile);
    ffi_guard_string(move || {
        let res = url_guard::validate_url(&u, &p);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_url_validate_ex(
    raw_url: *const c_char,
    policy_profile: *const c_char,
    allow_private_network: bool,
) -> *mut c_char {
    let u = from_c_str(raw_url);
    let p = from_c_str(policy_profile);
    ffi_guard_string(move || {
        let res = url_guard::validate_url_with_options(&u, &p, allow_private_network);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_html_to_markdown(
    html: *const c_char,
    max_chars: u32,
) -> *mut c_char {
    let h = from_c_str(html);
    ffi_guard_string(move || router::html_to_markdown(&h, max_chars as usize))
}

#[no_mangle]
pub extern "C" fn kestrel_http_fetch(
    url: *const c_char,
    policy_profile: *const c_char,
    allow_private_network: bool,
    max_time_secs: u32,
) -> *mut c_char {
    let u = from_c_str(url);
    let p = from_c_str(policy_profile);
    ffi_guard_string(move || {
        let mut opts = crate::http_client::HttpFetchOptions::zero_paint(&p);
        opts.allow_private_network = allow_private_network;
        opts.max_time_secs = max_time_secs;
        match crate::http_client::fetch_checked(&u, &opts) {
            Ok((status, final_url, body)) => serde_json::json!({
                "ok": true,
                "status": status,
                "final_url": final_url,
                "body": body,
            })
            .to_string(),
            Err(err) => serde_json::json!({
                "ok": false,
                "error": err,
            })
            .to_string(),
        }
    })
}

#[no_mangle]
pub extern "C" fn kestrel_shield_bench(iterations: u32) -> *mut c_char {
    ffi_guard_string(move || {
        let sample_urls = [
            "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js",
            "https://doubleclick.net/pixel.gif",
            "https://cdn.jsdelivr.net/npm/app.js",
            "https://github.com/rust-lang/rust",
            "https://analytics.tiktok.com/i18n/pixel/events.js",
        ];
        let iters = iterations.max(1) as usize;
        let t0 = std::time::Instant::now();
        let mut blocked = 0usize;
        for i in 0..iters {
            if shield::check_url(
                sample_urls[i % sample_urls.len()],
                "https://news.example.com",
                "script",
            )
            .blocked
            {
                blocked += 1;
            }
        }
        let elapsed_us = t0.elapsed().as_secs_f64() * 1_000_000.0;
        let avg_us = elapsed_us / iters as f64;
        serde_json::json!({
            "benchmark": "adblock-rust lookup microbenchmark",
            "iterations": iters,
            "blocked_count": blocked,
            "total_ms": elapsed_us / 1000.0,
            "avg_us_per_lookup": avg_us,
            "sla_target_us": 15.0,
            "sla_pass": avg_us < 15.0
        })
        .to_string()
    })
}

#[no_mangle]
pub extern "C" fn kestrel_url_clean_tracking(raw_url: *const c_char) -> *mut c_char {
    let u = from_c_str(raw_url);
    ffi_guard_string(move || url_guard::clean_tracking_url(&u))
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
    if allowlist_json.is_null() {
        return to_c_string(json!({ "ok": false, "error": "allowlist_json must not be null" }).to_string());
    }
    let allow_raw = from_c_str(allowlist_json);
    let prof = from_c_str(profile);
    ffi_json_call(move || {
        let allowlist: Vec<String> = serde_json::from_str(&allow_raw)
            .map_err(|e| format!("invalid allowlist_json: {}", e))?;
        proxy::try_start_proxy(allowlist, &prof)
    })
}

#[no_mangle]
pub extern "C" fn kestrel_proxy_stop() -> *mut c_char {
    ffi_guard_string(|| {
        let stopped = proxy::stop_proxy();
        json!({ "stopped": stopped }).to_string()
    })
}

#[no_mangle]
pub extern "C" fn kestrel_proxy_configure(
    allowlist_json: *const c_char,
    profile: *const c_char,
) -> *mut c_char {
    if allowlist_json.is_null() {
        return to_c_string(json!({ "ok": false, "error": "allowlist_json must not be null" }).to_string());
    }
    let allow_raw = from_c_str(allowlist_json);
    let prof = from_c_str(profile);
    ffi_json_call(move || {
        let allowlist: Vec<String> = serde_json::from_str(&allow_raw)
            .map_err(|e| format!("invalid allowlist_json: {}", e))?;
        proxy::configure_proxy(allowlist, &prof);
        Ok(serde_json::to_value(proxy::proxy_stats()).unwrap_or_else(|_| json!({})))
    })
}

#[no_mangle]
pub extern "C" fn kestrel_proxy_stats() -> *mut c_char {
    ffi_guard_string(|| serde_json::to_string(&proxy::proxy_stats()).unwrap_or_else(|_| "{}".into()))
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
    let raw = from_c_str(raw_dom_text);
    let keys_raw = from_c_str(allowed_keys_json);
    let origin = from_c_str(source_origin);
    ffi_guard_string(move || {
        let keys: Vec<String> = serde_json::from_str(&keys_raw).unwrap_or_default();
        let res = camel::quarantine_extract(&raw, &keys, &origin);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_camel_scan_text(
    text: *const c_char,
    source_origin: *const c_char,
) -> *mut c_char {
    let t = from_c_str(text);
    let origin = from_c_str(source_origin);
    ffi_guard_string(move || {
        let res = camel::scan_text(&t, &origin);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_camel_quarantine_markdown(
    markdown: *const c_char,
    source_origin: *const c_char,
) -> *mut c_char {
    let md = from_c_str(markdown);
    let origin = from_c_str(source_origin);
    ffi_guard_string(move || {
        let res = camel::quarantine_markdown(&md, &origin);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_audit_log_path() -> *mut c_char {
    ffi_guard_string(|| camel::audit_log_path().to_string_lossy().into_owned())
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
    let sid = from_c_str(session_id);
    let act = from_c_str(actor);
    let acn = from_c_str(action);
    let tgt = from_c_str(target);
    let st = from_c_str(status);
    let det = from_c_str(detail);
    ffi_guard_string(move || {
        let e = camel::audit_append(&sid, &act, &acn, &tgt, &st, &det);
        serde_json::to_string(&e).unwrap_or_else(|_| "{}".into())
    })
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
    ffi_guard_string(|| {
        let verify = camel::audit_verify();
        serde_json::to_string(&verify).unwrap_or_else(|_| "{}".into())
    })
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
    let h = from_c_str(html);
    let u = from_c_str(page_url);
    ffi_guard_string(move || {
        let res = router::html_to_axtree(&h, &u, max_elements as usize);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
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
    let raw = from_c_str(manifest_json);
    ffi_guard_string(move || {
        let res = extension_audit::audit_manifest(&raw);
        serde_json::to_string(&res).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_filters_status() -> *mut c_char {
    ffi_guard_string(|| serde_json::to_string(&filters::list_status()).unwrap_or_else(|_| "[]".into()))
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
    let r = from_c_str(rule);
    ffi_guard_string(move || match filters::append_custom_rule(&r) {
        Ok(summary) => serde_json::to_string(&summary).unwrap_or_else(|_| "{}".into()),
        Err(e) => json!({ "error": e }).to_string(),
    })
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
    let sid = from_c_str(session_id);
    let sig = from_c_str(signature);
    ffi_guard_string(move || {
        let st = camel::record_agent_failure(&sid, &sig);
        serde_json::to_string(&st).unwrap_or_else(|_| "{}".into())
    })
}

#[no_mangle]
pub extern "C" fn kestrel_breaker_reset(session_id: *const c_char) {
    let sid = from_c_str(session_id);
    ffi_guard_void(move || camel::reset_agent_breaker(&sid));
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_guards_trap_panics_cleanly() {
        let ptr = ffi_guard_string(|| panic!("boom"));
        assert!(!ptr.is_null());
        let txt = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        unsafe { kestrel_free_string(ptr) };
        assert!(txt.contains("internal_rust_panic"), "unexpected FFI payload: {}", txt);

        assert_eq!(ffi_guard_u32(|| panic!("boom u32"), 42), 42);
        ffi_guard_void(|| panic!("boom void"));
    }

    #[test]
    fn proxy_ffi_rejects_null_and_malformed_allowlist() {
        let prof = CString::new("agent_readonly").unwrap();
        let bad = CString::new("not-json").unwrap();

        let p1 = kestrel_proxy_start(std::ptr::null(), prof.as_ptr());
        let s1 = unsafe { CStr::from_ptr(p1).to_string_lossy().into_owned() };
        unsafe { kestrel_free_string(p1) };
        assert!(s1.contains("error"), "expected error on null allowlist, got: {}", s1);

        let p2 = kestrel_proxy_start(bad.as_ptr(), prof.as_ptr());
        let s2 = unsafe { CStr::from_ptr(p2).to_string_lossy().into_owned() };
        unsafe { kestrel_free_string(p2) };
        assert!(s2.contains("invalid allowlist_json"), "expected JSON error, got: {}", s2);

        let p3 = kestrel_proxy_configure(bad.as_ptr(), prof.as_ptr());
        let s3 = unsafe { CStr::from_ptr(p3).to_string_lossy().into_owned() };
        unsafe { kestrel_free_string(p3) };
        assert!(s3.contains("invalid allowlist_json"), "expected JSON error, got: {}", s3);
    }
}
