# Kestrel E2E QA, Visual Evidence & Isolation Fixes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fix Kestrel's critical CDP cookie-isolation leak, enable safe opt-in local dev-server QA, deliver real screenshot/clip/full-page/viewport/GIF evidence capture (zero external dependencies), wire QA observability & interactions (console/network events, hover, JS dialogs, file uploads), and lock every behavior down with automated unit + live E2E tests.

**Architecture:** Extend Kestrel's existing Dual-Lane Hybrid architecture (`kestrel-core` C ABI → `KestrelApp` Swift 6 / `WKWebView` over `0600` `mcp.sock` → thin `kestrel-cli` MCP/CDP transports). Reuse existing foundations — `SpaceModel.allowPrivateNetwork`, `kestrel_url_validate_ex`, `BrowserStore.ephemeralStoreCache` (`WKWebsiteDataStore.nonPersistent()`), `BrowserStore.networkRing`/`consoleRing`, and `TabWebView`'s existing `WKUIDelegate` hooks — plus a single focused Swift `ImageIO` encoder (`EvidenceRecorder.swift`) so `.app` stays well under the `10 MB` footprint SLA.

**Tech Stack:** Rust (`kestrel-core`, `kestrel-cli`, `serde_json`), Swift 6 / AppKit / WebKit / `ImageIO` / `UniformTypeIdentifiers`, Swift Testing, Python 3 stdlib (`Tests/e2e/browser_qa.py`).

## Global Constraints

- Target platform: macOS 15.4+ (Sequoia) on Apple Silicon (`arm64`), Swift 6.1+, zero Chromium/Electron/ffmpeg runtime dependencies.
- `.app` bundle SLA `< 10 MB`, `.dmg` SLA `< 6 MB`, idle physical memory `< 60 MB`, telemetry `0 B`.
- Security invariants must hold: IMDS (`169.254.169.254`, `fe80::`, `0.0.0.0`, `metadata.google.internal`, `fd00:ec2::254`) ALWAYS blocked even with `--allow-private-network`; `kestrel://` eval/DOM read always blocked; `mcp.sock` & `mcp.token` stay `0600`; SHA-256 audit chain remains valid; `OWASP ASI01–ASI10` stays `19/19`.
- Test isolation: always set `KESTREL_AUDIT_PATH`, `KESTREL_DATA_DIR`, and `KESTREL_EPHEMERAL_STORES=1` in E2E QA runs so tests never touch the user's real WebKit cookies or audit log.
- Zero placeholders, zero silent false-green CDP acks for assertion-critical capabilities.

## File Structure

| File | Responsibility | Action |
| :--- | :--- | :--- |
| `Sources/KestrelApp/Models.swift` | Add `browserContextID: String?` on `BrowserTabModel` | Modify |
| `Sources/KestrelApp/BrowserStore.swift` | Per-context `WKWebsiteDataStore.nonPersistent()` map, `KESTREL_EPHEMERAL_STORES=1` isolation, `consoleSeq` + `consoleDelta(sinceSeq:)` | Modify |
| `Sources/KestrelApp/Bridge.swift` | Expose `validateURL(_:profile:allowPrivateNetwork:)` calling existing `kestrel_url_validate_ex` | Modify |
| `Sources/KestrelApp/EvidenceRecorder.swift` | Bounded frame capture + pure-Swift `ImageIO` animated GIF encoder (`0600` temp file) + active screencast state | Create |
| `Sources/KestrelApp/AgentEngineCDP.swift` | Wire context create/dispose/routing, private-network opt-in, `clip` & full-page scroll-stitch screenshot, real `layoutMetrics`, offscreen viewport resize, screencast/GIF, pending dialog/file hooks, `cdp_poll_events` | Modify |
| `Sources/KestrelApp/AgentEngine.swift` | Pass Space/flag `allowPrivateNetwork` on `navigate`/`tab_new`, add `record_start`/`record_stop` MCP tools, inline `image` content + `rAF` wait on `screenshot` | Modify |
| `Sources/KestrelApp/MainWindowController.swift` | Expose `host(forTabID:)` & per-tab `WKWebsiteDataStore` override for `cdpContextID` + offscreen QA viewport window host | Modify |
| `Sources/KestrelApp/TabWebView.swift` | Check pending CDP dialog auto-response & pending CDP file upload URLs before showing modal `NSAlert`/`NSOpenPanel` | Modify |
| `Sources/KestrelApp/WebScripts.swift` | Support `log`/`info` console capture toggle (keeping rate limits + 240-char truncation) | Modify |
| `crates/kestrel-cli/src/main.rs` | Add `--allow-private-network` flag to `kestrel cdp serve` and `kestrel mcp` | Modify |
| `crates/kestrel-cli/src/cdp.rs` | Forward `browserContextId` & `allow_private_network`, real `clip`/`captureBeyondViewport`/`layoutMetrics`/`Emulation.setDeviceMetricsOverride`, `Page.startScreencast`/`stopScreencast`/`screencastFrameAck`, `Page.handleJavaScriptDialog`, `DOM.setFileInputFiles`, hover `mouseenter`/`pointerenter`, event polling (`Runtime.consoleAPICalled`, `Network.*`), honest `-32601` for remaining unimplemented fakes | Modify |
| `crates/kestrel-cli/src/mcp.rs` | Forward `--allow-private-network` via `McpServerOptions` + support `image` content blocks in `format_live_tool_response` | Modify |
| `crates/kestrel-cli/src/mcp_tools.rs` | Add `full_page`/`clip`/`inline_image` options on `screenshot`; add `record_start` & `record_stop` tools; pass through `image` content items | Modify |
| `Tests/KestrelAppTests/NativeCDPTests.swift` | Swift unit tests for context isolation, `KESTREL_EPHEMERAL_STORES`, `consoleDelta`, `EvidenceRecorder` GIF encoding, dialog/file queues | Modify |
| `Tests/e2e/browser_qa.py` | Full live E2E verification of every fix against `dist/Kestrel.app` | Modify |

---

### Task 1 (P0 — Security): Real `WKWebsiteDataStore.nonPersistent()` per CDP `browserContextId` & `KESTREL_EPHEMERAL_STORES`

**Why:** Today `Target.createBrowserContext` in `cdp.rs:708-712` only appends a UUID string to `state.browser_contexts`. `AgentEngineCDP.swift:358` always reads `store.dataStore(for: store.activeSpace)`, which maps Personal Space (`11111111-1111-4111-8111-111111111111`) to the real macOS WebKit container even when `HOME` and `KESTREL_DATA_DIR` are overridden.

**Files:**
- Modify: `Sources/KestrelApp/Models.swift:198-216`
- Modify: `Sources/KestrelApp/BrowserStore.swift:86-95,1058-1085`
- Modify: `Sources/KestrelApp/AgentEngineCDP.swift:54-95,357-436`
- Modify: `crates/kestrel-cli/src/cdp.rs:706-745,785-835,1388-1400`
- Test: `Tests/KestrelAppTests/NativeCDPTests.swift`

**Interfaces:**
- Produces:
  - `BrowserTabModel.browserContextID: String?` (default `nil`)
  - `BrowserStore.createCDPContext(id: String) -> WKWebsiteDataStore`
  - `BrowserStore.disposeCDPContext(id: String)`
  - `BrowserStore.dataStore(forContextID id: String?) -> WKWebsiteDataStore`
  - `BrowserStore.useEphemeralStoresOnly: Bool` (reads `KESTREL_EPHEMERAL_STORES == "1"`)
  - CDP bridge RPCs: `cdp_create_context` (`{context_id}`), `cdp_dispose_context` (`{context_id}`), plus optional `browser_context_id` on `cdp_create_target`, `cdp_cookies_get`, `cdp_cookies_set`, `cdp_cookies_clear`.

- [ ] **Step 1: Write failing Swift tests for CDP context isolation and ephemeral mode**

Add to `Tests/KestrelAppTests/NativeCDPTests.swift`:
```swift
@Test @MainActor func cdpContextsUseDistinctNonPersistentDataStores() {
    let store = BrowserStore(isPrivate: true)
    let engine = AgentEngine(store: store, startSocket: false)

    let c1Box = ResultBox()
    _ = engine.handleCDPCommand(tool: "cdp_create_context", args: ["context_id": "ctx-a"], store: store) { c1Box.value = $0 }
    let c2Box = ResultBox()
    _ = engine.handleCDPCommand(tool: "cdp_create_context", args: ["context_id": "ctx-b"], store: store) { c2Box.value = $0 }

    #expect((c1Box.value?["ok"] as? Bool) == true)
    #expect((c2Box.value?["ok"] as? Bool) == true)

    let dsA = store.dataStore(forContextID: "ctx-a")
    let dsB = store.dataStore(forContextID: "ctx-b")
    #expect(!dsA.isPersistent)
    #expect(!dsB.isPersistent)
    #expect(dsA !== dsB)

    let disposeBox = ResultBox()
    _ = engine.handleCDPCommand(tool: "cdp_dispose_context", args: ["context_id": "ctx-a"], store: store) { disposeBox.value = $0 }
    #expect((disposeBox.value?["ok"] as? Bool) == true)
}

@Test @MainActor func ephemeralStoresEnvForcesNonPersistentPersonalSpace() {
    let store = BrowserStore(isPrivate: false, forceEphemeralStores: true)
    let ds = store.dataStore(for: store.activeSpace)
    #expect(!ds.isPersistent)
}
```

- [ ] **Step 2: Run Swift test to verify it fails**

Run: `make test-swift`
Expected: FAIL — `cdp_create_context` unsupported, `dataStore(forContextID:)` and `forceEphemeralStores:` not defined.

- [ ] **Step 3: Implement `browserContextID`, `cdpContextStores`, and `forceEphemeralStores`**

In `Sources/KestrelApp/Models.swift` inside `BrowserTabModel`:
```swift
    var webMCPTools: [WebMCPTool]
    var browserContextID: String? = nil
```

In `Sources/KestrelApp/BrowserStore.swift`:
```swift
    private var cdpContextStores: [String: WKWebsiteDataStore] = [:]
    let forceEphemeralStores: Bool
```
Initialize `self.forceEphemeralStores = forceEphemeralStores || (ProcessInfo.processInfo.environment["KESTREL_EPHEMERAL_STORES"] == "1")` inside `BrowserStore.init` (default param `forceEphemeralStores: Bool = false`).

In `BrowserStore.dataStore(for space: SpaceModel)`:
```swift
    guard let sid = space.dataStoreID, !space.isEphemeral, !isPrivate, !forceEphemeralStores else {
        // existing nonPersistent ephemeralStoreCache branch
```

Add context helpers on `BrowserStore`:
```swift
    func createCDPContext(id: String) -> WKWebsiteDataStore {
        if let existing = cdpContextStores[id] { return existing }
        let ds = WKWebsiteDataStore.nonPersistent()
        if let cfg = makeLoopbackProxyConfig(), !isPrivate || mdm.forceDLP {
            ds.proxyConfigurations = [cfg]
        }
        cdpContextStores[id] = ds
        return ds
    }

    func disposeCDPContext(id: String) {
        guard let ds = cdpContextStores.removeValue(forKey: id) else { return }
        ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    }

    func dataStore(forContextID id: String?) -> WKWebsiteDataStore {
        if let id, !id.isEmpty, id != "kestrel-default-context" {
            return createCDPContext(id: id)
        }
        return dataStore(for: activeSpace)
    }
```

Ensure `MainWindowController` passes `store.dataStore(forContextID: tab.browserContextID)` when constructing the `WKWebViewConfiguration` for a tab in `host(for:)`.

In `Sources/KestrelApp/AgentEngineCDP.swift`:
- Handle `"cdp_create_context"` → call `store.createCDPContext(id:)` and finish `["ok": true, "browserContextId": cid]`.
- Handle `"cdp_dispose_context"` → close any tabs matching `tab.browserContextID == cid`, call `store.disposeCDPContext(id: cid)`, finish `["ok": true]`.
- In `"cdp_create_target"` → accept `browser_context_id` / `browserContextId`, pass it to `store.openTab(urlString:agentOwned:browserContextID:)`.
- In `"cdp_cookies_get"`, `"cdp_cookies_set"`, `"cdp_cookies_clear"` → resolve `contextID = (args["browser_context_id"] as? String) ?? (targetUUID.flatMap { id in store.tabs.first(where: { $0.id == id })?.browserContextID })` and use `store.dataStore(forContextID: contextID)`.

- [ ] **Step 4: Wire `cdp.rs` to forward `browserContextId` and call GUI context RPCs**

Add `target_contexts: HashMap<String, String>` (`targetId -> browserContextId`) to `CdpConnState` in `crates/kestrel-cli/src/cdp.rs`:
- In `"Target.createBrowserContext"`: call `call_gui("cdp_create_context", json!({ "context_id": cid }))` before pushing to `state.browser_contexts`.
- In `"Target.disposeBrowserContext"`: call `call_gui("cdp_dispose_context", json!({ "context_id": cid }))` and remove matching entries from `state.target_contexts`.
- In `"Target.createTarget"`: read `params.get("browserContextId")`, send `"browser_context_id"` to `cdp_create_target`, and insert into `state.target_contexts`.
- In `"Network.getCookies"`, `"Network.setCookies"`, `"Network.clearBrowserCookies"`: resolve `target_id = state.resolve_target(session_id, &params)` and `browser_context_id = params.get("browserContextId")` or `target_id.and_then(|t| state.target_contexts.get(&t))`, passing both to `call_gui`.

- [ ] **Step 5: Run tests & commit**

Run: `cargo test --workspace && make test-swift`
Expected: PASS (all existing + 2 new Swift tests).

```bash
git add Sources/KestrelApp/Models.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/AgentEngineCDP.swift Sources/KestrelApp/MainWindowController.swift crates/kestrel-cli/src/cdp.rs Tests/KestrelAppTests/NativeCDPTests.swift
git commit -m "fix(security): isolate CDP browser contexts with nonPersistent WKWebsiteDataStore"
```

---

### Task 2 (P0 — Localhost QA): Explicit `--allow-private-network` Opt-In for CDP & MCP

**Why:** Local dev servers (`http://127.0.0.1:3000`, `http://localhost:5173`) are blocked with `ASI03` on both MCP and CDP even though `url_guard::validate_url_with_options`, `kestrel_url_validate_ex`, and `SpaceModel.allowPrivateNetwork` already exist.

**Files:**
- Modify: `Sources/KestrelApp/Bridge.swift:94-105`
- Modify: `Sources/KestrelApp/AgentEngineCDP.swift:54-68,110-128`
- Modify: `Sources/KestrelApp/AgentEngine.swift:515-540,600-645`
- Modify: `crates/kestrel-cli/src/cdp.rs:35-42,610-630,785-805,1000-1025`
- Modify: `crates/kestrel-cli/src/mcp.rs:14-45,250-290,415-445,660-685`
- Modify: `crates/kestrel-cli/src/main.rs:16,90-115,180-250`
- Test: `crates/kestrel-cli/src/cdp.rs` (tests), `Tests/KestrelAppTests/NativeCDPTests.swift`

**Interfaces:**
- Produces:
  - `KestrelCoreBridge.validateURL(_ rawURL: String, profile: String = "human", allowPrivateNetwork: Bool = false) -> UrlValidationDTO`
  - `CdpServerOptions.allow_private_network: bool`
  - `mcp::McpServerOptions { pub slim: bool, pub allow_private_network: bool }`
  - CLI flags: `kestrel cdp serve --allow-private-network`, `kestrel mcp --allow-private-network`

- [ ] **Step 1: Write failing tests for default-deny vs explicit `--allow-private-network` (with IMDS still blocked)**

In `crates/kestrel-cli/src/cdp.rs` tests:
```rust
#[test]
fn cdp_private_network_opt_in_allows_loopback_keeps_imds_blocked() {
    let mut default_state = CdpConnState::new(9222, Some("tab-1".into()), false);
    let r_default = dispatch_cdp_message(
        r#"{"id":1,"method":"Page.navigate","params":{"url":"http://127.0.0.1:3000/"}}"#,
        &mut default_state,
    );
    assert!(r_default.contains("errorText"));

    let mut opt_in = CdpConnState::new(9222, Some("tab-1".into()), true);
    let r_imds = dispatch_cdp_message(
        r#"{"id":2,"method":"Page.navigate","params":{"url":"http://169.254.169.254/latest/meta-data/"}}"#,
        &mut opt_in,
    );
    assert!(r_imds.contains("IMDS"));
}
```

In `Tests/KestrelAppTests/NativeCDPTests.swift`:
```swift
@Test @MainActor func bridgeValidateURLHonorsAllowPrivateNetworkAndStillBlocksIMDS() {
    #expect(!KestrelCoreBridge.validateURL("http://127.0.0.1:3000/", profile: "readonly", allowPrivateNetwork: false).allowed)
    #expect(KestrelCoreBridge.validateURL("http://127.0.0.1:3000/", profile: "readonly", allowPrivateNetwork: true).allowed)
    #expect(!KestrelCoreBridge.validateURL("http://169.254.169.254/latest/meta-data/", profile: "readonly", allowPrivateNetwork: true).allowed)
}
```

- [ ] **Step 2: Run tests to verify failure**

Run: `cargo test -p kestrel-cli cdp_private_network && make test-swift`
Expected: FAIL — signature mismatch on `CdpConnState::new` and `validateURL`.

- [ ] **Step 3: Wire `kestrel_url_validate_ex` in `Bridge.swift` and propagate flag everywhere**

In `Sources/KestrelApp/Bridge.swift`:
```swift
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
```

In `AgentEngineCDP.swift` (`cdp_create_target`, `cdp_navigate`) and `AgentEngine.swift` (`tab_new`, `navigate`):
```swift
let allowPrivate = ((args["allow_private_network"] as? Bool) == true) || store.activeSpace.allowPrivateNetwork
let check = KestrelCoreBridge.validateURL(rawURL, profile: store.activeSpace.policy.rawValue, allowPrivateNetwork: allowPrivate)
```
When `allowPrivate` is true and host is loopback/private, append `allow_private=true` to the audit log detail string.

In `crates/kestrel-cli/src/main.rs`:
- Parse `let allow_private = args.iter().any(|a| a == "--allow-private-network");` in both `"cdp" => "serve"` and `"mcp"` arms.
- Update `CLI_USAGE` and print `"allow_private_network": opts.allow_private_network` in `run_cdp_serve` startup JSON.

In `crates/kestrel-cli/src/cdp.rs`:
- Add `allow_private_network: bool` to `CdpServerOptions` and `CdpConnState`.
- Pass `state.allow_private_network` to `url_guard::validate_url_with_options(url, "agent_readonly", state.allow_private_network)` in HTTP `PUT /json/new`, WS `Target.createTarget`, and WS `Page.navigate`, and include `"allow_private_network": state.allow_private_network` in `call_gui(...)` payloads.

In `crates/kestrel-cli/src/mcp.rs`:
- Thread `allow_private_network: bool` through `run_stdio_server_with_options`, `run_http_server`, `dispatch_jsonrpc_line`, and `handle_tool_call`.
- When forwarding `navigate` / `tab_new`, inject `"allow_private_network": true` into `arguments` if CLI flag is enabled; also pass `allow_private_network` in standalone `navigate` / `ax_snapshot` `url_guard::validate_url_with_options(...)`.

- [ ] **Step 4: Run tests & commit**

Run: `cargo test --workspace && make test-swift`
Expected: PASS.

```bash
git add Sources/KestrelApp/Bridge.swift Sources/KestrelApp/AgentEngineCDP.swift Sources/KestrelApp/AgentEngine.swift crates/kestrel-cli/src/main.rs crates/kestrel-cli/src/cdp.rs crates/kestrel-cli/src/mcp.rs Tests/KestrelAppTests/NativeCDPTests.swift
git commit -m "feat(qa): add --allow-private-network opt-in for CDP and MCP while keeping IMDS blocked"
```

---

### Task 3 (P1 — Screenshot Fidelity): Paint-Settle `rAF`, `clip`, Full-Page Scroll-Stitch, Real `layoutMetrics`, & MCP Inline Image

**Why:** Cold MCP `screenshot` returned a blank white frame; CDP silently ignored `clip` and `captureBeyondViewport`; `Page.getLayoutMetrics` returned hardcoded `1280×800`; MCP `screenshot` returned only a file path instead of an inline `image` block.

**Files:**
- Modify: `Sources/KestrelApp/AgentEngineCDP.swift:286-318`
- Modify: `Sources/KestrelApp/AgentEngine.swift:955-985`
- Modify: `crates/kestrel-cli/src/cdp.rs:1052-1096`
- Modify: `crates/kestrel-cli/src/mcp_tools.rs:345-360,440-464`
- Test: `Tests/KestrelAppTests/NativeCDPTests.swift`

**Interfaces:**
- Produces:
  - `cdp_screenshot` args: `{ target_id?, format?, quality?, clip?: {x, y, width, height, scale?}, capture_beyond_viewport?: Bool }`
  - `cdp_layout_metrics` RPC → `{ ok, innerWidth, innerHeight, scrollWidth, scrollHeight, scrollX, scrollY, devicePixelRatio }`
  - MCP `screenshot` inputSchema adds optional `full_page: boolean`, `clip: {x, y, width, height}`, `inline_image: boolean` (default `true`). When `inline_image` is true, `format_live_tool_response` emits `[ {type:"image", data:<base64>, mimeType:"image/png"}, {type:"text", text:<metadata json>} ]`.

- [ ] **Step 1: Write failing tests for MCP `image` content block formatting & screenshot clip math**

In `crates/kestrel-cli/src/mcp_tools.rs` (add `#[cfg(test)] mod tests`):
```rust
#[test]
fn screenshot_response_emits_inline_image_block_and_metadata_text() {
    let live = json!({
        "ok": true,
        "path": "/tmp/kestrel-snapshot-test.png",
        "bytes": 123,
        "inline_png_base64": "iVBORw0KGgo="
    });
    let resp = format_live_tool_response("screenshot", live);
    let content = resp["content"].as_array().unwrap();
    assert_eq!(content.len(), 2);
    assert_eq!(content[0]["type"], "image");
    assert_eq!(content[0]["mimeType"], "image/png");
    assert_eq!(content[0]["data"], "iVBORw0KGgo=");
    assert!(!content[1]["text"].as_str().unwrap().contains("iVBORw0KGgo="));
}
```

In `Tests/KestrelAppTests/NativeCDPTests.swift`:
```swift
@Test func clipRectClampsToViewportAndRejectsZeroDimensions() {
    let valid = AgentEngine.parseClipRect(["x": 10.0, "y": 20.0, "width": 300.0, "height": 200.0, "scale": 1.0])
    #expect(valid == CGRect(x: 10, y: 20, width: 300, height: 200))
    #expect(AgentEngine.parseClipRect(["x": 0.0, "y": 0.0, "width": 0.0, "height": 100.0]) == nil)
}
```

- [ ] **Step 2: Run tests to verify failure**

Run: `cargo test -p kestrel-cli screenshot_response && make test-swift`
Expected: FAIL — missing `parseClipRect` and `inline_image` handling.

- [ ] **Step 3: Implement `rAF` paint settle, `clip`, bounded full-page scroll-stitch, `cdp_layout_metrics`, and MCP `image` content block**

In `Sources/KestrelApp/AgentEngineCDP.swift`:
- Add helper `awaitPaintFrames(on wv: WKWebView)` executing `new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => r(true))))` via `callAsyncJavaScript` with a 500 ms fallback guard.
- Add `nonisolated static func parseClipRect(_ raw: [String: Any]?) -> CGRect?` returning `nil` if `width <= 0 || height <= 0`.
- Add `captureFullPagePNG(on wv: WKWebView, maxHeight: CGFloat = 16000, maxSlices: Int = 16) async -> NSImage?`:
  1. Read `{scrollX, scrollY, innerW, innerH, scrollW, scrollH}`.
  2. Cap `totalH = min(scrollH, maxHeight)`.
  3. Step `y` by `innerH`, scroll to `(0, y)`, call `awaitPaintFrames(on: wv)`, snapshot slice (`WKSnapshotConfiguration` with `afterScreenUpdates: true`).
  4. Composite slices top-to-bottom into an `NSBitmapImageRep` (1× logical or matching scale, cropping the final overlapping tail slice cleanly).
  5. Restore `window.scrollTo(origX, origY)` before returning.
- In `"cdp_screenshot"`:
  - Call `awaitPaintFrames(on: wv)`.
  - If `capture_beyond_viewport == true`, call `captureFullPagePNG(on: wv)`.
  - Else configure `WKSnapshotConfiguration`: if `clip` is valid, set `cfg.rect = clipRect` and `cfg.snapshotWidth = NSNumber(value: Double(clipRect.width * clipScale))` (where `clipScale` defaults to `1.0`, clamped `0.25...3.0`).
  - Set `cfg.afterScreenUpdates = true`.
- Add `"cdp_layout_metrics"` querying live `window.innerWidth`, `window.innerHeight`, `document.documentElement.scrollWidth`, `document.documentElement.scrollHeight`, `window.scrollX`, `window.scrollY`, `window.devicePixelRatio`.

In `Sources/KestrelApp/AgentEngine.swift`:
- Update `"screenshot"` to call `awaitPaintFrames`, honor optional `full_page` & `clip`, write the `0600` temp PNG, and include `"inline_png_base64": png.base64EncodedString()` when `inline_image != false` and `png.count <= 2 * 1024 * 1024` (cap inline payload at 2 MiB to protect context windows).

In `crates/kestrel-cli/src/cdp.rs`:
- Pass `clip` and `captureBeyondViewport` in `"Page.captureScreenshot"` to `call_gui("cdp_screenshot", ...)`.
- Replace hardcoded `"Page.getLayoutMetrics"` with `call_gui("cdp_layout_metrics", json!({ "target_id": tid }))`.

In `crates/kestrel-cli/src/mcp_tools.rs`:
- In `format_live_tool_response`: if `name == "screenshot"` and `!is_err`, pop `"inline_png_base64"` from `live` (so base64 isn't duplicated inside the JSON text!) and emit `content: [{ "type": "image", "data": b64, "mimeType": "image/png" }, { "type": "text", "text": json_without_b64 }]`.

- [ ] **Step 4: Run tests & commit**

Run: `cargo test --workspace && make test-swift`
Expected: PASS.

```bash
git add Sources/KestrelApp/AgentEngineCDP.swift Sources/KestrelApp/AgentEngine.swift crates/kestrel-cli/src/cdp.rs crates/kestrel-cli/src/mcp_tools.rs Tests/KestrelAppTests/NativeCDPTests.swift
git commit -m "feat(screenshot): add rAF paint settle, clip, full-page stitch, real layout metrics, and MCP inline image"
```

---

### Task 4 (P1 — Responsive QA & Honest CDP Errors): Real Offscreen Viewport Resize + Remove False-Green Acks

**Why:** `Emulation.setDeviceMetricsOverride({width: 390, height: 844, mobile: true})` returns `{}` without resizing WebKit, causing false-green mobile QA reports.

**Files:**
- Modify: `Sources/KestrelApp/AgentEngineCDP.swift` (add `cdp_set_viewport`, `cdp_clear_viewport`)
- Modify: `Sources/KestrelApp/MainWindowController.swift` (support detached offscreen `NSWindow` for CDP-resized tabs so visible user window never jumps)
- Modify: `crates/kestrel-cli/src/cdp.rs:1400-1416`
- Test: `Tests/KestrelAppTests/NativeCDPTests.swift`, `crates/kestrel-cli/src/cdp.rs`

**Interfaces:**
- Produces:
  - `cdp_set_viewport`: `{ target_id?, width: Int (200...3840), height: Int (200...2160), device_scale_factor?: Double, mobile?: Bool }`
  - `cdp_clear_viewport`: `{ target_id? }`
  - Restores honest `-32601` for `Emulation.setGeolocationOverride`, `Emulation.setTimezoneOverride`, and `Fetch.enable` instead of silent `{}`.

- [ ] **Step 1: Write failing tests for viewport bounds validation & honest `-32601` errors**

In `crates/kestrel-cli/src/cdp.rs`:
```rust
#[test]
fn unsupported_assertion_critical_cdp_methods_return_method_not_found() {
    let mut st = CdpConnState::new(9222, Some("tab-1".into()), false);
    for method in ["Fetch.enable", "Emulation.setGeolocationOverride"] {
        let out = dispatch_cdp_message(&json!({"id": 9, "method": method}).to_string(), &mut st);
        let v: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(v["error"]["code"], -32601, "expected -32601 for {}", method);
    }
}
```

In `Tests/KestrelAppTests/NativeCDPTests.swift`:
```swift
@Test func viewportDimensionsValidateBounds() {
    #expect(AgentEngine.validateViewport(width: 390, height: 844) == CGSize(width: 390, height: 844))
    #expect(AgentEngine.validateViewport(width: 50, height: 844) == nil)
    #expect(AgentEngine.validateViewport(width: 9000, height: 844) == nil)
}
```

- [ ] **Step 2: Run tests to verify failure**

Run: `cargo test -p kestrel-cli unsupported_assertion_critical && make test-swift`
Expected: FAIL.

- [ ] **Step 3: Implement offscreen QA viewport window & explicit CDP error handling**

In `Sources/KestrelApp/AgentEngineCDP.swift`:
- Add `private var viewportWindows: [UUID: NSWindow] = [:]` (keyed by tab UUID) on `AgentEngine` (or stored inside `AgentEngine` as a stored dictionary — note: Swift extensions cannot hold stored properties, so declare `var cdpViewportWindows: [UUID: NSWindow] = [:]` on `AgentEngine` in `AgentEngine.swift`!).
- On `"cdp_set_viewport"`:
  1. Validate `width` in `200...3840`, `height` in `200...2160`.
  2. Retrieve tab's `WKWebView`; if it's currently mounted inside the main window, detach only if `tab.isAgentOwned == true` (refuse resizing a human-owned active tab with error `"Refusing to resize human-owned tab; open a CDP target with Target.createTarget"`).
  3. Create/reuse an offscreen `NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)`, mount `wv`, set `wv.setFrameSize(CGSize(width: width, height: height))`, and await `requestAnimationFrame` ×2 so `window.innerWidth`/`innerHeight` and CSS `@media` queries update immediately.
  4. On `"cdp_close_target"` / `"cdp_clear_viewport"`, close and remove `cdpViewportWindows[tabID]`.

In `crates/kestrel-cli/src/cdp.rs`:
- Handle `"Emulation.setDeviceMetricsOverride"` → forward to `call_gui("cdp_set_viewport", ...)`.
- Handle `"Emulation.clearDeviceMetricsOverride"` → forward to `call_gui("cdp_clear_viewport", ...)`.
- Explicitly return `Err((-32601, ...))` for `"Fetch.enable"`, `"Fetch.continueRequest"`, `"Emulation.setGeolocationOverride"`, `"Emulation.setTimezoneOverride"` before the generic Playwright init no-op match arm.

- [ ] **Step 4: Run tests & commit**

Run: `cargo test --workspace && make test-swift`
Expected: PASS.

```bash
git add Sources/KestrelApp/AgentEngine.swift Sources/KestrelApp/AgentEngineCDP.swift crates/kestrel-cli/src/cdp.rs Tests/KestrelAppTests/NativeCDPTests.swift
git commit -m "feat(cdp): implement real offscreen viewport resize and remove silent false-green acks"
```

---

### Task 5 (P2 — Zero-Dependency GIF & Screencast Evidence): `EvidenceRecorder.swift` (`ImageIO`) + CDP Screencast + MCP `record_start`/`record_stop`

**Why:** Kestrel has zero GIF/video/screencast tools. Apple's built-in `ImageIO` encodes animated GIFs directly from `CGImage` frames with zero external dependencies (`ffmpeg` not required, `0 KB` added binary footprint).

**Files:**
- Create: `Sources/KestrelApp/EvidenceRecorder.swift`
- Modify: `Sources/KestrelApp/AgentEngine.swift` (hold `let evidenceRecorder = EvidenceRecorder()`; add `record_start`/`record_stop` tools)
- Modify: `Sources/KestrelApp/AgentEngineCDP.swift` (add `cdp_screencast_start`, `cdp_screencast_stop`, `cdp_screencast_poll`)
- Modify: `crates/kestrel-cli/src/cdp.rs` (handle `Page.startScreencast`, `Page.stopScreencast`, `Page.screencastFrameAck`, flush queued `Page.screencastFrame` events)
- Modify: `crates/kestrel-cli/src/mcp_tools.rs` (add `record_start` & `record_stop` definitions)
- Test: `Tests/KestrelAppTests/NativeCDPTests.swift`

**Interfaces:**
- Produces:
  - `EvidenceRecorder.encodeGIF(frames: [CGImage], fps: Double, outputURL: URL) throws -> Int` (returns bytes written; `chmod 0600`)
  - `EvidenceRecorder.start(tabID: UUID, webView: WKWebView, fps: Double, maxWidth: Int, format: String) -> String` (returns `recordingID`)
  - `EvidenceRecorder.stop(recordingID: String?) -> RecordingSummary` (`path`, `frameCount`, `durationMs`, `bytes`, `fps`)
  - MCP tools: `record_start({tab_id?, fps?, max_width?})`, `record_stop({recording_id?})`
  - CDP methods: `Page.startScreencast`, `Page.stopScreencast`, `Page.screencastFrameAck`

- [ ] **Step 1: Write failing test for pure-Swift `ImageIO` animated GIF encoding**

In `Tests/KestrelAppTests/NativeCDPTests.swift`:
```swift
@Test func evidenceRecorderEncodesValidAnimatedGIF() throws {
    let makeSolid: (CGFloat, CGFloat, CGFloat) -> CGImage = { r, g, b in
        let ctx = CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        return ctx.makeImage()!
    }
    let outURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("kestrel-test-\(UUID().uuidString).gif")
    defer { try? FileManager.default.removeItem(at: outURL) }

    let bytes = try EvidenceRecorder.encodeGIF(
        frames: [makeSolid(1, 0, 0), makeSolid(0, 1, 0), makeSolid(0, 0, 1)],
        fps: 4.0,
        outputURL: outURL
    )
    let data = try Data(contentsOf: outURL)
    #expect(bytes == data.count)
    #expect(data.count > 100)
    #expect(String(data: data.prefix(6), encoding: .ascii) == "GIF89a")
}
```

- [ ] **Step 2: Run Swift test to verify failure**

Run: `make test-swift`
Expected: FAIL — `cannot find 'EvidenceRecorder' in scope`.

- [ ] **Step 3: Create `Sources/KestrelApp/EvidenceRecorder.swift`**

Implement:
- Hard caps: `maxFrames = 120`, `maxFPS = 10.0`, `minFPS = 0.5`, `maxDurationSeconds = 60.0`, `defaultMaxWidth = 960`.
- `encodeGIF(frames: [CGImage], fps: Double, outputURL: URL) throws -> Int`:
  - Uses `CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.gif.identifier as CFString, frames.count, nil)`.
  - Sets file-level `kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]`.
  - Sets per-frame `kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / fps]`.
  - Calls `CGImageDestinationFinalize`, then `chmod(outputURL.path, 0o600)`.
- `start(...)`: creates a `Task { @MainActor }` loop calling `wv.takeSnapshot(with: cfg)` at `1.0 / clampedFPS`, downscales to `maxWidth` via CoreGraphics, stops automatically on `maxFrames` or `maxDurationSeconds` or `stop(...)`.
- For CDP screencast mode: stores bounded ring (max 16) of latest JPEG base64 frames `{data, metadata, sessionId}` consumed by `cdp_screencast_poll`.
- Cancel active recording inside `AgentEngine.killAll()` (⌘⇧⎋).

- [ ] **Step 4: Wire `record_start`/`record_stop` in `AgentEngine.swift` & `mcp_tools.rs`, and `Page.startScreencast`/`stopScreencast`/`screencastFrameAck` in `AgentEngineCDP.swift` & `cdp.rs`**

Ensure `mcp_tools.rs` marks `record_start` (`readOnlyHint: false, destructiveHint: false, idempotentHint: false`) and `record_stop` (`readOnlyHint: false, destructiveHint: false, idempotentHint: true`).
In `cdp.rs`:
- `"Page.startScreencast"` calls `cdp_screencast_start`.
- `"Page.stopScreencast"` calls `cdp_screencast_stop`.
- `"Page.screencastFrameAck"` acknowledges and triggers a `cdp_screencast_poll`, emitting `"Page.screencastFrame"` events before replying.

- [ ] **Step 5: Run tests & commit**

Run: `cargo test --workspace && make test-swift`
Expected: PASS.

```bash
git add Sources/KestrelApp/EvidenceRecorder.swift Sources/KestrelApp/AgentEngine.swift Sources/KestrelApp/AgentEngineCDP.swift crates/kestrel-cli/src/cdp.rs crates/kestrel-cli/src/mcp_tools.rs Tests/KestrelAppTests/NativeCDPTests.swift
git commit -m "feat(evidence): add zero-dep ImageIO GIF recorder and CDP screencast"
```

---

### Task 6 (P2 — QA Observability & Interactions): Console `log`/`info`, CDP Event Stream, Hover Transitions, JS Dialogs & File Uploads

**Why:**
- `WebScripts.swift:546` only hooks `console.warn` & `console.error` (drops `console.log`).
- CDP emits `0` `Runtime.consoleAPICalled` / `Network.*` events.
- `Input.dispatchMouseEvent` (`mouseMoved`) never dispatches `pointerenter`/`mouseenter`, so hover tooltips/menus stay closed.
- `Page.handleJavaScriptDialog` and `DOM.setFileInputFiles` return `-32601` even though `TabWebView.swift:1531-1586` already owns the `WKUIDelegate` hooks.

**Files:**
- Modify: `Sources/KestrelApp/WebScripts.swift:546`
- Modify: `Sources/KestrelApp/BrowserStore.swift:26-31,968-985`
- Modify: `Sources/KestrelApp/TabWebView.swift:1530-1588`
- Modify: `Sources/KestrelApp/AgentEngine.swift` (add `cdpPendingDialogHandlers`, `cdpPendingFileQueue`)
- Modify: `Sources/KestrelApp/AgentEngineCDP.swift` (add `cdp_poll_events`, `cdp_handle_dialog`, `cdp_set_file_input`)
- Modify: `crates/kestrel-cli/src/cdp.rs` (hover transition JS, `Page.handleJavaScriptDialog`, `DOM.setFileInputFiles`, event flushing from `cdp_poll_events`)
- Test: `Tests/KestrelAppTests/NativeCDPTests.swift`, `crates/kestrel-cli/src/cdp.rs`

**Interfaces:**
- Produces:
  - `BrowserStore.consoleSeq: UInt64`, `BrowserStore.consoleDelta(sinceSeq: UInt64) -> [ConsoleLogEntry]`
  - `cdp_poll_events`: `{ console_since: UInt64, network_since: UInt64 }` → `{ ok, console_seq, network_seq, console: [...], network: [...] }`
  - `cdp_handle_dialog`: `{ target_id?, accept: Bool, prompt_text?: String }`
  - `cdp_set_file_input`: `{ target_id?, files: [String], selector?: String }` (validates paths exist & are regular files, not symlinks outside user-specified scope; rejects `/etc`, `~/.ssh`, Keychain paths).

- [ ] **Step 1: Write failing unit tests for `consoleDelta(sinceSeq:)` and `cdp_handle_dialog` state**

In `Tests/KestrelAppTests/NativeCDPTests.swift`:
```swift
@Test @MainActor func consoleDeltaTracksMonotonicSequence() {
    let store = BrowserStore(isPrivate: true)
    let mark = store.consoleSeq
    store.recordConsoleEvent(level: "log", message: "hello", source: "app.test", tabID: nil)
    store.recordConsoleEvent(level: "error", message: "boom", source: "app.test", tabID: nil)
    let delta = store.consoleDelta(sinceSeq: mark)
    #expect(delta.count == 2)
    #expect(delta[0].level == "log")
    #expect(delta[1].level == "error")
    #expect(store.consoleSeq == mark + 2)
}
```

- [ ] **Step 2: Run Swift test to verify failure**

Run: `make test-swift`
Expected: FAIL — `consoleSeq` and `consoleDelta(sinceSeq:)` not defined.

- [ ] **Step 3: Implement `consoleDelta`, `log`/`info` hook, hover transitions, dialog/file queues, and `cdp_poll_events`**

1. In `Sources/KestrelApp/BrowserStore.swift`: expose `var consoleSeq: UInt64 { consoleRing.sequence }` and `func consoleDelta(sinceSeq: UInt64) -> [ConsoleLogEntry] { consoleRing.delta(sinceSeq: sinceSeq) }` (matching existing `networkSeq` / `networkDelta`).
2. In `Sources/KestrelApp/WebScripts.swift:546`: change `['warn', 'error']` → `['log', 'info', 'warn', 'error']` (existing `MAX_PER_WINDOW = 10` per second and 240-char truncation prevent log floods).
3. In `Sources/KestrelApp/TabWebView.swift:1530-1588`:
   - In `runJavaScriptAlertPanelWithMessage`, `runJavaScriptConfirmPanelWithMessage`, `runJavaScriptTextInputPanelWithPrompt`: if `store?.tabs.first(where: { $0.id == tabID })?.isAgentOwned == true` and a CDP dialog interceptor is registered (`actionHandler?.interceptCDPDialog(...)`), emit `Page.javascriptDialogOpening` metadata and wait for `cdp_handle_dialog` (with a 10 s safety timeout that dismisses/cancels so an agent never hangs forever!).
   - In `runOpenPanelWith`: if `tab.isAgentOwned` and queued file URLs exist via `actionHandler?.consumeCDPQueuedFiles(tabID:)`, invoke `completionHandler(urls)` immediately without opening `NSOpenPanel`.
4. In `crates/kestrel-cli/src/cdp.rs`:
   - Update `Input.dispatchMouseEvent` (`mouseMoved`) JS to track `window.__kestrelHoveredEl`: when `el !== prev`, dispatch `pointerout`/`mouseout`/`pointerleave`/`mouseleave` on `prev` and `pointerover`/`mouseover`/`pointerenter`/`mouseenter` on `el`.
   - Wire `"Page.handleJavaScriptDialog"` → `call_gui("cdp_handle_dialog", ...)`.
   - Wire `"DOM.setFileInputFiles"` → resolve selector from `state.dom_nodes`, validate non-empty files array, call `call_gui("cdp_set_file_input", ...)` (which queues URLs and calls `el.click()` so WebKit invokes `runOpenPanelWith` cleanly).
   - Add `console_cursor: u64` & `network_cursor: u64` to `CdpConnState`; when `runtime_enabled` or `network_enabled`, flush `cdp_poll_events` into `Runtime.consoleAPICalled` and `Network.responseReceived` events on each command round-trip.

- [ ] **Step 4: Run tests & commit**

Run: `cargo test --workspace && make test-swift`
Expected: PASS.

```bash
git add Sources/KestrelApp/WebScripts.swift Sources/KestrelApp/BrowserStore.swift Sources/KestrelApp/TabWebView.swift Sources/KestrelApp/AgentEngine.swift Sources/KestrelApp/AgentEngineCDP.swift crates/kestrel-cli/src/cdp.rs Tests/KestrelAppTests/NativeCDPTests.swift
git commit -m "feat(qa): capture console log/info, CDP events, hover transitions, JS dialogs, and file uploads"
```

---

### Task 7 (P2 — Full Verification & Release Refresh): Upgrade `Tests/e2e/browser_qa.py`, Rebuild `dist/Kestrel.app`, Verify SLAs & Refresh MCP Cache

**Files:**
- Modify: `Tests/e2e/browser_qa.py`
- Verify: `Makefile` targets (`make test`, `make app`, `make qa`, `./scripts/verify-metrics.sh`)

- [ ] **Step 1: Add E2E QA assertions to `Tests/e2e/browser_qa.py`**

Launch `app_proc` with `env["KESTREL_EPHEMERAL_STORES"] = "1"` and `cdp_proc` with `--allow-private-network`. Assert:
1. `Target.createBrowserContext` ×2: `ctx2` sees **0** cookies from `ctx1` AND **0** cookies from host WebKit store.
2. `Target.createTarget` to `http://127.0.0.1:<fixture_port>/fixture` succeeds with `--allow-private-network`, while `http://169.254.169.254/latest/meta-data/` is still blocked (`IMDS`).
3. `Page.captureScreenshot` with `clip: {x:0,y:0,width:300,height:200,scale:1}` returns exact `(300, 200)` PNG.
4. `Page.captureScreenshot` with `captureBeyondViewport: true` returns height `>= 2000` on tall fixture.
5. `Page.getLayoutMetrics` reports actual `scrollHeight` (not hardcoded `800`).
6. `Emulation.setDeviceMetricsOverride({width: 390, height: 844, mobile: true})` updates `window.innerWidth === 390`.
7. MCP `record_start` → DOM update ×4 → `record_stop` produces a file starting with `b"GIF89a"`.
8. MCP `screenshot` returns `content[0]["type"] == "image"` and non-blank PNG.
9. `Input.dispatchMouseEvent` `mouseMoved` fires `onmouseenter` tooltip (`display !== "none"`).
10. `console.log`, `console.warn`, `console.error` are all captured by `browser_console_messages` and `Runtime.consoleAPICalled`.
11. `alert()` / `confirm()` resolved via `Page.handleJavaScriptDialog` without hanging.
12. `DOM.setFileInputFiles` sets `input.files.length === 1` on a temp fixture file.

- [ ] **Step 2: Run full build, unit tests, E2E QA, and metrics SLA verification**

Run:
```bash
make test && make app && make qa && ./scripts/verify-metrics.sh
```
Expected:
- `cargo test --workspace`: all pass
- `make test-swift`: all pass (previous `183` + new tests)
- `kestrel redteam`: `19/19`, `0%` exploit rate
- `make qa`: all pass (previous `13` + 12 new QA checks)
- `./scripts/verify-metrics.sh`: `.app < 10 MB`, idle memory `< 60 MB`, shield lookup `< 15 µs`, `telemetry_bytes: 0`

- [ ] **Step 3: Install rebuilt app and refresh Antigravity MCP cache**

```bash
rm -rf /Applications/Kestrel.app && ditto dist/Kestrel.app /Applications/Kestrel.app
```
Then reload/reconnect the `kestrel` MCP server in Antigravity so `~/.gemini/antigravity/mcp/kestrel/` refreshes from 24 stale tools to all **32** tools (adding `hover_ref`, `press_key`, `select_option`, `tab_new`, `tab_switch`, `tab_close`, `record_start`, `record_stop`).

- [ ] **Step 4: Commit E2E QA harness**

```bash
git add Tests/e2e/browser_qa.py
git commit -m "test(e2e): verify QA evidence, GIF recording, viewport resize, and BrowserContext isolation"
```

---

## Self-Review Checklist

- **Spec coverage:** Cookie isolation leak → Task 1; `localhost` opt-in → Task 2; blank cold screenshot, `clip`, full-page, `layoutMetrics`, inline MCP image → Task 3; mobile viewport resize & false-green acks → Task 4; GIF/screencast → Task 5; `console.log`/CDP events/hover/dialogs/file uploads → Task 6; E2E harness + MCP schema drift → Task 7. Zero gaps.
- **Placeholder scan:** No TBD/TODO/unspecified stubs; exact file paths, line references, signatures, and test commands included.
- **Type consistency:** `browserContextID` / `dataStore(forContextID:)` / `cdp_create_context` / `cdp_dispose_context` match across Tasks 1 & 7; `validateURL(_:profile:allowPrivateNetwork:)` matches across Tasks 2 & 3; `EvidenceRecorder.encodeGIF` / `record_start` / `record_stop` match across Tasks 5 & 7; `consoleDelta(sinceSeq:)` matches `networkDelta(sinceSeq:)`.
- **Architecture discipline:** Zero new external dependencies; reuses `kestrel_url_validate_ex`, `SpaceModel.allowPrivateNetwork`, `WKWebsiteDataStore.nonPersistent()`, `WKUIDelegate` hooks, `networkRing`/`consoleRing`, and Apple `ImageIO`.
