use crate::util::{read_or_recover, write_or_recover};
use adblock::engine::Engine;
use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{LazyLock, RwLock};
use std::time::Instant;

pub const MAX_WK_SLOTS: usize = 5;
pub const MAX_RULES_PER_SLOT: usize = 150_000;

/// Built-in high-signal EasyList / EasyPrivacy / Peter Lowe / uBO Annoyance seed rules
/// plus YouTube & anti-adblock cosmetic rules. Users can supply full downloaded EasyList files
/// via kestrel_shield_init() to fill all 5 WKContentRuleList slots (up to 750K rules).
pub const DEFAULT_FILTER_RULES: &str = r#"! Kestrel Default 3-Layer Shield Pack (EasyList/EasyPrivacy/Annoyances Seed)
||doubleclick.net^
||googlesyndication.com^
||googleadservices.com^
||googletagmanager.com^
||google-analytics.com^
||adservice.google.com^
||pagead2.googlesyndication.com^
||ads.pubmatic.com^
||adnxs.com^
||rubiconproject.com^
||openx.net^
||casalemedia.com^
||criteo.com^
||criteo.net^
||outbrain.com^
||taboola.com^
||mgid.com^
||revcontent.com^
||advertising.com^
||adsystem.com^
||amazon-adsystem.com^
||adsrvr.org^
||moatads.com^
||scorecardresearch.com^
||quantserve.com^
||hotjar.com^
||fullstory.com^
||clarity.ms^
||mixpanel.com^
||segment.io^
||segment.com^
||amplitude.com^
||branch.io^
||appsflyer.com^
||adjust.com^
||braze.com^
||intercom.io^
||mouseflow.com^
||luckyorange.com^
||crazyegg.com^
||optimizely.com^
||chartbeat.com^
||newrelic.com^
||bam.nr-data.net^
||bugsnag.com^
||connect.facebook.net^
||pixel.facebook.com^
||analytics.tiktok.com^
||ads-twitter.com^
||ads.linkedin.com^
||px.ads.linkedin.com^
||snap.licdn.com^
||bat.bing.com^
||tr.outbrain.com^
||trc.taboola.com^
||tpc.googlesyndication.com^
||fundingchoicesmessages.google.com^
||consent.cookiebot.com^
||cdn.cookielaw.org^
||geolocation.onetrust.com^
||cmp.quantcast.com^
||admiral.com^
||getadmiral.com^
||blockthrough.com^
||adblockanalytics.com^
||popads.net^
||popcash.net^
||propellerads.com^
||exoclick.com^
||juicyads.com^
||trafficjunky.net^
||adsterra.com^
||zemanta.com^
||teads.tv^
||yieldmo.com^
||triplelift.com^
||indexww.com^
||33across.com^
||sharethrough.com^
||media.net^
||bidswitch.net^
||bluekai.com^
||krxd.net^
||rlcdn.com^
||demdex.net^
||omtrdc.net^
||2o7.net^
||tiqcdn.com^
||tags.tiqcdn.com^
||sentry.io/api/*
||youtube.com/pagead/*
||youtube.com/api/stats/ads*
||youtube.com/ptracking*
||youtube.com/get_midroll_*
||googlevideo.com/videoplayback*&ctier=L*
@@||cdn.jsdelivr.net^
@@||cdnjs.cloudflare.com^
@@||fonts.googleapis.com^
@@||fonts.gstatic.com^
##.ad-banner
##.ad-container
##.ad-slot
##.ad-wrapper
##.advert
##.advertisement
##.adsbox
##.sponsored-content
##.sponsored-post
##.cookie-banner
##.cookie-consent
##.onetrust-pc-dark-filter
###onetrust-banner-sdk
###CybotCookiebotDialog
##[data-testid="ad-slot"]
##[aria-label="Advertisement"]
##[id^="google_ads_iframe"]
##[id^="div-gpt-ad"]
youtube.com##ytd-ad-slot-renderer
youtube.com##ytd-banner-promo-renderer
youtube.com##ytd-in-feed-ad-layout-renderer
youtube.com##.video-ads
youtube.com###player-ads
youtube.com##tp-yt-paper-dialog:has(ytd-enforcement-message-view-model)
"#;

/// Layer-2 isolated WKContentWorld scriptlet payload:
/// YouTube ad skip/mute accelerator, cookie-banner auto-reject, and Admiral/anti-adblock guard.
pub const DEFAULT_SCRIPTLET_JS: &str = r#"(() => {
  'use strict';
  if (window.__kestrelShieldActive) return;
  window.__kestrelShieldActive = true;

  // Safe anti-adblock stubs (zero telemetry, neutralizes common adblock walls).
  try {
    Object.defineProperty(window, 'canRunAds', { get: () => true, configurable: false });
    Object.defineProperty(window, 'isAdBlockActive', { get: () => false, configurable: false });
  } catch (_) {}

  const host = (location.hostname || '').toLowerCase();

  // YouTube pre-roll / mid-roll acceleration & enforcement dismissal.
  if (host === 'youtube.com' || host.endsWith('.youtube.com')) {
    const sweepYouTube = () => {
      try {
        const player = document.querySelector('.html5-video-player');
        const video = document.querySelector('video.html5-main-video');
        if (player && player.classList.contains('ad-showing') && video) {
          video.muted = true;
          if (Number.isFinite(video.duration) && video.duration > 0) {
            video.currentTime = Math.max(0, video.duration - 0.1);
          }
          const skip = document.querySelector(
            '.ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-skip-ad-button'
          );
          if (skip && typeof skip.click === 'function') skip.click();
        }
        document.querySelectorAll('ytd-enforcement-message-view-model, tp-yt-paper-dialog').forEach((el) => {
          if (el.textContent && /ad\s*blocker|allow\s*youtube\s*ads/i.test(el.textContent)) {
            el.remove();
            if (video && video.paused) video.play().catch(() => {});
          }
        });
      } catch (_) {}
    };
    const obs = new MutationObserver(sweepYouTube);
    if (document.documentElement) {
      obs.observe(document.documentElement, { childList: true, subtree: true });
    }
    setInterval(sweepYouTube, 650);
  }

  // Cookie banner auto-reject (clicks explicit reject/necessary-only controls only).
  const rejectPatterns = [
    /^reject all$/i, /^decline all$/i, /^only necessary$/i, /^necessary only$/i,
    /^essential only$/i, /^deny all$/i, /^refuse all$/i, /^continue without accepting$/i
  ];
  const tryRejectCookies = () => {
    try {
      const buttons = document.querySelectorAll('button, [role="button"], a[role="button"]');
      for (const btn of buttons) {
        if (btn.dataset.kestrelChecked) continue;
        const txt = (btn.innerText || btn.getAttribute('aria-label') || '').trim();
        if (txt.length > 0 && txt.length < 36 && rejectPatterns.some((re) => re.test(txt))) {
          btn.dataset.kestrelChecked = '1';
          if (typeof btn.click === 'function') btn.click();
          return;
        }
      }
    } catch (_) {}
  };
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', () => setTimeout(tryRejectCookies, 250), { once: true });
  } else {
    setTimeout(tryRejectCookies, 250);
  }
})();
"#;

pub struct ShieldState {
    pub engine: Engine,
    pub content_rule_slots: Vec<String>,
    pub rules_hash: String,
    pub raw_rule_count: usize,
    pub compiled_rule_count: usize,
    pub skipped_rule_count: usize,
    pub slot_count: usize,
}

static BLOCKED_REQUESTS: AtomicU64 = AtomicU64::new(0);
static TOTAL_CHECKS: AtomicU64 = AtomicU64::new(0);
static TOTAL_CHECK_NANOS: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShieldInitSummary {
    pub raw_rule_count: usize,
    pub compiled_rule_count: usize,
    pub skipped_rule_count: usize,
    pub slot_count: usize,
    pub slot_sizes: Vec<usize>,
    pub rules_hash: String,
    pub compile_ms: u128,
    pub engine_backend: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShieldCheckResult {
    pub blocked: bool,
    pub exception: Option<String>,
    pub filter: Option<String>,
    pub redirect: Option<String>,
    pub latency_us: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CosmeticResources {
    pub css: String,
    pub scriptlet_js: String,
    pub hide_selector_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShieldStats {
    pub raw_rule_count: usize,
    pub compiled_rule_count: usize,
    pub skipped_rule_count: usize,
    pub slot_count: usize,
    pub rules_hash: String,
    pub max_capacity: usize,
    pub blocked_requests: u64,
    pub total_checks: u64,
    pub avg_lookup_us: f64,
    pub backend: String,
}

static SHIELD: LazyLock<RwLock<ShieldState>> = LazyLock::new(|| {
    let (state, _) = build_state("", true);
    RwLock::new(state)
});

fn compute_rules_hash(joined: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"kestrel-shield-v1|");
    hasher.update(joined.as_bytes());
    hex::encode(&hasher.finalize()[..12])
}

#[cfg(not(test))]
fn engine_cache_path(rules_hash: &str) -> Option<std::path::PathBuf> {
    let dir = dirs::home_dir()?
        .join("Library")
        .join("Application Support")
        .join("Kestrel")
        .join("cache");
    let _ = std::fs::create_dir_all(&dir);
    Some(dir.join(format!("adblock-{}.dat", rules_hash)))
}

#[cfg(not(test))]
fn engine_checksum_path(rules_hash: &str) -> Option<std::path::PathBuf> {
    let path = engine_cache_path(rules_hash)?;
    Some(path.with_extension("dat.sha256"))
}

#[cfg(not(test))]
fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    hex::encode(h.finalize())
}

#[cfg(not(test))]
fn try_load_cached_engine(rules_hash: &str) -> Option<Engine> {
    let path = engine_cache_path(rules_hash)?;
    let sum_path = engine_checksum_path(rules_hash)?;
    let expected = std::fs::read_to_string(sum_path).ok()?.trim().to_ascii_lowercase();
    let bytes = std::fs::read(path).ok()?;
    let actual = sha256_hex(&bytes);
    if !crate::util::constant_time_eq(actual.as_bytes(), expected.as_bytes()) {
        return None;
    }
    let mut engine = Engine::new_with_filter_set_no_optimize(FilterSet::new(true));
    if engine.deserialize(&bytes).is_ok() {
        Some(engine)
    } else {
        None
    }
}

#[cfg(not(test))]
fn store_cached_engine(rules_hash: &str, engine: &Engine) {
    if let (Some(path), Some(sum_path)) = (engine_cache_path(rules_hash), engine_checksum_path(rules_hash)) {
        let bytes = engine.serialize();
        let tmp = path.with_extension("dat.tmp");
        let sum_tmp = path.with_extension("dat.sha256.tmp");
        if std::fs::write(&tmp, &bytes).is_ok() && std::fs::rename(&tmp, &path).is_ok() {
            let sum = sha256_hex(&bytes);
            if std::fs::write(&sum_tmp, sum).is_ok() {
                let _ = std::fs::rename(&sum_tmp, &sum_path);
            }
        }
    }
}

fn collect_rule_lines<'a>(extra_rules: &'a str, use_defaults: bool) -> Vec<&'a str> {
    let mut lines: Vec<&'a str> = Vec::new();
    if use_defaults {
        for line in DEFAULT_FILTER_RULES.lines() {
            let t = line.trim();
            if !t.is_empty() && !t.starts_with('!') {
                lines.push(t);
            }
        }
    }
    for line in extra_rules.lines() {
        let t = line.trim();
        if !t.is_empty() && !t.starts_with('!') {
            lines.push(t);
        }
    }
    lines
}

fn build_state(extra_rules: &str, use_defaults: bool) -> (ShieldState, ShieldInitSummary) {
    let lines = collect_rule_lines(extra_rules, use_defaults);
    let joined = lines.join("\n");
    let rules_hash = compute_rules_hash(&joined);
    build_state_from_joined(&joined, rules_hash)
}

fn build_state_from_joined(joined: &str, rules_hash: String) -> (ShieldState, ShieldInitSummary) {
    let t0 = Instant::now();
    let raw_rule_count = joined.lines().filter(|l| !l.is_empty()).count();

    // 1. Load cached FlatBuffers engine when available to skip re-parsing on cold starts.
    #[cfg(not(test))]
    let cached_engine = try_load_cached_engine(&rules_hash);
    #[cfg(test)]
    let cached_engine: Option<Engine> = None;

    let engine = if let Some(eng) = cached_engine {
        eng
    } else {
        let mut engine_set = FilterSet::new(true);
        engine_set.add_filter_list(joined.to_string(), ParseOptions::default());
        let eng = Engine::new_with_filter_set(engine_set);
        #[cfg(not(test))]
        store_cached_engine(&rules_hash, &eng);
        eng
    };

    // 2. Compile to Apple WKContentRuleList JSON packed across up to 5 slots (150k rules each).
    // Note: adblock-rust requires debug=true on FilterSet for into_content_blocking().
    let mut cb_set = FilterSet::new(true);
    cb_set.add_filter_list(joined.to_string(), ParseOptions::default());
    let (cb_rules_json_chunks, compiled_rule_count, skipped_rule_count) = match cb_set.into_content_blocking() {
        Ok((cb_rules, _)) => {
            let total = cb_rules.len();
            let mut slots = Vec::new();
            let mut offset = 0usize;
            while offset < total && slots.len() < MAX_WK_SLOTS {
                let end = (offset + MAX_RULES_PER_SLOT).min(total);
                let slice = &cb_rules[offset..end];
                if let Ok(json) = serde_json::to_string(slice) {
                    slots.push(json);
                }
                offset = end;
            }
            if slots.is_empty() {
                slots.push("[]".to_string());
            }
            let skipped = raw_rule_count.saturating_sub(total);
            (slots, total, skipped)
        }
        Err(_) => (vec!["[]".to_string()], 0, raw_rule_count),
    };

    let slot_sizes: Vec<usize> = cb_rules_json_chunks.iter().map(|s| s.len()).collect();
    let slot_count = cb_rules_json_chunks.len();

    let state = ShieldState {
        engine,
        content_rule_slots: cb_rules_json_chunks,
        rules_hash: rules_hash.clone(),
        raw_rule_count,
        compiled_rule_count,
        skipped_rule_count,
        slot_count,
    };

    let summary = ShieldInitSummary {
        raw_rule_count,
        compiled_rule_count,
        skipped_rule_count,
        slot_count,
        slot_sizes,
        rules_hash,
        compile_ms: t0.elapsed().as_millis(),
        engine_backend: "brave/adblock-rust 0.13 (FlatBuffers + WKContentRuleList)".into(),
    };
    (state, summary)
}

pub fn init_shield(extra_rules: &str, use_defaults: bool) -> ShieldInitSummary {
    let t0 = Instant::now();
    // Fast path: compute rules hash before re-parsing FilterSet twice on identical rule sets.
    let joined = collect_rule_lines(extra_rules, use_defaults).join("\n");
    let rules_hash = compute_rules_hash(&joined);
    {
        let guard = read_or_recover(&SHIELD);
        if guard.rules_hash == rules_hash && guard.slot_count > 0 {
            let slot_sizes: Vec<usize> = guard.content_rule_slots.iter().map(|s| s.len()).collect();
            return ShieldInitSummary {
                raw_rule_count: guard.raw_rule_count,
                compiled_rule_count: guard.compiled_rule_count,
                skipped_rule_count: guard.skipped_rule_count,
                slot_count: guard.slot_count,
                slot_sizes,
                rules_hash,
                compile_ms: t0.elapsed().as_millis(),
                engine_backend: "brave/adblock-rust 0.13 (cached hash hit)".into(),
            };
        }
    }

    let (new_state, summary) = build_state_from_joined(&joined, rules_hash);
    let mut guard = write_or_recover(&SHIELD);
    *guard = new_state;
    BLOCKED_REQUESTS.store(0, Ordering::Relaxed);
    TOTAL_CHECKS.store(0, Ordering::Relaxed);
    TOTAL_CHECK_NANOS.store(0, Ordering::Relaxed);
    summary
}

pub fn get_content_rule_slots() -> Vec<String> {
    SHIELD
        .read()
        .map(|s| s.content_rule_slots.clone())
        .unwrap_or_else(|_| vec!["[]".to_string()])
}

pub fn get_content_rule_slot(index: usize) -> Option<String> {
    SHIELD
        .read()
        .ok()
        .and_then(|s| s.content_rule_slots.get(index).cloned())
}

pub fn get_slot_count() -> usize {
    SHIELD.read().map(|s| s.slot_count).unwrap_or(0)
}

pub fn release_content_rule_slots() {
    if let Ok(mut guard) = SHIELD.write() {
        guard.content_rule_slots.clear();
        guard.content_rule_slots.shrink_to_fit();
    }
}

pub fn check_url(url: &str, source_url: &str, request_type: &str) -> ShieldCheckResult {
    let t0 = Instant::now();
    let req = match Request::new(url, source_url, request_type, "GET") {
        Ok(r) => r,
        Err(_) => {
            return ShieldCheckResult {
                blocked: false,
                exception: None,
                filter: None,
                redirect: None,
                latency_us: t0.elapsed().as_secs_f64() * 1_000_000.0,
            };
        }
    };

    // Read lock only: Engine::check_network_request is immutable (&self), so checks run concurrently.
    let res = {
        let guard = read_or_recover(&SHIELD);
        guard.engine.check_network_request(&req)
    };
    let nanos = t0.elapsed().as_nanos().min(u64::MAX as u128) as u64;
    let blocked = res.should_block();
    TOTAL_CHECKS.fetch_add(1, Ordering::Relaxed);
    TOTAL_CHECK_NANOS.fetch_add(nanos, Ordering::Relaxed);
    if blocked {
        BLOCKED_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    ShieldCheckResult {
        blocked,
        exception: res.exception.and_then(|e| e.raw_line),
        filter: res.filter.and_then(|f| f.raw_line),
        redirect: res.redirect,
        latency_us: (nanos as f64) / 1000.0,
    }
}

pub fn get_cosmetic_resources(page_url: &str) -> CosmeticResources {
    let guard = read_or_recover(&SHIELD);
    let resources = guard.engine.url_cosmetic_resources(page_url);
    let mut selectors: Vec<String> = resources.hide_selectors.into_iter().collect();
    selectors.sort();
    let hide_selector_count = selectors.len();
    let css = if selectors.is_empty() {
        String::new()
    } else {
        format!(
            "{} {{ display: none !important; visibility: hidden !important; height: 0 !important; }}",
            selectors.join(", ")
        )
    };
    CosmeticResources {
        css,
        scriptlet_js: DEFAULT_SCRIPTLET_JS.to_string(),
        hide_selector_count,
    }
}

pub fn get_stats() -> ShieldStats {
    let guard = read_or_recover(&SHIELD);
    let total_checks = TOTAL_CHECKS.load(Ordering::Relaxed);
    let total_nanos = TOTAL_CHECK_NANOS.load(Ordering::Relaxed);
    let blocked_requests = BLOCKED_REQUESTS.load(Ordering::Relaxed);
    let avg_lookup_us = if total_checks == 0 {
        0.0
    } else {
        (total_nanos as f64 / total_checks as f64) / 1000.0
    };
    ShieldStats {
        raw_rule_count: guard.raw_rule_count,
        compiled_rule_count: guard.compiled_rule_count,
        skipped_rule_count: guard.skipped_rule_count,
        slot_count: guard.slot_count,
        rules_hash: guard.rules_hash.clone(),
        max_capacity: MAX_WK_SLOTS * MAX_RULES_PER_SLOT,
        blocked_requests,
        total_checks,
        avg_lookup_us,
        backend: "adblock-rust 0.13".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_tracker_and_allows_cdn() {
        let blocked = check_url("https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js", "https://news.example.com", "script");
        assert!(blocked.blocked, "Expected tracker to be blocked");

        let allowed = check_url("https://cdn.jsdelivr.net/npm/alpinejs@3/dist/cdn.min.js", "https://news.example.com", "script");
        assert!(!allowed.blocked, "Expected CDN allowlist rule to pass");
    }

    #[test]
    fn compiles_wk_content_rule_slots() {
        let slots = get_content_rule_slots();
        assert!(!slots.is_empty());
        assert!(slots.len() <= MAX_WK_SLOTS);
        let parsed: serde_json::Value = serde_json::from_str(&slots[0]).expect("valid JSON");
        assert!(parsed.as_array().map(|a| !a.is_empty()).unwrap_or(false));
    }

    #[test]
    fn emits_youtube_cosmetic_css() {
        let c = get_cosmetic_resources("https://www.youtube.com/watch?v=dQw4w9WgXcQ");
        assert!(c.css.contains("ytd-ad-slot-renderer") || c.hide_selector_count > 0);
        assert!(c.scriptlet_js.contains("kestrelShieldActive"));
    }

    #[test]
    fn supports_concurrent_read_only_checks_and_hash() {
        let stats = get_stats();
        assert!(!stats.rules_hash.is_empty());
        assert!(get_slot_count() >= 1);
        assert!(get_content_rule_slot(0).is_some());

        let handles: Vec<_> = (0..8)
            .map(|_| {
                std::thread::spawn(|| {
                    for _ in 0..50 {
                        let r = check_url("https://doubleclick.net/pixel.gif", "https://news.example.com", "script");
                        assert!(r.blocked);
                    }
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }
        assert!(get_stats().total_checks >= 400);
    }

    #[test]
    fn init_shield_short_circuits_on_matching_hash() {
        let summary = init_shield("", true);
        assert!(summary.engine_backend.contains("cached hash hit"));
    }
}
