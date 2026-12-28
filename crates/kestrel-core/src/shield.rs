use crate::util::{read_or_recover, write_or_recover};
use adblock::engine::Engine;
use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::cell::RefCell;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex, RwLock};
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
||connect.facebook.net^$third-party
@@||connect.facebook.net^$domain=facebook.com|instagram.com|messenger.com|threads.net|threads.com|fb.com
||pixel.facebook.com^$third-party
||analytics.tiktok.com^$third-party
||ads-twitter.com^$third-party
||ads.linkedin.com^$third-party
||px.ads.linkedin.com^$third-party
||snap.licdn.com^$third-party
@@||snap.licdn.com^$domain=linkedin.com|licdn.com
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
  // Event-driven with zero background-tab polling so feeds and idle tabs stay cool.
  if (host === 'youtube.com' || host.endsWith('.youtube.com')) {
    let ytScheduled = false;
    let ytAdPollTimer = null;
    let ytNeedDialogSweep = true;

    const isWatchRoute = () => {
      const p = location.pathname || '';
      return p === '/watch' || p.startsWith('/shorts/') || p.startsWith('/live/');
    };

    const stopAdPoll = () => {
      if (ytAdPollTimer !== null) {
        clearInterval(ytAdPollTimer);
        ytAdPollTimer = null;
      }
    };

    const sweepYouTube = () => {
      ytScheduled = false;
      if (document.hidden) {
        stopAdPoll();
        return;
      }
      try {
        const player = isWatchRoute() ? document.querySelector('.html5-video-player') : null;
        const adShowing = !!(player && player.classList.contains('ad-showing'));
        const video = adShowing ? document.querySelector('video.html5-main-video') : null;
        if (adShowing && video) {
          video.muted = true;
          if (Number.isFinite(video.duration) && video.duration >= 1) {
            video.currentTime = Math.max(0, video.duration - 0.1);
          }
          const skip = document.querySelector(
            '.ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-skip-ad-button'
          );
          if (skip && typeof skip.click === 'function') skip.click();
          if (ytAdPollTimer === null) {
            ytAdPollTimer = setInterval(sweepYouTube, 500);
          }
        } else {
          stopAdPoll();
        }
        if (ytNeedDialogSweep || adShowing) {
          ytNeedDialogSweep = false;
          document.querySelectorAll('ytd-enforcement-message-view-model').forEach((el) => {
            const dialog = el.closest ? el.closest('tp-yt-paper-dialog') : null;
            (dialog || el).remove();
            const v = document.querySelector('video.html5-main-video');
            if (v && v.paused) v.play().catch(() => {});
          });
        }
      } catch (_) {}
    };

    let observedPlayer = null;
    const playerObs = new MutationObserver((mutations) => {
      if (document.hidden) return;
      for (const m of mutations) {
        if (m.type === 'attributes' && m.target && m.target.classList && m.target.classList.contains('ad-showing')) {
          scheduleSweep(null);
          return;
        }
      }
    });
    const attachPlayerObserver = () => {
      if (!isWatchRoute()) {
        if (observedPlayer) {
          playerObs.disconnect();
          observedPlayer = null;
        }
        return;
      }
      const p = document.querySelector('.html5-video-player');
      if (p && p !== observedPlayer) {
        playerObs.disconnect();
        observedPlayer = p;
        playerObs.observe(p, { attributes: true, attributeFilter: ['class'] });
      }
    };

    const scheduleSweep = (mutations) => {
      if (document.hidden) return;
      if (mutations) {
        let relevant = false;
        let checkPlayer = false;
        for (const m of mutations) {
          if (m.type === 'childList') {
            for (const n of m.addedNodes) {
              if (n.nodeType === 1) {
                const tag = n.tagName;
                if (tag === 'YTD-ENFORCEMENT-MESSAGE-VIEW-MODEL' || tag === 'TP-YT-PAPER-DIALOG') {
                  ytNeedDialogSweep = true;
                  relevant = true;
                  break;
                }
                if (tag === 'YTD-WATCH-FLEXY') {
                  checkPlayer = true;
                  relevant = true;
                  break;
                }
                if (!observedPlayer && isWatchRoute() && n.querySelector && n.querySelector('.html5-video-player')) {
                  checkPlayer = true;
                  relevant = true;
                  break;
                }
              }
            }
          }
          if (relevant) break;
        }
        if (checkPlayer) attachPlayerObserver();
        if (!relevant) return;
      } else {
        attachPlayerObserver();
      }
      if (ytScheduled) return;
      ytScheduled = true;
      setTimeout(sweepYouTube, 200);
    };

    const obs = new MutationObserver(scheduleSweep);
    if (document.documentElement) {
      obs.observe(document.documentElement, {
        childList: true,
        subtree: true
      });
    }
    window.addEventListener('yt-navigate-finish', () => { ytNeedDialogSweep = true; scheduleSweep(null); });
    window.addEventListener('popstate', () => scheduleSweep(null));
    document.addEventListener('visibilitychange', () => {
      if (document.hidden) stopAdPoll();
      else scheduleSweep(null);
    });
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', () => scheduleSweep(null), { once: true });
    } else {
      scheduleSweep(null);
    }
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
    pub engine: Arc<Engine>,
    pub content_rule_slots: Vec<String>,
    /// Joined rule text kept only until the WKContentRuleList slots are materialized or released.
    /// Warm launches skip `into_content_blocking()` (a second full parse + JSON serialization of
    /// every rule) when WebKit already holds compiled bytecode for the same rules hash.
    pending_rules: Option<Arc<str>>,
    pub rules_hash: String,
    pub raw_rule_count: usize,
    pub compiled_rule_count: usize,
    pub skipped_rule_count: usize,
    pub slot_count: usize,
}

/// 128-byte aligned per-thread-hash stat shard (matches Apple Silicon cache-line size)
/// to eliminate false sharing across concurrent `check_url` callers.
#[repr(align(128))]
struct StatShard {
    blocked_requests: AtomicU64,
    total_checks: AtomicU64,
    total_check_nanos: AtomicU64,
}

impl StatShard {
    const fn new() -> Self {
        Self {
            blocked_requests: AtomicU64::new(0),
            total_checks: AtomicU64::new(0),
            total_check_nanos: AtomicU64::new(0),
        }
    }
}

const STAT_SHARDS: usize = 64;
static STAT_TABLE: [StatShard; STAT_SHARDS] = [const { StatShard::new() }; STAT_SHARDS];
static NEXT_SHARD_IDX: AtomicUsize = AtomicUsize::new(0);
static SHIELD_GEN: AtomicU64 = AtomicU64::new(1);

thread_local! {
    static TL_SHARD: usize = NEXT_SHARD_IDX.fetch_add(1, Ordering::Relaxed) & (STAT_SHARDS - 1);
    static TL_ENGINE: RefCell<Option<(u64, Arc<Engine>)>> = const { RefCell::new(None) };
}

fn reset_stat_shards() {
    for s in &STAT_TABLE {
        s.blocked_requests.store(0, Ordering::Relaxed);
        s.total_checks.store(0, Ordering::Relaxed);
        s.total_check_nanos.store(0, Ordering::Relaxed);
    }
}

fn read_stat_totals() -> (u64, u64, u64) {
    let mut blocked = 0u64;
    let mut checks = 0u64;
    let mut nanos = 0u64;
    for s in &STAT_TABLE {
        blocked = blocked.saturating_add(s.blocked_requests.load(Ordering::Relaxed));
        checks = checks.saturating_add(s.total_checks.load(Ordering::Relaxed));
        nanos = nanos.saturating_add(s.total_check_nanos.load(Ordering::Relaxed));
    }
    (blocked, checks, nanos)
}

#[inline]
fn with_current_engine<R>(f: impl FnOnce(&Engine) -> R) -> R {
    let gen = SHIELD_GEN.load(Ordering::Acquire);
    TL_ENGINE.with(|cell| {
        let mut slot = cell.borrow_mut();
        if !matches!(slot.as_ref(), Some((cached_gen, _)) if *cached_gen == gen) {
            let guard = read_or_recover(&SHIELD);
            let current_gen = SHIELD_GEN.load(Ordering::Acquire);
            *slot = Some((current_gen, Arc::clone(&guard.engine)));
        }
        let (_, engine) = slot.as_ref().expect("TL_ENGINE populated");
        f(engine)
    })
}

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

/// Rule counts persisted next to the engine cache so warm launches can report stats and the
/// WKContentRuleList slot count without re-running the content-blocking conversion.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
struct ShieldMeta {
    raw_rule_count: usize,
    compiled_rule_count: usize,
    skipped_rule_count: usize,
    slot_count: usize,
}

#[cfg(not(test))]
fn meta_path(rules_hash: &str) -> Option<std::path::PathBuf> {
    let path = engine_cache_path(rules_hash)?;
    Some(path.with_extension("meta.json"))
}

#[cfg(not(test))]
fn load_meta(rules_hash: &str) -> Option<ShieldMeta> {
    let raw = std::fs::read(meta_path(rules_hash)?).ok()?;
    serde_json::from_slice(&raw).ok()
}

#[cfg(not(test))]
fn store_meta(rules_hash: &str, meta: &ShieldMeta) {
    if let (Some(path), Ok(json)) = (meta_path(rules_hash), serde_json::to_vec(meta)) {
        let tmp = path.with_extension(format!("json.{}.tmp", std::process::id()));
        if std::fs::write(&tmp, json).is_ok() {
            let _ = std::fs::rename(&tmp, &path);
        } else {
            let _ = std::fs::remove_file(&tmp);
        }
    }
}

/// Removes engine caches for superseded rule sets. A 7-day grace period avoids ping-pong
/// rebuilds when the CLI and the app briefly run with different rule sets.
#[cfg(not(test))]
fn prune_stale_engine_caches(current_hash: &str) {
    const GRACE: std::time::Duration = std::time::Duration::from_secs(7 * 24 * 3600);
    let Some(dir) = engine_cache_path(current_hash).and_then(|p| p.parent().map(|d| d.to_path_buf())) else {
        return;
    };
    let Ok(entries) = std::fs::read_dir(&dir) else { return };
    let now = std::time::SystemTime::now();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !name.starts_with("adblock-") || name.contains(current_hash) {
            continue;
        }
        let stale = entry
            .metadata()
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| now.duration_since(t).ok())
            .is_some_and(|age| age > GRACE);
        if stale {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

#[cfg(not(test))]
fn store_cached_engine(rules_hash: &str, engine: &Engine) {
    if let (Some(path), Some(sum_path)) = (engine_cache_path(rules_hash), engine_checksum_path(rules_hash)) {
        let pid = std::process::id();
        let bytes = engine.serialize();
        let tmp = path.with_extension(format!("dat.{}.tmp", pid));
        let sum_tmp = path.with_extension(format!("dat.sha256.{}.tmp", pid));
        if std::fs::write(&tmp, &bytes).is_ok() && std::fs::rename(&tmp, &path).is_ok() {
            let sum = sha256_hex(&bytes);
            if std::fs::write(&sum_tmp, sum).is_ok() {
                let _ = std::fs::rename(&sum_tmp, &sum_path);
            } else {
                let _ = std::fs::remove_file(&sum_tmp);
            }
        } else {
            let _ = std::fs::remove_file(&tmp);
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
    // Load the cached FlatBuffers engine + rule counts to skip both parses on warm starts.
    #[cfg(not(test))]
    let cached = {
        prune_stale_engine_caches(&rules_hash);
        try_load_cached_engine(&rules_hash).map(|engine| (engine, load_meta(&rules_hash)))
    };
    #[cfg(test)]
    let cached: Option<(Engine, Option<ShieldMeta>)> = None;
    build_state_with_cache(joined, rules_hash, cached)
}

fn build_state_with_cache(
    joined: &str,
    rules_hash: String,
    cached: Option<(Engine, Option<ShieldMeta>)>,
) -> (ShieldState, ShieldInitSummary) {
    let t0 = Instant::now();
    let raw_rule_count = joined.lines().filter(|l| !l.is_empty()).count();

    let (engine, warm_meta) = match cached {
        Some((engine, meta)) => (engine, meta.filter(|m| m.raw_rule_count == raw_rule_count)),
        None => {
            let mut engine_set = FilterSet::new(true);
            engine_set.add_filter_list(joined.to_string(), ParseOptions::default());
            let eng = Engine::new_with_filter_set(engine_set);
            #[cfg(not(test))]
            store_cached_engine(&rules_hash, &eng);
            (eng, None)
        }
    };

    let state = if let Some(meta) = warm_meta {
        // Warm path: defer WKContentRuleList JSON until WebKit actually misses its own cache.
        ShieldState {
            engine: Arc::new(engine),
            content_rule_slots: Vec::new(),
            pending_rules: Some(Arc::from(joined)),
            rules_hash: rules_hash.clone(),
            raw_rule_count,
            compiled_rule_count: meta.compiled_rule_count,
            skipped_rule_count: meta.skipped_rule_count,
            slot_count: meta.slot_count.max(1),
        }
    } else {
        let (slots, compiled_rule_count, skipped_rule_count) = convert_to_content_blocking(joined, raw_rule_count);
        let slot_count = slots.len();
        #[cfg(not(test))]
        store_meta(
            &rules_hash,
            &ShieldMeta { raw_rule_count, compiled_rule_count, skipped_rule_count, slot_count },
        );
        ShieldState {
            engine: Arc::new(engine),
            content_rule_slots: slots,
            pending_rules: None,
            rules_hash: rules_hash.clone(),
            raw_rule_count,
            compiled_rule_count,
            skipped_rule_count,
            slot_count,
        }
    };

    let summary = ShieldInitSummary {
        raw_rule_count,
        compiled_rule_count: state.compiled_rule_count,
        skipped_rule_count: state.skipped_rule_count,
        slot_count: state.slot_count,
        slot_sizes: state.content_rule_slots.iter().map(|s| s.len()).collect(),
        rules_hash,
        compile_ms: t0.elapsed().as_millis(),
        engine_backend: if state.pending_rules.is_some() {
            "brave/adblock-rust 0.13 (FlatBuffers warm cache, lazy WKContentRuleList)".into()
        } else {
            "brave/adblock-rust 0.13 (FlatBuffers + WKContentRuleList)".into()
        },
    };
    (state, summary)
}

/// Converts rules into WKContentRuleList JSON packed across up to 5 slots (150k rules each).
/// Note: adblock-rust requires debug=true on FilterSet for into_content_blocking().
fn convert_to_content_blocking(joined: &str, raw_rule_count: usize) -> (Vec<String>, usize, usize) {
    let mut cb_set = FilterSet::new(true);
    cb_set.add_filter_list(joined.to_string(), ParseOptions::default());
    match cb_set.into_content_blocking() {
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
    }
}

/// Serializes lazy slot materialization so concurrent WebKit cache misses convert only once.
static MATERIALIZE_LOCK: Mutex<()> = Mutex::new(());

/// Materializes deferred WKContentRuleList JSON on first demand. The conversion runs outside
/// the SHIELD write lock so concurrent `check_url` readers are never blocked by it.
fn ensure_content_rule_slots() {
    let _serial = MATERIALIZE_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    let (joined, raw_rule_count, hash) = {
        let guard = read_or_recover(&SHIELD);
        match &guard.pending_rules {
            Some(j) => (Arc::clone(j), guard.raw_rule_count, guard.rules_hash.clone()),
            None => return,
        }
    };
    let converted = convert_to_content_blocking(&joined, raw_rule_count);
    let mut guard = write_or_recover(&SHIELD);
    if guard.rules_hash == hash && guard.pending_rules.is_some() {
        apply_content_rule_slots(&mut guard, converted);
    }
}

fn apply_content_rule_slots(state: &mut ShieldState, converted: (Vec<String>, usize, usize)) {
    let (slots, compiled, skipped) = converted;
    state.slot_count = slots.len();
    state.compiled_rule_count = compiled;
    state.skipped_rule_count = skipped;
    state.content_rule_slots = slots;
    state.pending_rules = None;
}

fn compute_rules_hash_from_lines(lines: &[&str]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"kestrel-shield-v1|");
    for (i, line) in lines.iter().enumerate() {
        if i > 0 {
            hasher.update(b"\n");
        }
        hasher.update(line.as_bytes());
    }
    hex::encode(&hasher.finalize()[..12])
}

pub fn init_shield(extra_rules: &str, use_defaults: bool) -> ShieldInitSummary {
    let t0 = Instant::now();
    // Fast path: hash rule lines directly before allocating joined text or re-parsing FilterSet.
    let lines = collect_rule_lines(extra_rules, use_defaults);
    let rules_hash = compute_rules_hash_from_lines(&lines);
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

    let joined = lines.join("\n");
    let (new_state, summary) = build_state_from_joined(&joined, rules_hash);
    let old_state = {
        let mut guard = write_or_recover(&SHIELD);
        let old = std::mem::replace(&mut *guard, new_state);
        SHIELD_GEN.fetch_add(1, Ordering::Release);
        reset_stat_shards();
        old
    };
    drop(old_state);
    summary
}

pub fn get_content_rule_slots() -> Vec<String> {
    ensure_content_rule_slots();
    SHIELD
        .read()
        .map(|s| s.content_rule_slots.clone())
        .unwrap_or_else(|_| vec!["[]".to_string()])
}

pub fn get_content_rule_slot(index: usize) -> Option<String> {
    ensure_content_rule_slots();
    SHIELD
        .read()
        .ok()
        .and_then(|s| s.content_rule_slots.get(index).cloned())
}

pub fn get_slot_count() -> usize {
    SHIELD.read().map(|s| s.slot_count).unwrap_or(0)
}

/// Drops Rust-side slot JSON and any deferred rule text once WebKit owns compiled bytecode.
pub fn release_content_rule_slots() {
    if let Ok(mut guard) = SHIELD.write() {
        guard.content_rule_slots.clear();
        guard.content_rule_slots.shrink_to_fit();
        guard.pending_rules = None;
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

    // Lock-free hot path: reads thread-local Arc<Engine> validated by a single Acquire load.
    let res = with_current_engine(|engine| engine.check_network_request(&req));
    let nanos = t0.elapsed().as_nanos().min(u64::MAX as u128) as u64;
    let blocked = res.should_block();
    TL_SHARD.with(|&idx| {
        let shard = &STAT_TABLE[idx];
        shard.total_checks.fetch_add(1, Ordering::Relaxed);
        shard.total_check_nanos.fetch_add(nanos, Ordering::Relaxed);
        if blocked {
            shard.blocked_requests.fetch_add(1, Ordering::Relaxed);
        }
    });
    ShieldCheckResult {
        blocked,
        exception: res.exception.and_then(|e| e.raw_line),
        filter: res.filter.and_then(|f| f.raw_line),
        redirect: res.redirect,
        latency_us: (nanos as f64) / 1000.0,
    }
}

pub fn get_cosmetic_resources(page_url: &str) -> CosmeticResources {
    let resources = with_current_engine(|engine| engine.url_cosmetic_resources(page_url));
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
    let (blocked_requests, total_checks, total_nanos) = read_stat_totals();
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
        assert!(c.scriptlet_js.contains("document.hidden"));
        assert!(c.scriptlet_js.contains("video.duration >= 1"));
        assert!(c.scriptlet_js.contains("playerObs.observe(p, { attributes: true, attributeFilter: ['class'] })"));
        assert!(!c.scriptlet_js.contains("obs.observe(document.documentElement, {\n        childList: true,\n        subtree: true,\n        attributes: true"));
    }

    #[test]
    fn blocks_social_trackers_third_party_without_breaking_first_party() {
        let third_party = check_url(
            "https://connect.facebook.net/en_US/fbevents.js",
            "https://news.example.com/article",
            "script",
        );
        assert!(third_party.blocked, "Expected third-party Facebook pixel/SDK blocked");

        let fb_first_party = check_url(
            "https://connect.facebook.net/en_US/sdk.js",
            "https://www.facebook.com/",
            "script",
        );
        assert!(!fb_first_party.blocked, "Expected Meta SDK allowed on facebook.com");

        let ig_first_party = check_url(
            "https://connect.facebook.net/en_US/sdk.js",
            "https://www.instagram.com/",
            "script",
        );
        assert!(!ig_first_party.blocked, "Expected Meta SDK allowed on instagram.com");

        let li_third_party = check_url(
            "https://snap.licdn.com/li.lms-analytics/insight.min.js",
            "https://news.example.com/article",
            "script",
        );
        assert!(li_third_party.blocked, "Expected third-party LinkedIn insight tag blocked");

        let li_first_party = check_url(
            "https://snap.licdn.com/li.lms-analytics/insight.min.js",
            "https://www.linkedin.com/feed/",
            "script",
        );
        assert!(!li_first_party.blocked, "Expected LinkedIn CDN asset allowed on linkedin.com");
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

    #[test]
    fn warm_cache_defers_content_blocking_until_requested() {
        let joined = collect_rule_lines("", true).join("\n");
        let hash = compute_rules_hash(&joined);
        let (eager, _) = build_state_with_cache(&joined, hash.clone(), None);
        assert!(eager.pending_rules.is_none());
        let meta = ShieldMeta {
            raw_rule_count: eager.raw_rule_count,
            compiled_rule_count: eager.compiled_rule_count,
            skipped_rule_count: eager.skipped_rule_count,
            slot_count: eager.slot_count,
        };

        let mut set = FilterSet::new(true);
        set.add_filter_list(joined.clone(), ParseOptions::default());
        let warm_engine = Engine::new_with_filter_set(set);
        let (mut lazy, summary) = build_state_with_cache(&joined, hash, Some((warm_engine, Some(meta))));

        assert!(lazy.content_rule_slots.is_empty(), "warm path must not convert eagerly");
        assert!(lazy.pending_rules.is_some());
        assert_eq!(lazy.slot_count, eager.slot_count);
        assert_eq!(lazy.compiled_rule_count, eager.compiled_rule_count);
        assert!(summary.engine_backend.contains("lazy"));

        let pending = lazy.pending_rules.clone().unwrap();
        let converted = convert_to_content_blocking(&pending, lazy.raw_rule_count);
        apply_content_rule_slots(&mut lazy, converted);
        assert!(lazy.pending_rules.is_none());
        assert_eq!(lazy.content_rule_slots, eager.content_rule_slots);
    }

    #[test]
    fn stale_meta_falls_back_to_eager_conversion() {
        let joined = collect_rule_lines("", true).join("\n");
        let hash = compute_rules_hash(&joined);
        let bogus = ShieldMeta { raw_rule_count: 1, compiled_rule_count: 1, skipped_rule_count: 0, slot_count: 1 };
        let mut set = FilterSet::new(true);
        set.add_filter_list(joined.clone(), ParseOptions::default());
        let engine = Engine::new_with_filter_set(set);
        let (state, _) = build_state_with_cache(&joined, hash, Some((engine, Some(bogus))));
        assert!(state.pending_rules.is_none());
        assert!(!state.content_rule_slots.is_empty());
    }
}
