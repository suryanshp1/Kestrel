# Kestrel Codebase Optimization Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eliminate verified P0/P1 CPU, latency, memory/RSS, MainActor jank, DoS/reliability, and correctness bottlenecks across `kestrel-core`, `kestrel-cli`, and `KestrelApp` without breaking existing C ABI, MCP/CDP/BiDi, or security guarantees.

**Architecture:** Execute three low-risk, high-ROI waves matching the existing module boundaries (`crates/kestrel-core`, `crates/kestrel-cli`, `Sources/KestrelApp`). Defer high-churn file decompositions (`MainWindowController.swift`, `TabWebView.swift`, `BrowserStore.swift`, `cdp.rs`, `camel.rs`) and dylib conversion (`libkestrel_core.dylib`) to a dedicated follow-up phase after runtime gains are verified.

**Tech Stack:** Rust 1.92 (`adblock-rust 0.13`, `aes-gcm`, `sha2`, `serde_json`), Swift 6.2 (AppKit, WebKit, Swift Testing), macOS 15.4+ arm64.

## Global Constraints

- App bundle size SLA: `< 10 MB` (baseline: `8.64 MB` / `8848 KB`)
- DMG size SLA: `< 6 MB` (baseline: `4.45 MB` / `4560 KB`)
- `adblock-rust` lookup SLA: `< 15 µs/lookup` (baseline: `7.65 µs`)
- OWASP ASI01–ASI10 red-team: `17/17` pass, `0%` exploit rate
- Telemetry: `0 B`
- CLI startup (`kestrel status`): `~19 ms`
- Rust tests: `67/67` baseline; Swift tests: `122/122` in 8 suites baseline
- Preserve `catch_unwind` FFI safety (do NOT enable `panic = "abort"` in `Cargo.toml`)
- Keep all external contracts intact (`kestrel_core.h`, MCP 24/8 tools, CDP/BiDi endpoints)

---

## Wave 1 — `crates/kestrel-core` (CPU, Security, Memory, Reliability)

- [ ] **1.1 `vault.rs`**: Precompute PBKDF2-HMAC-SHA256 `inner_base`/`outer_base` SHA-256 states once instead of recomputing `ipad`/`opad` 1.2M times (~2× faster KDF); enforce ciphertext base64 size cap before decode.
- [ ] **1.2 `shield.rs`**: Debounce YouTube `MutationObserver` (`scheduled` flag + `setTimeout(..., 250)`) and gate dialog query on `.ad-showing`/added dialog nodes; drop `SHIELD` write lock before dropping old `Engine`; hash rule lines directly into `Sha256` without allocating `.join("\n")`; use unique PID-based `.tmp` filenames in disk cache writes.
- [ ] **1.3 `camel.rs`**: Replace unused `AUDIT_LOCK` `Option<(PathBuf, String)>` payload with `Mutex<()>`; cap `BREAKER_STATE` size (512 entries); eliminate clone + double JSON serialize in `audit_prune_at` using a zero-alloc byte-counting `Write` impl.
- [ ] **1.4 `proxy.rs`**: Add RAII `ConnGuard` for `active_conns`; call `shutdown(Shutdown::Both)` after each `io::copy` in `CONNECT` tunnel; strip incoming `Connection:` headers before appending `Connection: close`; remove `format!(".{}", el)` alloc in `is_allowed_fqdn` and unnecessary `client.try_clone()`.
- [ ] **1.5 `util.rs` & `ws.rs`**: Move `read_bounded_line` (8 KiB/line cap) into `util.rs` and reuse in `util::parse_http_request_head` and `ws::client_connect` (eliminates unbounded header-line OOM across all local servers). Remove `stream.try_clone()` in `ws::client_connect`.
- [ ] **1.6 `url_guard.rs`**: Replace `form_urlencoded::parse` in `multi_pass_percent_decode` with `percent_encoding::percent_decode_str` (fixes `&` truncation bypass).
- [ ] **1.7 `http_client.rs`**: Call `child.kill()` before `child.wait()` on buffer cap overflow; bracket IPv6 addresses in `--resolve`; use `String::from_utf8(buf)` instead of double-copying via `from_utf8_lossy().into_owned()`.
- [ ] **1.8 `router.rs`**: Use `eq_ignore_ascii_case` for HTML tag checks in `html_to_markdown`, consume `lines` with `into_iter()`, and bound `link_text`/`cell_buf` growth to `max_chars`.
- [ ] **1.9 `filters.rs`**: Stream-count lines with `BufReader` in `list_status()` instead of reading entire multi-MB lists into `String`.
- [ ] **1.10 `ffi.rs` & `Cargo.toml`**: Wrap remaining high-risk FFI entrypoints (`kestrel_shield_check_url`, `kestrel_filters_update`, `kestrel_camel_run_pipeline`, `kestrel_audit_log_read`, `kestrel_router_classify`, `kestrel_importer_detect`) in `ffi_guard_string`; remove unused `serde` features on `chrono` and `uuid`.

## Wave 2 — `crates/kestrel-cli` (DoS Bounds, Correctness, Latency, Token Savings)

- [ ] **2.1 `Cargo.toml`**: Remove unused direct `serde` dependency.
- [ ] **2.2 `mcp.rs`**:
  - Key `CachedToken` on `(path, dev, ino, mtime, len)` returning `Arc<str>`, and invalidate + retry once on `"Unauthorized mcp.sock token"`.
  - Add RAII `ConnGuard`, bounded `thread::Builder::new().stack_size(256 * 1024)` with 503 fallback, overall header read deadline.
  - Cap `stream.read_to_end` (16 MiB) and stdio line reads (4 MiB).
  - Zero-alloc `Content-Length` parsing rejecting malformed values (400), lazy `take(content_len)` body read, stack-buffered `drain_small_body`, single `write_all` response, `serde_json::from_slice`.
  - Call `router::html_to_markdown(html, 3000)` directly in `extract_markdown_quarantined` instead of `html_to_axtree`.
- [ ] **2.3 `mcp_tools.rs`**: Cache full/slim `tool_definitions` in `OnceLock`; take owned `Value` in `wrap_untrusted_content`; switch `to_string_pretty` → `to_string` (~20–40% fewer LLM tokens per tool call).
- [ ] **2.4 `cdp.rs`**: Monotonic `next_script_id: u64` + cap (64 scripts / 512 KiB) for `preload_scripts`; cap `browser_contexts` (64); replace `HashMap` cliff-clear in `dom_nodes` with `BTreeMap::pop_first()`; RAII `ConnGuard`; `strip_prefix` instead of `trim_start_matches`; single `now_secs()` in `emit_lifecycle_with_loader`; enforce `>= 32` length check in `verify_bearer`; compact JSON HTTP responses; remove `.cloned()` on `dom_nodes.get`.
- [ ] **2.5 `bidi.rs`**: Hoist `KESTREL_BIDI_ALLOWED_ORIGINS` env parsing to startup; add `ConnGuard` + `Builder::new().stack_size(256 * 1024)` with 503 fallback; clear 15s read timeout after WS upgrade.

## Wave 3 — `Sources/KestrelApp` (MainActor Jank, Memory/RSS, Correctness)

- [ ] **3.1 `AgentEngineCDP.swift`**: Fix `\\(expression)` JS syntax bug in `fallbackStmtWrapper`; cap `window.__kestrelCdpObjs` (FIFO limit 256).
- [ ] **3.2 `Models.swift`, `DownloadManager.swift`, `DataMaintenanceService.swift`, `BookmarksStore.swift`, `HistoryStore.swift`**: Replace `ISO8601DateFormatter()` with `KestrelCoreBridge.isoTimestamp`; cache static `ByteCountFormatter` and shared `JSONEncoder`/`JSONDecoder`; avoid sync `fileExists` on every 120ms download progress tick.
- [ ] **3.3 `MainWindowController.swift`**: Scope `pushDownloadsToInternalPage()`, `pushStorageUsageToInternalPage()`, and `pushHistoryToInternalPage()` to tabs displaying the matching fragment; update split border colors in place on `applyThemeUpdate()` instead of rebuilding `NSSplitView`; guard `scrollY` write in `evictHostForHibernation` with `isHibernated == true`.
- [ ] **3.4 `TabWebView.swift`, `TabRPCDispatcher.swift`, `MainWindowPaletteAndExports.swift`**: Move `auditVerify`, `filtersAppendCustom`/`initShield`, `historyFileBytes`, and `cosmeticResources` off `@MainActor`; capture `[weak self]` in `progressObservation` task; return `Data` instead of `String` from detached dashboard hydration to skip a UTF-8 round-trip; reuse `WebScripts.jsonLiteral`.
- [ ] **3.5 `BrowserStore.swift` & `AgentDrawer.swift`**: Add O(1) `agentEventCount` and `blockedAgentEventCount`; snapshot `store.agentEvents` once per `AgentDrawer.reload()`.
- [ ] **3.6 `PeekPanel.swift` & `MainWindowController.swift`**: Reuse `TabWebViewHost.cachedScriptletJS`; close existing `peekController` before replacing; add `windowWillClose` cleanup.
- [ ] **3.7 `OmniboxSuggestions.swift`**: Precompute `(entry, score)` tuples (Schwartzian transform) before sorting history matches.
- [ ] **3.8 `AgentEngine.swift` & `MainWindowPaletteAndExports.swift`**: Prefer `image.cgImage(forProposedRect:context:hints:)` over uncompressed `tiffRepresentation` for PNG capture.
- [ ] **3.9 `WebScripts.swift`**: Use direct `document.querySelector('[data-kestrel-ref=...]')` in `clickRefJS`/`fillRefJS`; guard `JSON.stringify` in `consoleCaptureJS`.
- [ ] **3.10 `Bridge.swift`**: Verify callers and switch `contentRuleSlots()` to iterate `contentRuleSlot(at:)` directly to eliminate the ~2.5× double-encoded slot spike.

## Wave 4 — Deferred Follow-Up (Not in This Pass)

- **Shared `libkestrel_core.dylib`** in `Kestrel.app/Contents/Frameworks/`: removes ~1.8–2.2 MB duplicate Rust core statically linked into both `KestrelApp` and `kestrel` (requires `@rpath` + codesign changes).
- **`transport.rs` extraction** in `kestrel-cli`: deduplicate `is_loopback_host`, `origin_allowed`, `verify_bearer`, HTTP response writers.
- **Persistent `mcp.sock` keep-alive loop** in `AgentEngine.swift` + CLI connection pooling.
- **Lightpanda per-worker CDP tabs** in `worker_pool.rs` and persistent HTTP client replacing `/usr/bin/curl` fork/exec per hop in `http_client.rs`.
- **God-file splits**: `MainWindowController.swift` (1,732L), `cdp.rs` (1,462L), `TabWebView.swift` (1,364L), `camel.rs` (1,343L), `BrowserStore.swift` (1,335L).
- **`NSTableView` cell reuse** in `DevToolsView.swift` & `AgentDrawer.swift` and row diffing in `SidebarView.swift`.
- **Benchmark `opt-level = "s"` vs `"z"`** and remove unused `plist` crate via `plutil -convert json`.
- **Update stale README metrics** (`8.2 MB` → actual, `5.84 µs` → actual, `77/77` → `122/122`).
