//! Native Kestrel Chrome DevTools Protocol (CDP) server backed by Kestrel's own WKWebView tabs
//! over the existing 0600 Unix `mcp.sock` bridge.
//!
//! Zero external browser engines. Zero Obscura install. Zero V8 bloat.
//! Point Playwright (`chromium.connectOverCDP`) or Puppeteer (`puppeteer.connect`) directly at:
//!   ws://127.0.0.1:<port>/devtools/browser

use crate::mcp::{self, ForwardResult};
use crate::core_ffi::{camel, url_guard};
use crate::{util, ws};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;
use uuid::Uuid;

const MAX_CDP_CONNS: usize = 16;
const MAX_DOM_NODES: usize = 512;
const MAX_PRELOAD_SCRIPTS: usize = 64;
const MAX_PRELOAD_TOTAL_BYTES: usize = 512 * 1024;
const CDP_THREAD_STACK_BYTES: usize = 2 * 1024 * 1024;
const DEFAULT_CONTEXT_ID: &str = "kestrel-default-context";

struct ConnGuard(Arc<std::sync::atomic::AtomicUsize>);
impl Drop for ConnGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
    }
}

#[derive(Clone)]
pub struct CdpServerOptions {
    pub port: u16,
    pub bearer_token: Option<String>,
    pub allowed_origins: Vec<String>,
    pub allow_private_network: bool,
}

/// Per-connection CDP state tracking flat `sessionId` mappings, target URLs, and DOM node refs.
struct CdpConnState {
    bound_port: u16,
    default_target_id: Option<String>,
    allow_private_network: bool,
    sessions: HashMap<String, String>, // sessionId -> targetId
    target_urls: HashMap<String, String>, // targetId -> last known URL
    target_contexts: HashMap<String, String>, // targetId -> browserContextId
    auto_attach: bool,
    discover_targets: bool,
    lifecycle_enabled: bool,
    page_enabled: bool,
    runtime_enabled: bool,
    network_enabled: bool,
    target_console_cursors: HashMap<String, u64>,
    target_network_cursors: HashMap<String, u64>,
    browser_contexts: Vec<String>,
    next_node_id: u64,
    dom_nodes: std::collections::BTreeMap<u64, String>, // nodeId -> CSS selector expression in page
    dom_node_selectors: std::collections::BTreeMap<u64, (String, usize)>, // nodeId -> (selector, index)
    next_loader_id: u64,
    next_request_id: u64,
    next_script_id: u64,
    preload_scripts: Vec<(String, String)>, // (identifier, source)
    next_ctx_id: u64,
    out_events: Vec<Value>,
}

impl CdpConnState {
    fn new(bound_port: u16, default_target_id: Option<String>, allow_private_network: bool) -> Self {
        Self {
            bound_port,
            default_target_id,
            allow_private_network,
            sessions: HashMap::new(),
            target_urls: HashMap::new(),
            target_contexts: HashMap::new(),
            auto_attach: false,
            discover_targets: false,
            lifecycle_enabled: false,
            page_enabled: false,
            runtime_enabled: false,
            network_enabled: false,
            target_console_cursors: HashMap::new(),
            target_network_cursors: HashMap::new(),
            browser_contexts: vec![DEFAULT_CONTEXT_ID.to_string()],
            next_node_id: 2,
            dom_nodes: std::collections::BTreeMap::new(),
            dom_node_selectors: std::collections::BTreeMap::new(),
            next_loader_id: 1,
            next_request_id: 1,
            next_script_id: 1,
            preload_scripts: Vec::new(),
            next_ctx_id: 2,
            out_events: Vec::new(),
        }
    }

    fn alloc_loader_id(&mut self) -> String {
        let id = format!("kestrel-loader-{}", self.next_loader_id);
        self.next_loader_id += 1;
        id
    }

    fn alloc_request_id(&mut self) -> String {
        let id = format!("kestrel-req-{}", self.next_request_id);
        self.next_request_id += 1;
        id
    }

    fn clear_dom_nodes(&mut self) {
        self.dom_nodes.clear();
        self.dom_node_selectors.clear();
    }

    fn insert_dom_node(&mut self, expr: String) -> u64 {
        if self.dom_nodes.len() >= MAX_DOM_NODES {
            if let Some((evicted, _)) = self.dom_nodes.pop_first() {
                self.dom_node_selectors.remove(&evicted);
            }
        }
        let nid = self.next_node_id;
        self.next_node_id += 1;
        self.dom_nodes.insert(nid, expr);
        nid
    }

    fn insert_dom_node_with_selector(&mut self, expr: String, selector: String, index: usize) -> u64 {
        let nid = self.insert_dom_node(expr);
        self.dom_node_selectors.insert(nid, (selector, index));
        nid
    }

    fn resolve_target(&self, session_id: Option<&str>, params: &Value) -> Option<String> {
        if let Some(tid) = params.get("targetId").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            return Some(tid.to_string());
        }
        if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
            if let Some(tid) = self.sessions.get(sid) {
                return Some(tid.clone());
            }
        }
        self.default_target_id.clone()
    }

    fn context_for_target(&self, target_id: &str) -> &str {
        self.target_contexts
            .get(target_id)
            .map(String::as_str)
            .unwrap_or(DEFAULT_CONTEXT_ID)
    }

    fn validate_context_id(&self, raw: Option<&str>) -> Result<Option<String>, (i64, String)> {
        let Some(raw_str) = raw else {
            return Ok(None);
        };
        let trimmed = raw_str.trim();
        if trimmed.is_empty() {
            return Ok(None);
        }
        if trimmed != DEFAULT_CONTEXT_ID && !self.browser_contexts.iter().any(|c| c == trimmed) {
            return Err((-32000, format!("Browser context not found: {trimmed}")));
        }
        Ok(Some(trimmed.to_string()))
    }

    fn resolve_target_and_context(
        &self,
        session_id: Option<&str>,
        params: &Value,
    ) -> Result<(Option<String>, Option<String>), (i64, String)> {
        let tid = self.resolve_target(session_id, params);
        let explicit = self.validate_context_id(params.get("browserContextId").and_then(Value::as_str))?;
        let cid = match explicit {
            Some(c) => Some(c),
            None => match tid.as_ref().and_then(|t| self.target_contexts.get(t)) {
                Some(mapped) => self.validate_context_id(Some(mapped.as_str()))?,
                None => None,
            },
        };
        Ok((tid, cid))
    }

    fn dispose_context_state(&mut self, cid: &str) {
        self.browser_contexts.retain(|c| c != cid);
        let removed_targets: Vec<String> = self
            .target_contexts
            .iter()
            .filter(|(_, v)| v.as_str() == cid)
            .map(|(k, _)| k.clone())
            .collect();
        let mut cleared_default = false;
        for tid in removed_targets {
            self.target_contexts.remove(&tid);
            let detached: Vec<String> = self
                .sessions
                .iter()
                .filter(|(_, v)| v.as_str() == tid)
                .map(|(sid, _)| sid.clone())
                .collect();
            self.sessions.retain(|_, v| v != &tid);
            self.target_urls.remove(&tid);
            self.target_console_cursors.remove(&tid);
            self.target_network_cursors.remove(&tid);
            if self.default_target_id.as_deref() == Some(tid.as_str()) {
                self.default_target_id = None;
                cleared_default = true;
            }
            for sid in detached {
                self.emit(
                    "Target.detachedFromTarget",
                    json!({ "sessionId": sid, "targetId": tid }),
                    None,
                );
            }
            self.emit("Target.targetDestroyed", json!({ "targetId": tid }), None);
        }
        if cleared_default {
            self.clear_dom_nodes();
        }
    }

    fn ensure_session_for(&mut self, target_id: &str) -> String {
        if let Some((sid, _)) = self.sessions.iter().find(|(_, tid)| tid.as_str() == target_id) {
            return sid.clone();
        }
        let sid = format!("kestrel-session-{}", Uuid::new_v4().simple());
        self.sessions.insert(sid.clone(), target_id.to_string());
        sid
    }

    fn emit(&mut self, method: &str, params: Value, session_id: Option<&str>) {
        let mut ev = json!({
            "method": method,
            "params": params
        });
        if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
            if let Some(obj) = ev.as_object_mut() {
                obj.insert("sessionId".into(), json!(sid));
            }
        }
        self.out_events.push(ev);
    }

    fn emit_lifecycle(&mut self, target_id: &str, url: &str, session_id: Option<&str>) {
        let loader_id = self.alloc_loader_id();
        self.emit_lifecycle_with_loader(target_id, url, session_id, &loader_id);
    }

    fn emit_lifecycle_with_loader(
        &mut self,
        target_id: &str,
        url: &str,
        session_id: Option<&str>,
        loader_id: &str,
    ) {
        self.target_urls.insert(target_id.to_string(), url.to_string());
        self.emit(
            "Page.frameStartedLoading",
            json!({ "frameId": target_id }),
            session_id,
        );
        self.emit(
            "Page.frameNavigated",
            json!({
                "frame": {
                    "id": target_id,
                    "loaderId": loader_id,
                    "url": url,
                    "domainAndRegistry": "",
                    "securityOrigin": origin_of(url),
                    "mimeType": "text/html",
                    "adFrameStatus": { "adFrameType": "none" },
                    "secureContextType": if url.starts_with("https://") { "Secure" } else { "InsecureScheme" },
                    "crossOriginIsolatedContextType": "NotIsolated",
                    "gatedAPIFeatures": []
                },
                "type": "Navigation"
            }),
            session_id,
        );
        self.emit("Page.domContentEventFired", json!({ "timestamp": now_secs() }), session_id);
        self.emit("Page.loadEventFired", json!({ "timestamp": now_secs() }), session_id);
        if self.lifecycle_enabled {
            for name in ["init", "commit", "DOMContentLoaded", "load", "networkAlmostIdle", "networkIdle"] {
                self.emit(
                    "Page.lifecycleEvent",
                    json!({
                        "frameId": target_id,
                        "loaderId": loader_id,
                        "name": name,
                        "timestamp": now_secs()
                    }),
                    session_id,
                );
            }
        }
    }
}

fn origin_of(url: &str) -> String {
    let trimmed = url.trim();
    let Some((scheme, rest)) = trimmed.split_once("://") else {
        return "://".to_string();
    };
    let lower = scheme.to_ascii_lowercase();
    if lower != "http" && lower != "https" {
        return "://".to_string();
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() {
        "://".to_string()
    } else {
        format!("{}://{}", lower, authority)
    }
}

fn now_secs() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn percent_decode_query_url(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push(((h << 4) | l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
}

fn is_loopback_host(host: Option<&str>, expected_port: u16) -> bool {
    util::is_valid_loopback_host(host, expected_port)
}

fn is_allowed_origin(origin: Option<&str>, allowlist: &[String]) -> bool {
    util::is_allowed_origin(origin, allowlist)
}

fn verify_bearer(head: &util::HttpRequestHead, expected: Option<&str>) -> bool {
    let Some(exp) = expected.filter(|s| s.len() >= 32) else {
        return expected.is_none();
    };
    let presented = head
        .header("authorization")
        .and_then(|val| val.strip_prefix("Bearer ").or_else(|| val.strip_prefix("bearer ")))
        .map(str::trim)
        .unwrap_or("");
    !presented.is_empty() && util::constant_time_eq(presented.as_bytes(), exp.as_bytes())
}

fn write_json(stream: &mut TcpStream, status: &str, body: &Value) {
    let payload = serde_json::to_string(body).unwrap_or_else(|_| "{}".into());
    let resp = format!(
        "HTTP/1.1 {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n{}",
        status,
        payload.len(),
        payload
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}

fn write_empty(stream: &mut TcpStream, status: &str) {
    let resp = format!(
        "HTTP/1.1 {}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        status
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}

fn strip_query(target: &str) -> &str {
    target.split('?').next().unwrap_or(target)
}

fn query_string(target: &str) -> &str {
    target.split_once('?').map(|(_, q)| q).unwrap_or("")
}

fn call_gui(tool: &str, arguments: Value) -> Result<Value, String> {
    let req = json!({
        "tool": tool,
        "arguments": arguments
    });
    match mcp::try_forward_to_app(req) {
        ForwardResult::Response(val) => {
            if val.get("ok").and_then(Value::as_bool) == Some(false) {
                let err = val
                    .get("error")
                    .or_else(|| val.get("reason"))
                    .and_then(Value::as_str)
                    .unwrap_or("Kestrel GUI tool error");
                Err(err.to_string())
            } else {
                Ok(val)
            }
        }
        ForwardResult::TimedOut(msg) | ForwardResult::Failed(msg) => Err(msg),
        ForwardResult::NotRunning => Err(
            "Kestrel app is not running (mcp.sock unavailable). Launch Kestrel first (`open -a Kestrel`)."
                .into(),
        ),
    }
}

fn browser_version_json(bound_port: u16) -> Value {
    json!({
        "Browser": format!("Kestrel/{} (WebKit)", env!("CARGO_PKG_VERSION")),
        "Protocol-Version": "1.3",
        "User-Agent": format!("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Kestrel/{}", env!("CARGO_PKG_VERSION")),
        "V8-Version": "0.0.0-webkit",
        "WebKit-Version": "605.1.15",
        "webSocketDebuggerUrl": format!("ws://127.0.0.1:{}/devtools/browser", bound_port)
    })
}

fn target_info_json(
    target_id: &str,
    title: &str,
    url: &str,
    attached: bool,
    browser_context_id: &str,
) -> Value {
    json!({
        "targetId": target_id,
        "type": "page",
        "title": title,
        "url": url,
        "attached": attached,
        "canAccessOpener": false,
        "browserContextId": browser_context_id
    })
}

fn http_target_json(bound_port: u16, target_id: &str, title: &str, url: &str) -> Value {
    json!({
        "description": "",
        "devtoolsFrontendUrl": "",
        "id": target_id,
        "targetId": target_id,
        "title": title,
        "type": "page",
        "url": url,
        "webSocketDebuggerUrl": format!("ws://127.0.0.1:{}/devtools/page/{}", bound_port, target_id)
    })
}

fn live_targets() -> Vec<(String, String, String, bool)> {
    let Ok(val) = call_gui("cdp_list_targets", json!({})) else {
        return Vec::new();
    };
    val.get("targets")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|t| {
                    let id = t.get("targetId").and_then(Value::as_str)?.to_string();
                    let title = t.get("title").and_then(Value::as_str).unwrap_or("").to_string();
                    let url = t.get("url").and_then(Value::as_str).unwrap_or("about:blank").to_string();
                    let attached = t.get("attached").and_then(Value::as_bool).unwrap_or(false);
                    Some((id, title, url, attached))
                })
                .collect()
        })
        .unwrap_or_default()
}

pub fn run_cdp_status() {
    let gui_live = mcp::is_socket_live();
    let targets = if gui_live { live_targets().len() } else { 0 };
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "name": "Kestrel Native CDP",
            "version": env!("CARGO_PKG_VERSION"),
            "engine": "WKWebView (native system WebKit — zero external install)",
            "protocol": "Chrome DevTools Protocol 1.3",
            "gui_connected": gui_live,
            "open_targets": targets,
            "mcp_socket": mcp::socket_path().to_string_lossy(),
            "endpoint": "ws://127.0.0.1:9222/devtools/browser",
            "telemetry_bytes": 0
        }))
        .unwrap()
    );
}

pub fn run_cdp_serve(opts: CdpServerOptions) -> io::Result<()> {
    let listener = TcpListener::bind(("127.0.0.1", opts.port))?;
    let bound_port = listener.local_addr()?.port();
    let gui_live = mcp::is_socket_live();

    let auth_required = opts.bearer_token.as_ref().is_some_and(|t| t.len() >= 32);
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "protocol": "Kestrel Native CDP (WKWebView + mcp.sock)",
            "http_endpoint": format!("http://127.0.0.1:{}", bound_port),
            "ws_endpoint": format!("ws://127.0.0.1:{}/devtools/browser", bound_port),
            "gui_connected": gui_live,
            "auth_required": auth_required,
            "allow_private_network": opts.allow_private_network,
            "exposure": if auth_required {
                "loopback-only + origin-guard + bearer-auth (ASI07 compliant)"
            } else {
                "loopback-only + origin-guard (no bearer token; pass --require-token or KESTREL_CDP_TOKEN)"
            },
            "playwright": format!("chromium.connectOverCDP('ws://127.0.0.1:{}/devtools/browser')", bound_port),
            "puppeteer": format!("puppeteer.connect({{ browserWSEndpoint: 'ws://127.0.0.1:{}/devtools/browser' }})", bound_port)
        }))
        .unwrap()
    );

    let active_conns = Arc::new(AtomicUsize::new(0));
    let shared_opts = Arc::new(opts);

    for stream in listener.incoming().flatten() {
        if active_conns.fetch_add(1, Ordering::AcqRel) >= MAX_CDP_CONNS {
            active_conns.fetch_sub(1, Ordering::AcqRel);
            let mut s = stream;
            write_empty(&mut s, "503 Service Unavailable");
            continue;
        }
        let o = Arc::clone(&shared_opts);
        let guard = ConnGuard(Arc::clone(&active_conns));
        let mut s_fallback = stream.try_clone().ok();
        let spawned = thread::Builder::new()
            .name("kestrel-cdp".into())
            .stack_size(CDP_THREAD_STACK_BYTES)
            .spawn(move || {
                let _guard = guard;
                handle_client(stream, bound_port, &o);
            });
        if spawned.is_err() {
            if let Some(ref mut s) = s_fallback {
                write_empty(s, "503 Service Unavailable");
            }
        }
    }
    Ok(())
}

fn handle_client(mut stream: TcpStream, bound_port: u16, opts: &CdpServerOptions) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));
    let mut reader = io::BufReader::new(match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });
    let Some(head) = util::parse_http_request_head(&mut reader, 64) else {
        return;
    };

    if head.has_duplicate_security_headers() {
        write_empty(&mut stream, "400 Bad Request");
        return;
    }

    if !is_loopback_host(head.header("host"), bound_port)
        || !is_allowed_origin(head.header("origin"), &opts.allowed_origins)
    {
        write_empty(&mut stream, "403 Forbidden");
        return;
    }

    if !verify_bearer(&head, opts.bearer_token.as_deref()) {
        write_empty(&mut stream, "401 Unauthorized");
        return;
    }

    let path = strip_query(&head.target).to_string();
    let method = head.method.as_str();
    let is_ws = head
        .header("upgrade")
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"));

    if is_ws
        && method == "GET"
        && (path == "/devtools/browser"
            || path.starts_with("/devtools/browser/")
            || path.starts_with("/devtools/page/"))
    {
        let Some(ws_key) = head.header("sec-websocket-key").map(String::from) else {
            write_empty(&mut stream, "400 Bad Request");
            return;
        };
        let default_target = path
            .strip_prefix("/devtools/page/")
            .filter(|s| !s.is_empty())
            .map(String::from);

        let accept = ws::compute_accept_key(&ws_key);
        let resp = format!(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {}\r\n\r\n",
            accept
        );
        if stream.write_all(resp.as_bytes()).is_err() || stream.flush().is_err() {
            return;
        }
        let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
        let mut state = CdpConnState::new(bound_port, default_target, opts.allow_private_network);
        loop {
            match ws::read_server_frame(&mut reader, 8 * 1024 * 1024) {
                Ok(ws::WsMessage::Text(txt)) => {
                    if txt.trim().is_empty() {
                        continue;
                    }
                    let reply = dispatch_cdp_message(&txt, &mut state);
                    // Flush CDP events BEFORE the command reply (matches Chromium: Target.attachedToTarget
                    // and Runtime.executionContextCreated register before the caller's promise resolves).
                    // Reuse the Vec backing buffer and flush once per command.
                    let mut events = std::mem::take(&mut state.out_events);
                    for ev in events.drain(..) {
                        if ws::write_text_unflushed(&mut stream, &ev.to_string(), false).is_err() {
                            return;
                        }
                    }
                    state.out_events = events;
                    if ws::write_text_unflushed(&mut stream, &reply, false).is_err()
                        || stream.flush().is_err()
                    {
                        break;
                    }
                }
                Ok(ws::WsMessage::Ping(p)) => {
                    let _ = ws::write_frame(&mut stream, 0xA, &p, false);
                }
                Ok(ws::WsMessage::Close) | Err(_) => break,
                Ok(ws::WsMessage::Pong(_)) => {}
            }
        }
        return;
    }

    match (method, path.as_str()) {
        ("GET", "/json/version") => {
            write_json(&mut stream, "200 OK", &browser_version_json(bound_port));
        }
        ("GET", "/json/protocol") => {
            write_json(
                &mut stream,
                "200 OK",
                &json!({ "version": { "major": "1", "minor": "3" }, "domains": [] }),
            );
        }
        ("GET", "/json/list") | ("GET", "/json") => {
            let arr: Vec<Value> = live_targets()
                .into_iter()
                .map(|(id, title, url, _)| http_target_json(bound_port, &id, &title, &url))
                .collect();
            write_json(&mut stream, "200 OK", &Value::Array(arr));
        }
        ("PUT", "/json/new") | ("GET", "/json/new") => {
            let qs = query_string(&head.target);
            let decoded_qs = if qs.is_empty() {
                String::new()
            } else {
                percent_decode_query_url(qs)
            };
            let target_url = if decoded_qs.is_empty() { "about:blank" } else { decoded_qs.as_str() };
            let mut used_allow_private = false;
            if target_url != "about:blank" {
                let guard = url_guard::validate_url_with_options(target_url, "agent_readonly", opts.allow_private_network);
                if !guard.allowed {
                    let reason = guard.reason.unwrap_or_else(|| "Blocked by Kestrel URL Guard".into());
                    let _ = camel::audit_append("cdp", "http", "create_target", target_url, "blocked", &reason);
                    write_json(&mut stream, "403 Forbidden", &json!({ "error": reason }));
                    return;
                }
                if opts.allow_private_network && !url_guard::validate_url(target_url, "agent_readonly").allowed {
                    used_allow_private = true;
                }
            }
            match call_gui("cdp_create_target", json!({ "url": target_url, "allow_private_network": opts.allow_private_network })) {
                Ok(res) => {
                    let id = res.get("targetId").and_then(Value::as_str).unwrap_or("");
                    let title = res.get("title").and_then(Value::as_str).unwrap_or("");
                    let url = res.get("url").and_then(Value::as_str).unwrap_or(target_url);
                    if used_allow_private {
                        let _ = camel::audit_append("cdp", "http", "create_target", url, "ok", "allow_private=true");
                    }
                    write_json(&mut stream, "200 OK", &http_target_json(bound_port, id, title, url));
                }
                Err(e) => write_json(&mut stream, "503 Service Unavailable", &json!({ "error": e })),
            }
        }
        ("GET", p) if p.starts_with("/json/close/") => {
            let tid = p.strip_prefix("/json/close/").unwrap_or("");
            match call_gui("cdp_close_target", json!({ "target_id": tid })) {
                Ok(_) => write_json(&mut stream, "200 OK", &json!({ "status": "Target is closing" })),
                Err(e) => write_json(&mut stream, "404 Not Found", &json!({ "error": e })),
            }
        }
        ("GET", p) if p.starts_with("/json/activate/") => {
            let tid = p.strip_prefix("/json/activate/").unwrap_or("");
            match call_gui("cdp_activate_target", json!({ "target_id": tid })) {
                Ok(_) => write_json(&mut stream, "200 OK", &json!({ "status": "Target activated" })),
                Err(e) => write_json(&mut stream, "404 Not Found", &json!({ "error": e })),
            }
        }
        _ => write_json(&mut stream, "404 Not Found", &json!({ "error": "Not found" })),
    }
}

fn cdp_ok(id: Value, session_id: Option<&str>, result: Value) -> String {
    let mut obj = json!({ "id": id, "result": result });
    if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
        obj.as_object_mut().unwrap().insert("sessionId".into(), json!(sid));
    }
    obj.to_string()
}

fn cdp_err(id: Value, session_id: Option<&str>, code: i64, message: &str) -> String {
    let mut obj = json!({
        "id": id,
        "error": { "code": code, "message": message }
    });
    if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
        obj.as_object_mut().unwrap().insert("sessionId".into(), json!(sid));
    }
    obj.to_string()
}

fn to_remote_object(mut eval_res: Value) -> Value {
    if eval_res.get("isUndefined").and_then(Value::as_bool) == Some(true) {
        return json!({ "type": "undefined" });
    }
    if let Some(oid) = eval_res.get("objectId").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        let mut obj = json!({
            "type": eval_res.get("type").and_then(Value::as_str).unwrap_or("object"),
            "objectId": oid,
            "description": eval_res.get("description").and_then(Value::as_str).unwrap_or("Object")
        });
        if let Some(sub) = eval_res.get("subtype").and_then(Value::as_str) {
            obj.as_object_mut().unwrap().insert("subtype".into(), json!(sub));
        }
        return obj;
    }
    let val = eval_res
        .as_object_mut()
        .and_then(|m| m.remove("value"))
        .unwrap_or(Value::Null);
    match val {
        Value::Null => json!({ "type": "object", "subtype": "null", "value": null }),
        Value::Bool(b) => json!({ "type": "boolean", "value": b }),
        Value::Number(n) => {
            let desc = n.to_string();
            json!({ "type": "number", "value": n, "description": desc })
        }
        Value::String(s) => json!({ "type": "string", "value": s }),
        Value::Array(_) => json!({ "type": "object", "subtype": "array", "value": val }),
        Value::Object(_) => json!({ "type": "object", "value": val }),
    }
}

fn inject_preload_scripts(state: &CdpConnState, frame_id: &str) {
    if state.preload_scripts.is_empty() {
        return;
    }
    let combined = state
        .preload_scripts
        .iter()
        .map(|(_, s)| format!("(()=>{{{}}})();", s))
        .collect::<Vec<_>>()
        .join("\n");
    let _ = eval_on_gui(Some(frame_id), &combined, false);
}

fn eval_on_gui(target_id: Option<&str>, expr: &str, await_promise: bool) -> Result<Value, String> {
    eval_on_gui_opts(target_id, expr, await_promise, true, None)
}

fn eval_on_gui_opts(
    target_id: Option<&str>,
    expr: &str,
    await_promise: bool,
    return_by_value: bool,
    object_id: Option<&str>,
) -> Result<Value, String> {
    call_gui(
        "cdp_eval",
        json!({
            "target_id": target_id,
            "expression": expr,
            "await_promise": await_promise,
            "return_by_value": return_by_value,
            "object_id": object_id.unwrap_or("")
        }),
    )
}

fn hover_mouse_move_js(x: f64, y: f64) -> String {
    format!(
        "(() => {{ const el = document.elementFromPoint({x}, {y}); const prev = window.__kestrelHoveredEl || null; if (el !== prev) {{ const PE = typeof PointerEvent === 'function' ? PointerEvent : MouseEvent; const peInit = (bubbles, cancelable, rt) => (typeof PointerEvent === 'function' ? {{bubbles,cancelable,clientX:{x},clientY:{y},relatedTarget:rt,pointerId:1,isPrimary:true,pointerType:'mouse'}} : {{bubbles,cancelable,clientX:{x},clientY:{y},relatedTarget:rt}}); const meInit = (bubbles, cancelable, rt) => ({{bubbles,cancelable,clientX:{x},clientY:{y},relatedTarget:rt}}); if (prev && prev.isConnected) {{ prev.dispatchEvent(new PE('pointerout', peInit(true, true, el))); prev.dispatchEvent(new MouseEvent('mouseout', meInit(true, true, el))); let cur = prev; while (cur && (!el || !el.contains(cur))) {{ cur.dispatchEvent(new PE('pointerleave', peInit(false, false, el))); cur.dispatchEvent(new MouseEvent('mouseleave', meInit(false, false, el))); cur = cur.parentElement; }} }} window.__kestrelHoveredEl = el || null; if (el) {{ const entered = []; let cur = el; while (cur && (!prev || !prev.contains(cur))) {{ entered.push(cur); cur = cur.parentElement; }} el.dispatchEvent(new PE('pointerover', peInit(true, true, prev))); el.dispatchEvent(new MouseEvent('mouseover', meInit(true, true, prev))); for (let i = entered.length - 1; i >= 0; i--) {{ entered[i].dispatchEvent(new PE('pointerenter', peInit(false, false, prev))); entered[i].dispatchEvent(new MouseEvent('mouseenter', meInit(false, false, prev))); }} }} }} if (!el) return false; el.dispatchEvent(new MouseEvent('mousemove', {{bubbles:true,clientX:{x},clientY:{y}}})); return true; }})()"
    )
}

fn cursor_key_for_target(tid: Option<&str>) -> String {
    tid.filter(|s| !s.is_empty()).unwrap_or("__default__").to_string()
}

fn sync_event_cursors(state: &mut CdpConnState, session_id: Option<&str>, sync_console: bool, sync_network: bool) {
    let tid = state.resolve_target(session_id, &json!({}));
    let key = cursor_key_for_target(tid.as_deref());
    let Ok(res) = call_gui("cdp_poll_events", json!({ "cursor_only": true, "target_id": tid })) else {
        return;
    };
    if sync_console {
        if let Some(seq) = res.get("console_seq").and_then(Value::as_u64) {
            state.target_console_cursors.insert(key.clone(), seq);
        }
    }
    if sync_network {
        if let Some(seq) = res.get("network_seq").and_then(Value::as_u64) {
            state.target_network_cursors.insert(key, seq);
        }
    }
}

fn poll_gui_events(state: &mut CdpConnState, session_id: Option<&str>) {
    if !state.runtime_enabled && !state.network_enabled && !state.page_enabled {
        return;
    }
    let tid = state.resolve_target(session_id, &json!({}));
    let key = cursor_key_for_target(tid.as_deref());
    let console_since = state.target_console_cursors.get(&key).copied().unwrap_or(0);
    let network_since = state.target_network_cursors.get(&key).copied().unwrap_or(0);
    let Ok(res) = call_gui(
        "cdp_poll_events",
        json!({
            "console_since": console_since,
            "network_since": network_since,
            "target_id": tid,
            "include_dialogs": state.page_enabled
        }),
    ) else {
        return;
    };
    if let Some(seq) = res.get("console_seq").and_then(Value::as_u64) {
        state.target_console_cursors.insert(key.clone(), seq);
    }
    if let Some(seq) = res.get("network_seq").and_then(Value::as_u64) {
        state.target_network_cursors.insert(key, seq);
    }
    if state.runtime_enabled {
        if let Some(items) = res.get("console").and_then(Value::as_array) {
            for item in items {
                let raw_level = item.get("level").and_then(Value::as_str).unwrap_or("log");
                let cdp_type = match raw_level {
                    "warn" => "warning",
                    "info" => "info",
                    "error" => "error",
                    "debug" => "debug",
                    _ => "log",
                };
                let message = item.get("message").and_then(Value::as_str).unwrap_or("");
                let source = item.get("source").and_then(Value::as_str).unwrap_or("");
                let ts_ms = item.get("timestamp").and_then(Value::as_f64).unwrap_or_else(now_secs) * 1000.0;
                state.emit(
                    "Runtime.consoleAPICalled",
                    json!({
                        "type": cdp_type,
                        "args": [{ "type": "string", "value": message }],
                        "executionContextId": 1,
                        "timestamp": ts_ms,
                        "stackTrace": {
                            "callFrames": [{
                                "functionName": "",
                                "scriptId": "0",
                                "url": source,
                                "lineNumber": 0,
                                "columnNumber": 0
                            }]
                        }
                    }),
                    session_id,
                );
            }
        }
    }
    if state.network_enabled {
        if let Some(items) = res.get("network").and_then(Value::as_array) {
            for item in items {
                let url = item.get("url").and_then(Value::as_str).unwrap_or("");
                let status_str = item.get("status").and_then(Value::as_str).unwrap_or("");
                let status_code = status_str.parse::<u16>().unwrap_or(0);
                let ts_secs = item.get("timestamp").and_then(Value::as_f64).unwrap_or_else(now_secs);
                let req_id = state.alloc_request_id();
                state.emit(
                    "Network.responseReceived",
                    json!({
                        "requestId": req_id,
                        "loaderId": "kestrel",
                        "timestamp": ts_secs,
                        "type": "XHR",
                        "response": {
                            "url": url,
                            "status": status_code,
                            "statusText": status_str,
                            "headers": {},
                            "mimeType": "",
                            "connectionReused": false,
                            "connectionId": 0,
                            "encodedDataLength": 0,
                            "securityState": if url.starts_with("https://") { "secure" } else { "neutral" }
                        }
                    }),
                    session_id,
                );
            }
        }
    }
    if let Some(dialogs) = res.get("dialogs").and_then(Value::as_array) {
        for d in dialogs {
            state.emit(
                "Page.javascriptDialogOpening",
                json!({
                    "url": d.get("url").and_then(Value::as_str).unwrap_or(""),
                    "message": d.get("message").and_then(Value::as_str).unwrap_or(""),
                    "type": d.get("type").and_then(Value::as_str).unwrap_or("alert"),
                    "hasBrowserHandler": true,
                    "defaultPrompt": d.get("defaultPrompt").and_then(Value::as_str).unwrap_or("")
                }),
                session_id,
            );
        }
    }
}

fn dispatch_cdp_message(raw: &str, state: &mut CdpConnState) -> String {
    let Ok(Value::Object(mut msg)) = serde_json::from_str::<Value>(raw) else {
        return cdp_err(Value::Null, None, -32700, "Parse error");
    };
    let id = msg.remove("id").unwrap_or(Value::Null);
    let session_id_owned = msg.remove("sessionId").and_then(|v| match v {
        Value::String(s) => Some(s),
        _ => None,
    });
    let session_id = session_id_owned.as_deref();
    let method = msg
        .remove("method")
        .and_then(|v| match v {
            Value::String(s) => Some(s),
            _ => None,
        })
        .unwrap_or_default();
    let params = msg.remove("params").unwrap_or_else(|| json!({}));

    let result: Result<Value, (i64, String)> = match method.as_str() {
        // --- Browser domain ---
        "Browser.getVersion" => {
            let v = browser_version_json(state.bound_port);
            Ok(json!({
                "protocolVersion": v["Protocol-Version"],
                "product": v["Browser"],
                "revision": env!("CARGO_PKG_VERSION"),
                "userAgent": v["User-Agent"],
                "jsVersion": v["V8-Version"]
            }))
        }
        "Browser.getWindowForTarget" => Ok(json!({
            "windowId": 1,
            "bounds": { "left": 0, "top": 0, "width": 1280, "height": 800, "windowState": "normal" }
        })),
        "Browser.getWindowBounds" => Ok(json!({
            "bounds": { "left": 0, "top": 0, "width": 1280, "height": 800, "windowState": "normal" }
        })),
        "Browser.setDownloadBehavior" => {
            // Playwright issues Browser.setDownloadBehavior during default context init;
            // keep it explicit as unsupported when a custom behavior is requested.
            let behavior = params.get("behavior").and_then(Value::as_str).unwrap_or("default");
            if behavior == "default" {
                Ok(json!({}))
            } else {
                Err((-32601, format!("Browser.setDownloadBehavior('{behavior}') is not supported on native Kestrel WKWebView CDP")))
            }
        }
        "Browser.grantPermissions" | "Browser.resetPermissions" | "Browser.close" => {
            Err((-32601, format!("Method not supported on native Kestrel WKWebView CDP: {method}")))
        }

        // --- Target domain ---
        "Target.getBrowserContexts" => Ok(json!({ "browserContextIds": state.browser_contexts })),
        "Target.createBrowserContext" => {
            let cid = format!("kestrel-ctx-{}", Uuid::new_v4().simple());
            match call_gui("cdp_create_context", json!({ "context_id": cid })) {
                Ok(_) => {
                    state.browser_contexts.push(cid.clone());
                    Ok(json!({ "browserContextId": cid }))
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "Target.disposeBrowserContext" => {
            if let Some(raw_cid) = params.get("browserContextId").and_then(Value::as_str) {
                let cid = raw_cid.trim();
                if cid != DEFAULT_CONTEXT_ID && !cid.is_empty() {
                    if !state.browser_contexts.iter().any(|c| c == cid) {
                        return cdp_err(id, session_id, -32000, &format!("Browser context not found: {cid}"));
                    }
                    if let Err(e) = call_gui("cdp_dispose_context", json!({ "context_id": cid })) {
                        return cdp_err(id, session_id, -32000, &e);
                    }
                    state.dispose_context_state(cid);
                }
            }
            Ok(json!({}))
        }
        "Target.getTargets" => {
            let targets: Vec<Value> = live_targets()
                .into_iter()
                .map(|(tid, title, url, attached)| {
                    target_info_json(&tid, &title, &url, attached, state.context_for_target(&tid))
                })
                .collect();
            Ok(json!({ "targetInfos": targets }))
        }
        "Target.getTargetInfo" => {
            let wanted = state.resolve_target(session_id, &params);
            let found = live_targets()
                .into_iter()
                .find(|(tid, _, _, _)| wanted.as_deref() == Some(tid.as_str()));
            if let Some((tid, title, url, attached)) = found {
                Ok(json!({ "targetInfo": target_info_json(&tid, &title, &url, attached, state.context_for_target(&tid)) }))
            } else {
                let fallback_id = wanted.unwrap_or_else(|| "browser".to_string());
                Ok(json!({ "targetInfo": target_info_json(&fallback_id, "Kestrel", "about:blank", false, state.context_for_target(&fallback_id)) }))
            }
        }
        "Target.setDiscoverTargets" => {
            state.discover_targets = params.get("discover").and_then(Value::as_bool).unwrap_or(false);
            if state.discover_targets {
                for (tid, title, url, attached) in live_targets() {
                    state.target_urls.insert(tid.clone(), url.clone());
                    let ctx = state.context_for_target(&tid).to_string();
                    state.emit(
                        "Target.targetCreated",
                        json!({ "targetInfo": target_info_json(&tid, &title, &url, attached, &ctx) }),
                        None,
                    );
                }
            }
            Ok(json!({}))
        }
        "Target.setAutoAttach" => {
            // Playwright calls Target.setAutoAttach both on the root browser session AND on each
            // attached page session (for OOPIF child targets). Never re-emit already-attached targets.
            if session_id.is_some_and(|s| !s.is_empty()) {
                return cdp_ok(id, session_id, json!({}));
            }
            let enabled = params.get("autoAttach").and_then(Value::as_bool).unwrap_or(false);
            state.auto_attach = enabled;
            if enabled {
                let targets = live_targets();
                if state.default_target_id.is_none() {
                    state.default_target_id = targets.first().map(|(tid, _, _, _)| tid.clone());
                }
                for (tid, title, url, _) in targets {
                    state.target_urls.insert(tid.clone(), url.clone());
                    let already_attached = state.sessions.values().any(|v| v == &tid);
                    if already_attached {
                        continue;
                    }
                    let ctx = state.context_for_target(&tid).to_string();
                    let sid = state.ensure_session_for(&tid);
                    state.emit(
                        "Target.attachedToTarget",
                        json!({
                            "sessionId": sid,
                            "targetInfo": target_info_json(&tid, &title, &url, true, &ctx),
                            "waitingForDebugger": false
                        }),
                        None,
                    );
                }
            }
            Ok(json!({}))
        }
        "Target.createTarget" => {
            let url = params.get("url").and_then(Value::as_str).unwrap_or("about:blank");
            let bg = params.get("background").and_then(Value::as_bool).unwrap_or(false);
            let browser_context_id = match state.validate_context_id(params.get("browserContextId").and_then(Value::as_str)) {
                Ok(c) => c,
                Err((code, msg)) => return cdp_err(id, session_id, code, &msg),
            };
            let mut used_allow_private = false;
            if url != "about:blank" {
                let guard = url_guard::validate_url_with_options(url, "agent_readonly", state.allow_private_network);
                if !guard.allowed {
                    let reason = guard.reason.unwrap_or_else(|| "Blocked by Kestrel URL Guard".into());
                    let _ = camel::audit_append("cdp", "playwright", "create_target", url, "blocked", &reason);
                    return cdp_err(id, session_id, -32000, &reason);
                }
                if state.allow_private_network && !url_guard::validate_url(url, "agent_readonly").allowed {
                    used_allow_private = true;
                }
            }
            let mut payload = json!({
                "url": url,
                "background": bg,
                "allow_private_network": state.allow_private_network
            });
            if let Some(ref cid) = browser_context_id {
                payload["browser_context_id"] = json!(cid);
            }
            match call_gui("cdp_create_target", payload) {
                Ok(res) => {
                    let tid = res.get("targetId").and_then(Value::as_str).unwrap_or("").to_string();
                    if let Some(ref cid) = browser_context_id {
                        if !tid.is_empty() && cid != DEFAULT_CONTEXT_ID {
                            state.target_contexts.insert(tid.clone(), cid.clone());
                        }
                    }
                    let live_url = res.get("url").and_then(Value::as_str).unwrap_or(url).to_string();
                    let title = res.get("title").and_then(Value::as_str).unwrap_or("").to_string();
                    let detail = if used_allow_private {
                        "Native WKWebView CDP target allow_private=true"
                    } else {
                        "Native WKWebView CDP target"
                    };
                    let _ = camel::audit_append("cdp", "playwright", "create_target", &live_url, "ok", detail);
                    state.default_target_id = Some(tid.clone());
                    state.target_urls.insert(tid.clone(), live_url.clone());
                    let info = target_info_json(&tid, &title, &live_url, state.auto_attach, state.context_for_target(&tid));
                    state.emit("Target.targetCreated", json!({ "targetInfo": info.clone() }), None);
                    if state.auto_attach {
                        let sid = state.ensure_session_for(&tid);
                        state.emit(
                            "Target.attachedToTarget",
                            json!({ "sessionId": sid, "targetInfo": info, "waitingForDebugger": false }),
                            None,
                        );
                    }
                    Ok(json!({ "targetId": tid }))
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "Target.attachToTarget" => {
            let tid = params
                .get("targetId")
                .and_then(Value::as_str)
                .map(String::from)
                .or_else(|| state.default_target_id.clone())
                .unwrap_or_default();
            if tid.is_empty() {
                Err((-32602, "Missing targetId".into()))
            } else {
                let sid = state.ensure_session_for(&tid);
                let url = state.target_urls.get(&tid).cloned().unwrap_or_else(|| "about:blank".into());
                let ctx = state.context_for_target(&tid).to_string();
                state.emit(
                    "Target.attachedToTarget",
                    json!({
                        "sessionId": sid,
                        "targetInfo": target_info_json(&tid, "", &url, true, &ctx),
                        "waitingForDebugger": false
                    }),
                    None,
                );
                Ok(json!({ "sessionId": sid }))
            }
        }
        "Target.detachFromTarget" => {
            if let Some(sid) = params.get("sessionId").and_then(Value::as_str) {
                state.sessions.remove(sid);
            }
            Ok(json!({}))
        }
        "Target.closeTarget" => {
            let tid = params.get("targetId").and_then(Value::as_str).unwrap_or("");
            match call_gui("cdp_close_target", json!({ "target_id": tid })) {
                Ok(_) => {
                    let detached: Vec<String> = state
                        .sessions
                        .iter()
                        .filter(|(_, v)| v.as_str() == tid)
                        .map(|(sid, _)| sid.clone())
                        .collect();
                    state.sessions.retain(|_, v| v != tid);
                    state.target_urls.remove(tid);
                    state.target_contexts.remove(tid);
                    state.target_console_cursors.remove(tid);
                    state.target_network_cursors.remove(tid);
                    state.clear_dom_nodes();
                    for sid in detached {
                        state.emit(
                            "Target.detachedFromTarget",
                            json!({ "sessionId": sid, "targetId": tid }),
                            None,
                        );
                    }
                    state.emit("Target.targetDestroyed", json!({ "targetId": tid }), None);
                    Ok(json!({ "success": true }))
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "Target.activateTarget" => {
            let tid = params.get("targetId").and_then(Value::as_str).unwrap_or("");
            let _ = call_gui("cdp_activate_target", json!({ "target_id": tid }));
            Ok(json!({}))
        }

        // --- Page domain ---
        "Page.enable" => {
            state.page_enabled = true;
            let tid = state.resolve_target(session_id, &params).unwrap_or_default();
            let url = state.target_urls.get(&tid).cloned().unwrap_or_else(|| "about:blank".into());
            if !tid.is_empty() {
                state.emit_lifecycle(&tid, &url, session_id);
            }
            Ok(json!({}))
        }
        "Page.disable" => {
            state.page_enabled = false;
            Ok(json!({}))
        }
        "Page.bringToFront" => {
            let tid = state.resolve_target(session_id, &params).unwrap_or_default();
            if tid.is_empty() {
                Err((-32000, "No target available for Page.bringToFront".into()))
            } else {
                call_gui("cdp_activate_target", json!({ "target_id": tid }))
                    .map(|_| json!({}))
                    .map_err(|e| (-32000, e))
            }
        }
        "Page.stopLoading" => {
            let tid = state.resolve_target(session_id, &params);
            eval_on_gui(tid.as_deref(), "window.stop(); true", false)
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Page.handleJavaScriptDialog" => {
            let tid = state.resolve_target(session_id, &params);
            let accept = params.get("accept").and_then(Value::as_bool).unwrap_or(false);
            let mut payload = json!({
                "target_id": tid,
                "accept": accept
            });
            if let Some(pt) = params.get("promptText").and_then(Value::as_str) {
                payload["prompt_text"] = json!(pt);
            }
            call_gui("cdp_handle_dialog", payload)
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Page.setBypassCSP" => {
            Err((-32601, format!("Method not supported on native Kestrel WKWebView CDP: {method}")))
        }
        "Page.setLifecycleEventsEnabled" => {
            state.lifecycle_enabled = params.get("enabled").and_then(Value::as_bool).unwrap_or(false);
            Ok(json!({}))
        }
        "Page.addScriptToEvaluateOnNewDocument" => {
            let source = params.get("source").and_then(Value::as_str).unwrap_or("").to_string();
            let total_bytes: usize = state.preload_scripts.iter().map(|(_, s)| s.len()).sum();
            if state.preload_scripts.len() >= MAX_PRELOAD_SCRIPTS
                || total_bytes.saturating_add(source.len()) > MAX_PRELOAD_TOTAL_BYTES
            {
                Err((-32000, "Preload script limit exceeded".into()))
            } else {
                let ident = format!("kestrel-script-{}", state.next_script_id);
                state.next_script_id += 1;
                state.preload_scripts.push((ident.clone(), source));
                Ok(json!({ "identifier": ident }))
            }
        }
        "Page.removeScriptToEvaluateOnNewDocument" => {
            if let Some(ident) = params.get("identifier").and_then(Value::as_str) {
                state.preload_scripts.retain(|(i, _)| i != ident);
            }
            Ok(json!({}))
        }
        "Page.createIsolatedWorld" => {
            let frame_id = params
                .get("frameId")
                .and_then(Value::as_str)
                .map(String::from)
                .or_else(|| state.resolve_target(session_id, &params))
                .unwrap_or_else(|| "main".into());
            let world_name = params
                .get("worldName")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let url = state
                .target_urls
                .get(&frame_id)
                .cloned()
                .unwrap_or_else(|| "about:blank".into());
            let ctx_id = state.next_ctx_id;
            state.next_ctx_id += 1;
            state.emit(
                "Runtime.executionContextCreated",
                json!({
                    "context": {
                        "id": ctx_id,
                        "origin": origin_of(&url),
                        "name": world_name,
                        "uniqueId": format!("kestrel-iso-{}-{}", frame_id, ctx_id),
                        "auxData": { "isDefault": false, "type": "isolated", "frameId": frame_id }
                    }
                }),
                session_id,
            );
            Ok(json!({ "executionContextId": ctx_id }))
        }
        "Page.getFrameTree" => {
            let tid = state.resolve_target(session_id, &params).unwrap_or_else(|| "main".into());
            let url = state.target_urls.get(&tid).cloned().unwrap_or_else(|| "about:blank".into());
            let loader_id = state.alloc_loader_id();
            Ok(json!({
                "frameTree": {
                    "frame": {
                        "id": tid,
                        "loaderId": loader_id,
                        "url": url,
                        "domainAndRegistry": "",
                        "securityOrigin": origin_of(&url),
                        "mimeType": "text/html",
                        "adFrameStatus": { "adFrameType": "none" },
                        "secureContextType": if url.starts_with("https://") { "Secure" } else { "InsecureScheme" },
                        "crossOriginIsolatedContextType": "NotIsolated",
                        "gatedAPIFeatures": []
                    },
                    "childFrames": []
                }
            }))
        }
        "Page.navigate" => {
            let url = params.get("url").and_then(Value::as_str).unwrap_or("");
            let mut used_allow_private = false;
            if url != "about:blank" {
                let guard = url_guard::validate_url_with_options(url, "agent_readonly", state.allow_private_network);
                if !guard.allowed {
                    let reason = guard.reason.unwrap_or_else(|| "Blocked by Kestrel URL Guard".into());
                    let _ = camel::audit_append("cdp", "playwright", "navigate", url, "blocked", &reason);
                    let tid = state.resolve_target(session_id, &params).unwrap_or_default();
                    return cdp_ok(
                        id,
                        session_id,
                        json!({ "frameId": tid, "loaderId": state.alloc_loader_id(), "errorText": reason }),
                    );
                }
                if state.allow_private_network && !url_guard::validate_url(url, "agent_readonly").allowed {
                    used_allow_private = true;
                }
            }
            let tid = state.resolve_target(session_id, &params);
            match call_gui(
                "cdp_navigate",
                json!({
                    "target_id": tid,
                    "url": url,
                    "allow_private_network": state.allow_private_network
                }),
            ) {
                Ok(res) => {
                    let frame_id = res
                        .get("frameId")
                        .and_then(Value::as_str)
                        .map(String::from)
                        .or(tid)
                        .unwrap_or_else(|| "main".into());
                    let live_url = res.get("url").and_then(Value::as_str).unwrap_or(url).to_string();
                    if used_allow_private {
                        let _ = camel::audit_append("cdp", "playwright", "navigate", &live_url, "ok", "allow_private=true");
                    }
                    let loader_id = state.alloc_loader_id();
                    state.clear_dom_nodes();
                    state.target_urls.insert(frame_id.clone(), live_url.clone());
                    // Batch all registered preload scripts into a single IPC call on new document.
                    inject_preload_scripts(state, &frame_id);
                    state.emit_lifecycle_with_loader(&frame_id, &live_url, session_id, &loader_id);
                    state.emit(
                        "Runtime.executionContextCreated",
                        json!({
                            "context": {
                                "id": 1,
                                "origin": origin_of(&live_url),
                                "name": "",
                                "uniqueId": format!("kestrel-ctx-{}-{}", frame_id, loader_id),
                                "auxData": { "isDefault": true, "type": "default", "frameId": frame_id }
                            }
                        }),
                        session_id,
                    );
                    Ok(json!({ "frameId": frame_id, "loaderId": loader_id }))
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "Page.reload" => {
            let tid = state.resolve_target(session_id, &params);
            match call_gui("cdp_reload", json!({ "target_id": tid })) {
                Ok(res) => {
                    let frame_id = tid.unwrap_or_else(|| "main".into());
                    let live_url = res.get("url").and_then(Value::as_str).unwrap_or("about:blank").to_string();
                    state.clear_dom_nodes();
                    inject_preload_scripts(state, &frame_id);
                    state.emit_lifecycle(&frame_id, &live_url, session_id);
                    Ok(json!({}))
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "Page.captureScreenshot" => {
            let tid = state.resolve_target(session_id, &params);
            let fmt = params.get("format").and_then(Value::as_str).unwrap_or("png");
            let quality = params.get("quality").and_then(Value::as_u64).unwrap_or(80);
            let mut payload = json!({
                "target_id": tid,
                "format": fmt,
                "quality": quality,
                "capture_beyond_viewport": params.get("captureBeyondViewport").and_then(Value::as_bool).unwrap_or(false)
            });
            if let Some(clip) = params.get("clip").filter(|v| v.is_object()) {
                payload["clip"] = clip.clone();
            }
            call_gui("cdp_screenshot", payload)
                .map(|r| json!({ "data": r.get("data").and_then(Value::as_str).unwrap_or("") }))
                .map_err(|e| (-32000, e))
        }
        "Page.printToPDF" => {
            let tid = state.resolve_target(session_id, &params);
            call_gui("cdp_print_pdf", json!({ "target_id": tid }))
                .map(|r| json!({ "data": r.get("data").and_then(Value::as_str).unwrap_or("") }))
                .map_err(|e| (-32000, e))
        }
        "Page.startScreencast" => {
            let tid = state.resolve_target(session_id, &params);
            let mut payload = json!({
                "target_id": tid,
                "format": params.get("format").and_then(Value::as_str).unwrap_or("jpeg"),
                "quality": params.get("quality").and_then(Value::as_u64).unwrap_or(70),
            });
            if let Some(mw) = params.get("maxWidth").and_then(Value::as_u64) {
                payload["max_width"] = json!(mw);
            }
            if let Some(mh) = params.get("maxHeight").and_then(Value::as_u64) {
                payload["max_height"] = json!(mh);
            }
            call_gui("cdp_screencast_start", payload)
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Page.stopScreencast" => {
            let tid = state.resolve_target(session_id, &params);
            call_gui("cdp_screencast_stop", json!({ "target_id": tid }))
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Page.screencastFrameAck" => {
            let tid = state.resolve_target(session_id, &params);
            let ack_id = params.get("sessionId").and_then(Value::as_i64);
            let mut payload = json!({ "target_id": tid });
            if let Some(aid) = ack_id {
                payload["ack_session_id"] = json!(aid);
            }
            match call_gui("cdp_screencast_poll", payload) {
                Ok(res) => {
                    if let Some(frames) = res.get("frames").and_then(Value::as_array) {
                        for f in frames {
                            state.emit("Page.screencastFrame", f.clone(), session_id);
                        }
                    }
                    Ok(json!({}))
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "Page.setDocumentContent" => {
            let tid = state.resolve_target(session_id, &params);
            let html = params.get("html").and_then(Value::as_str).unwrap_or("");
            let encoded = serde_json::to_string(html).unwrap_or_else(|_| "\"\"".into());
            let expr = format!("(() => {{ document.open(); document.write({}); document.close(); return true; }})()", encoded);
            state.clear_dom_nodes();
            eval_on_gui(tid.as_deref(), &expr, false)
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Page.getNavigationHistory" => {
            let tid = state.resolve_target(session_id, &params).unwrap_or_default();
            let url = state.target_urls.get(&tid).cloned().unwrap_or_else(|| "about:blank".into());
            Ok(json!({
                "currentIndex": 0,
                "entries": [{ "id": 1, "url": url, "userTypedURL": url, "title": "", "transitionType": "typed" }]
            }))
        }
        "Page.getLayoutMetrics" => {
            let tid = state.resolve_target(session_id, &params);
            call_gui("cdp_layout_metrics", json!({ "target_id": tid }))
                .map(|m| {
                    let iw = m.get("innerWidth").and_then(Value::as_f64).unwrap_or(1280.0);
                    let ih = m.get("innerHeight").and_then(Value::as_f64).unwrap_or(800.0);
                    let sw = m.get("scrollWidth").and_then(Value::as_f64).unwrap_or(iw);
                    let sh = m.get("scrollHeight").and_then(Value::as_f64).unwrap_or(ih);
                    let sx = m.get("scrollX").and_then(Value::as_f64).unwrap_or(0.0);
                    let sy = m.get("scrollY").and_then(Value::as_f64).unwrap_or(0.0);
                    json!({
                        "layoutViewport": { "pageX": sx, "pageY": sy, "clientWidth": iw.round() as i64, "clientHeight": ih.round() as i64 },
                        "visualViewport": { "offsetX": 0, "offsetY": 0, "pageX": sx, "pageY": sy, "clientWidth": iw, "clientHeight": ih, "scale": 1, "zoom": 1 },
                        "contentSize": { "x": 0, "y": 0, "width": sw, "height": sh },
                        "cssLayoutViewport": { "pageX": sx, "pageY": sy, "clientWidth": iw.round() as i64, "clientHeight": ih.round() as i64 },
                        "cssVisualViewport": { "offsetX": 0, "offsetY": 0, "pageX": sx, "pageY": sy, "clientWidth": iw, "clientHeight": ih, "scale": 1, "zoom": 1 },
                        "cssContentSize": { "x": 0, "y": 0, "width": sw, "height": sh }
                    })
                })
                .map_err(|e| (-32000, e))
        }

        // --- Runtime domain ---
        "Runtime.enable" => {
            state.runtime_enabled = true;
            sync_event_cursors(state, session_id, true, false);
            let tid = state.resolve_target(session_id, &params).unwrap_or_else(|| "main".into());
            let url = state.target_urls.get(&tid).cloned().unwrap_or_else(|| "about:blank".into());
            state.emit(
                "Runtime.executionContextCreated",
                json!({
                    "context": {
                        "id": 1,
                        "origin": origin_of(&url),
                        "name": "",
                        "uniqueId": format!("kestrel-ctx-{}", tid),
                        "auxData": { "isDefault": true, "type": "default", "frameId": tid }
                    }
                }),
                session_id,
            );
            Ok(json!({}))
        }
        "Runtime.disable" => {
            state.runtime_enabled = false;
            Ok(json!({}))
        }
        "Runtime.runIfWaitingForDebugger"
        | "Runtime.releaseObject"
        | "Runtime.releaseObjectGroup"
        | "Runtime.discardConsoleEntries"
        | "Runtime.addBinding" => Ok(json!({})),
        "Runtime.evaluate" => {
            let tid = state.resolve_target(session_id, &params);
            let expr = params.get("expression").and_then(Value::as_str).unwrap_or("undefined");
            let await_promise = params.get("awaitPromise").and_then(Value::as_bool).unwrap_or(false);
            let return_by_value = params.get("returnByValue").and_then(Value::as_bool).unwrap_or(false);
            match eval_on_gui_opts(tid.as_deref(), expr, await_promise, return_by_value, None) {
                Ok(res) => Ok(json!({ "result": to_remote_object(res) })),
                Err(err) => Ok(json!({
                    "result": { "type": "object", "subtype": "error", "description": err },
                    "exceptionDetails": {
                        "exceptionId": 1,
                        "text": err,
                        "lineNumber": 0,
                        "columnNumber": 0
                    }
                })),
            }
        }
        "Runtime.callFunctionOn" => {
            let tid = state.resolve_target(session_id, &params);
            let decl = params
                .get("functionDeclaration")
                .and_then(Value::as_str)
                .unwrap_or("function() { return undefined; }");
            let obj_id = params.get("objectId").and_then(Value::as_str);
            let return_by_value = params.get("returnByValue").and_then(Value::as_bool).unwrap_or(false);
            let arg_exprs: Vec<String> = params
                .get("arguments")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .map(|a| {
                            if let Some(oid) = a.get("objectId").and_then(Value::as_str) {
                                let oid_json = serde_json::to_string(oid).unwrap_or_else(|_| "\"\"".into());
                                format!("(window.__kestrelCdpObjs && window.__kestrelCdpObjs[{}])", oid_json)
                            } else if let Some(unser) = a.get("unserializableValue").and_then(Value::as_str) {
                                match unser {
                                    "undefined" => "undefined".to_string(),
                                    "NaN" => "NaN".to_string(),
                                    "Infinity" => "Infinity".to_string(),
                                    "-Infinity" => "-Infinity".to_string(),
                                    "-0" => "-0".to_string(),
                                    _ => "undefined".to_string(),
                                }
                            } else if let Some(val) = a.get("value") {
                                serde_json::to_string(val).unwrap_or_else(|_| "undefined".into())
                            } else {
                                "undefined".to_string()
                            }
                        })
                        .collect()
                })
                .unwrap_or_default();
            let await_promise = params.get("awaitPromise").and_then(Value::as_bool).unwrap_or(false);
            let expr = format!("(({}).apply(this, [{}]))", decl, arg_exprs.join(","));
            match eval_on_gui_opts(tid.as_deref(), &expr, await_promise, return_by_value, obj_id) {
                Ok(res) => Ok(json!({ "result": to_remote_object(res) })),
                Err(err) => Err((-32000, err)),
            }
        }
        "Runtime.globalLexicalScopeNames" => Ok(json!({ "names": [] })),
        "Runtime.getProperties" => Ok(json!({ "result": [] })),

        // --- DOM domain ---
        "DOM.enable" => Ok(json!({})),
        "DOM.getDocument" => {
            let tid = state.resolve_target(session_id, &params).unwrap_or_default();
            let url = state.target_urls.get(&tid).cloned().unwrap_or_else(|| "about:blank".into());
            Ok(json!({
                "root": {
                    "nodeId": 1,
                    "backendNodeId": 1,
                    "nodeType": 9,
                    "nodeName": "#document",
                    "localName": "",
                    "nodeValue": "",
                    "childNodeCount": 1,
                    "documentURL": url,
                    "baseURL": url
                }
            }))
        }
        "DOM.querySelector" => {
            let tid = state.resolve_target(session_id, &params);
            let selector = params.get("selector").and_then(Value::as_str).unwrap_or("");
            let sel_json = serde_json::to_string(selector).unwrap_or_else(|_| "\"\"".into());
            let expr = format!("Boolean(document.querySelector({}))", sel_json);
            match eval_on_gui(tid.as_deref(), &expr, false) {
                Ok(res) if res.get("value").and_then(Value::as_bool) == Some(true) => {
                    let nid = state.insert_dom_node_with_selector(
                        format!("document.querySelector({})", sel_json),
                        selector.to_string(),
                        0,
                    );
                    Ok(json!({ "nodeId": nid }))
                }
                Ok(_) => Ok(json!({ "nodeId": 0 })),
                Err(e) => Err((-32000, e)),
            }
        }
        "DOM.querySelectorAll" => {
            let tid = state.resolve_target(session_id, &params);
            let selector = params.get("selector").and_then(Value::as_str).unwrap_or("");
            let sel_json = serde_json::to_string(selector).unwrap_or_else(|_| "\"\"".into());
            let expr = format!("document.querySelectorAll({}).length", sel_json);
            match eval_on_gui(tid.as_deref(), &expr, false) {
                Ok(res) => {
                    let count = res.get("value").and_then(Value::as_u64).unwrap_or(0).min(200);
                    let mut ids = Vec::with_capacity(count as usize);
                    for i in 0..count {
                        let nid = state.insert_dom_node_with_selector(
                            format!("document.querySelectorAll({})[{}]", sel_json, i),
                            selector.to_string(),
                            i as usize,
                        );
                        ids.push(nid);
                    }
                    Ok(json!({ "nodeIds": ids }))
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "DOM.setFileInputFiles" => {
            let tid = state.resolve_target(session_id, &params);
            let files: Vec<String> = params
                .get("files")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .collect()
                })
                .unwrap_or_default();
            if files.is_empty() {
                return cdp_err(id, session_id, -32602, "DOM.setFileInputFiles requires a non-empty files array");
            }
            let explicit_selector = params
                .get("selector")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from);
            let (selector, index) = if let Some(sel) = explicit_selector {
                (sel, 0usize)
            } else if let Some(nid) = params.get("nodeId").and_then(Value::as_u64) {
                match state.dom_node_selectors.get(&nid) {
                    Some((sel, idx)) => (sel.clone(), *idx),
                    None => {
                        return cdp_err(id, session_id, -32000, "Could not find node with given id");
                    }
                }
            } else {
                ("input[type=\"file\"]".to_string(), 0usize)
            };
            call_gui(
                "cdp_set_file_input",
                json!({
                    "target_id": tid,
                    "files": files,
                    "selector": selector,
                    "index": index
                }),
            )
            .map(|_| json!({}))
            .map_err(|e| (-32000, e))
        }
        "DOM.getOuterHTML" => {
            let tid = state.resolve_target(session_id, &params);
            let nid = params.get("nodeId").and_then(Value::as_u64).unwrap_or(1);
            if nid <= 1 {
                call_gui("cdp_get_content", json!({ "target_id": tid }))
                    .map(|r| json!({ "outerHTML": r.get("html").and_then(Value::as_str).unwrap_or("") }))
                    .map_err(|e| (-32000, e))
            } else if let Some(ref_expr) = state.dom_nodes.get(&nid).cloned() {
                let expr = format!("(() => {{ const el = {}; return el ? el.outerHTML : ''; }})()", ref_expr);
                eval_on_gui(tid.as_deref(), &expr, false)
                    .map(|r| json!({ "outerHTML": r.get("value").and_then(Value::as_str).unwrap_or("") }))
                    .map_err(|e| (-32000, e))
            } else {
                Ok(json!({ "outerHTML": "" }))
            }
        }
        "DOM.getAttributes" => {
            let tid = state.resolve_target(session_id, &params);
            let nid = params.get("nodeId").and_then(Value::as_u64).unwrap_or(0);
            if let Some(ref_expr) = state.dom_nodes.get(&nid).cloned() {
                let expr = format!(
                    "(() => {{ const el = {}; if (!el || !el.attributes) return []; const out = []; for (const a of el.attributes) {{ out.push(a.name, a.value); }} return out; }})()",
                    ref_expr
                );
                eval_on_gui(tid.as_deref(), &expr, false)
                    .map(|r| {
                        let attrs = r.get("value").and_then(Value::as_array).cloned().unwrap_or_default();
                        json!({ "attributes": attrs })
                    })
                    .map_err(|e| (-32000, e))
            } else {
                Err((-32000, "Could not find node with given id".into()))
            }
        }
        "DOM.getBoxModel" => {
            let tid = state.resolve_target(session_id, &params);
            let nid = params.get("nodeId").and_then(Value::as_u64).unwrap_or(1);
            let target_expr = state
                .dom_nodes
                .get(&nid)
                .cloned()
                .unwrap_or_else(|| "document.documentElement".into());
            let expr = format!(
                "(() => {{ const el = {}; if (!el) return null; const r = el.getBoundingClientRect(); return [r.left, r.top, r.right, r.top, r.right, r.bottom, r.left, r.bottom, r.width, r.height]; }})()",
                target_expr
            );
            match eval_on_gui(tid.as_deref(), &expr, false) {
                Ok(res) => {
                    let vals = res.get("value").and_then(Value::as_array).cloned().unwrap_or_default();
                    if vals.len() >= 10 {
                        let quad = vals[0..8].to_vec();
                        Ok(json!({
                            "model": {
                                "content": quad,
                                "padding": quad,
                                "border": quad,
                                "margin": quad,
                                "width": vals[8],
                                "height": vals[9]
                            }
                        }))
                    } else {
                        Err((-32000, "Could not compute box model".into()))
                    }
                }
                Err(e) => Err((-32000, e)),
            }
        }
        "DOM.scrollIntoViewIfNeeded" => {
            let tid = state.resolve_target(session_id, &params);
            let nid = params.get("nodeId").and_then(Value::as_u64).unwrap_or(0);
            if let Some(ref_expr) = state.dom_nodes.get(&nid) {
                let expr = format!("(() => {{ const el = {}; if (el) el.scrollIntoView({{block:'center'}}); return true; }})()", ref_expr);
                let _ = eval_on_gui(tid.as_deref(), &expr, false);
            }
            Ok(json!({}))
        }
        "DOM.focus" => {
            let tid = state.resolve_target(session_id, &params);
            let nid = params.get("nodeId").and_then(Value::as_u64).unwrap_or(0);
            if let Some(ref_expr) = state.dom_nodes.get(&nid) {
                let expr = format!("(() => {{ const el = {}; if (el && el.focus) el.focus(); return true; }})()", ref_expr);
                let _ = eval_on_gui(tid.as_deref(), &expr, false);
            }
            Ok(json!({}))
        }
        "DOM.describeNode" => Ok(json!({
            "node": {
                "nodeId": params.get("nodeId").and_then(Value::as_u64).unwrap_or(1),
                "backendNodeId": 1,
                "nodeType": 1,
                "nodeName": "ELEMENT",
                "localName": "element",
                "nodeValue": ""
            }
        })),

        // --- Input domain ---
        "Input.dispatchMouseEvent" => {
            let tid = state.resolve_target(session_id, &params);
            let kind = params.get("type").and_then(Value::as_str).unwrap_or("");
            let x = params.get("x").and_then(Value::as_f64).unwrap_or(0.0);
            let y = params.get("y").and_then(Value::as_f64).unwrap_or(0.0);
            let expr = match kind {
                "mousePressed" => Some(format!(
                    "(() => {{ const el = document.elementFromPoint({x}, {y}); if (!el) return false; el.dispatchEvent(new MouseEvent('mousedown', {{bubbles:true,cancelable:true,clientX:{x},clientY:{y}}})); return true; }})()"
                )),
                "mouseReleased" => Some(format!(
                    "(() => {{ const el = document.elementFromPoint({x}, {y}); if (!el) return false; el.dispatchEvent(new MouseEvent('mouseup', {{bubbles:true,cancelable:true,clientX:{x},clientY:{y}}})); el.dispatchEvent(new MouseEvent('click', {{bubbles:true,cancelable:true,clientX:{x},clientY:{y}}})); if (typeof el.focus === 'function') el.focus(); return true; }})()"
                )),
                "mouseMoved" => Some(hover_mouse_move_js(x, y)),
                _ => None,
            };
            if let Some(js) = expr {
                let _ = eval_on_gui(tid.as_deref(), &js, false);
            }
            Ok(json!({}))
        }
        "Input.dispatchKeyEvent" => {
            let tid = state.resolve_target(session_id, &params);
            let kind = params.get("type").and_then(Value::as_str).unwrap_or("keyDown");
            let key = serde_json::to_string(params.get("key").and_then(Value::as_str).unwrap_or("")).unwrap_or_else(|_| "\"\"".into());
            let code = serde_json::to_string(params.get("code").and_then(Value::as_str).unwrap_or("")).unwrap_or_else(|_| "\"\"".into());
            let text = params.get("text").and_then(Value::as_str).unwrap_or("");
            let event_name = if kind == "keyUp" { "keyup" } else { "keydown" };
            let insert_js = if !text.is_empty() && kind != "keyUp" {
                let tj = serde_json::to_string(text).unwrap_or_else(|_| "\"\"".into());
                format!("document.execCommand('insertText', false, {});", tj)
            } else {
                String::new()
            };
            let expr = format!(
                "(() => {{ const el = document.activeElement || document.body; if (!el) return false; el.dispatchEvent(new KeyboardEvent('{event_name}', {{bubbles:true,cancelable:true,key:{key},code:{code}}})); {insert_js} return true; }})()"
            );
            let _ = eval_on_gui(tid.as_deref(), &expr, false);
            Ok(json!({}))
        }
        "Input.insertText" => {
            let tid = state.resolve_target(session_id, &params);
            let tj = serde_json::to_string(params.get("text").and_then(Value::as_str).unwrap_or("")).unwrap_or_else(|_| "\"\"".into());
            let expr = format!(
                "(() => {{ const el = document.activeElement; if (el && ('value' in el)) {{ const ok = document.execCommand('insertText', false, {tj}); if (!ok) {{ el.value = (el.value || '') + {tj}; el.dispatchEvent(new Event('input', {{bubbles:true}})); }} return true; }} return document.execCommand('insertText', false, {tj}); }})()"
            );
            let _ = eval_on_gui(tid.as_deref(), &expr, false);
            Ok(json!({}))
        }

        // --- Network domain ---
        "Network.enable" => {
            state.network_enabled = true;
            sync_event_cursors(state, session_id, false, true);
            Ok(json!({}))
        }
        "Network.disable" => {
            state.network_enabled = false;
            Ok(json!({}))
        }
        "Network.setExtraHTTPHeaders"
        | "Network.setUserAgentOverride"
        | "Network.setCacheDisabled"
        | "Network.emulateNetworkConditions" => Ok(json!({})),
        "Network.getCookies" => {
            let (tid, cid) = match state.resolve_target_and_context(session_id, &params) {
                Ok(v) => v,
                Err((code, msg)) => return cdp_err(id, session_id, code, &msg),
            };
            let payload = build_cookies_get_payload(tid, cid, &params);
            call_gui("cdp_cookies_get", payload)
                .map(|r| json!({ "cookies": r.get("cookies").cloned().unwrap_or_else(|| json!([])) }))
                .map_err(|e| (-32000, e))
        }
        "Network.setCookies" => {
            let cookies = params.get("cookies").cloned().unwrap_or_else(|| json!([]));
            let (tid, cid) = match state.resolve_target_and_context(session_id, &params) {
                Ok(v) => v,
                Err((code, msg)) => return cdp_err(id, session_id, code, &msg),
            };
            let mut payload = json!({ "cookies": cookies });
            if let Some(t) = tid {
                payload["target_id"] = json!(t);
            }
            if let Some(c) = cid {
                payload["browser_context_id"] = json!(c);
            }
            call_gui("cdp_cookies_set", payload)
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Network.clearBrowserCookies" => {
            let (tid, cid) = match state.resolve_target_and_context(session_id, &params) {
                Ok(v) => v,
                Err((code, msg)) => return cdp_err(id, session_id, code, &msg),
            };
            let mut payload = json!({});
            if let Some(t) = tid {
                payload["target_id"] = json!(t);
            }
            if let Some(c) = cid {
                payload["browser_context_id"] = json!(c);
            }
            call_gui("cdp_cookies_clear", payload)
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }

        // --- Emulation domain (real offscreen viewport resize + honest unsupported errors) ---
        "Emulation.setDeviceMetricsOverride" => {
            let tid = state.resolve_target(session_id, &params);
            let width = params
                .get("width")
                .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f.round() as i64)));
            let height = params
                .get("height")
                .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f.round() as i64)));
            let (Some(w), Some(h)) = (width, height) else {
                return cdp_err(id, session_id, -32602, "Emulation.setDeviceMetricsOverride requires numeric width and height");
            };
            if !(200..=3840).contains(&w) || !(200..=2160).contains(&h) {
                return cdp_err(
                    id,
                    session_id,
                    -32602,
                    "Emulation.setDeviceMetricsOverride width must be in 200..=3840 and height in 200..=2160",
                );
            }
            let mut payload = json!({
                "target_id": tid,
                "width": w,
                "height": h
            });
            if let Some(dsf) = params.get("deviceScaleFactor").and_then(Value::as_f64) {
                payload["device_scale_factor"] = json!(dsf);
            }
            if let Some(mobile) = params.get("mobile").and_then(Value::as_bool) {
                payload["mobile"] = json!(mobile);
            }
            call_gui("cdp_set_viewport", payload)
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Emulation.clearDeviceMetricsOverride" => {
            let tid = state.resolve_target(session_id, &params);
            call_gui("cdp_clear_viewport", json!({ "target_id": tid }))
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }

        // --- Assertion-critical unimplemented methods must fail honestly with -32601 ---
        "Fetch.enable"
        | "Fetch.continueRequest"
        | "Emulation.setGeolocationOverride"
        | "Emulation.setTimezoneOverride" => {
            Err((-32601, format!("Method not implemented in Kestrel Native CDP: {}", method)))
        }

        // --- Safe no-op acks for Playwright / Puppeteer initialization domains ---
        m if m.starts_with("Emulation.")
            || m.starts_with("Log.")
            || m.starts_with("Security.")
            || m.starts_with("Performance.")
            || m.starts_with("Accessibility.")
            || m.starts_with("Overlay.")
            || m.starts_with("Fetch.")
            || m.starts_with("Audits.")
            || m.starts_with("Animation.")
            || m.starts_with("ServiceWorker.")
            || m.starts_with("Storage.") =>
        {
            Ok(json!({}))
        }

        other => Err((-32601, format!("Method not found in Kestrel Native CDP: {}", other))),
    };

    if result.is_ok()
        && !matches!(
            method.as_str(),
            "Runtime.enable"
                | "Runtime.disable"
                | "Network.enable"
                | "Network.disable"
                | "Page.enable"
                | "Page.disable"
                | "cdp_poll_events"
        )
    {
        poll_gui_events(state, session_id);
    }

    match result {
        Ok(val) => cdp_ok(id, session_id, val),
        Err((code, msg)) => cdp_err(id, session_id, code, &msg),
    }
}

fn build_cookies_get_payload(tid: Option<String>, cid: Option<String>, params: &Value) -> Value {
    let mut payload = json!({});
    if let Some(t) = tid {
        payload["target_id"] = json!(t);
    }
    if let Some(c) = cid {
        payload["browser_context_id"] = json!(c);
    }
    if let Some(urls) = params.get("urls").and_then(Value::as_array) {
        payload["urls"] = Value::Array(urls.clone());
    }
    payload
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_loopback_host_and_origin_guard() {
        assert!(is_loopback_host(Some("127.0.0.1:9222"), 9222));
        assert!(is_loopback_host(Some("localhost:9222"), 9222));
        assert!(is_loopback_host(Some("[::1]:9222"), 9222));
        assert!(!is_loopback_host(Some("[::1]evil.example"), 9222));
        assert!(!is_loopback_host(Some("127.0.0.1:9999"), 9222));
        assert!(!is_loopback_host(Some("evil.example:9222"), 9222));
        assert!(!is_loopback_host(None, 9222));

        assert!(is_allowed_origin(None, &[]));
        assert!(!is_allowed_origin(Some(""), &[]));
        assert!(!is_allowed_origin(Some("https://evil.example"), &[]));
        assert!(is_allowed_origin(
            Some("http://localhost:3000"),
            &["http://localhost:3000".into()]
        ));
    }

    #[test]
    fn browser_version_reports_native_kestrel_webkit() {
        let v = browser_version_json(9222);
        assert!(v["Browser"].as_str().unwrap().starts_with("Kestrel/"));
        assert!(v["Browser"].as_str().unwrap().contains("WebKit"));
        assert_eq!(v["webSocketDebuggerUrl"], "ws://127.0.0.1:9222/devtools/browser");
    }

    #[test]
    fn cdp_dispatch_handles_browser_version_and_unknown_method() {
        let mut st = CdpConnState::new(9222, None, false);
        let ok = dispatch_cdp_message(r#"{"id":1,"method":"Browser.getVersion"}"#, &mut st);
        let v: Value = serde_json::from_str(&ok).unwrap();
        assert_eq!(v["id"], 1);
        assert!(v["result"]["product"].as_str().unwrap().contains("Kestrel/"));

        let ack = dispatch_cdp_message(r#"{"id":2,"method":"Emulation.setFocusEmulationEnabled","params":{"enabled":true}}"#, &mut st);
        assert!(ack.contains("\"result\":{}"));

        let bad = dispatch_cdp_message(r#"{"id":3,"method":"TotallyFake.command"}"#, &mut st);
        let bv: Value = serde_json::from_str(&bad).unwrap();
        assert_eq!(bv["error"]["code"], -32601);
    }

    #[test]
    fn cdp_navigation_blocks_ssrf_and_cometjacking() {
        let mut st = CdpConnState::new(9222, Some("tab-1".into()), false);
        let res = dispatch_cdp_message(
            r#"{"id":7,"method":"Page.navigate","params":{"url":"file:///etc/passwd"}}"#,
            &mut st,
        );
        let v: Value = serde_json::from_str(&res).unwrap();
        assert!(v["result"]["errorText"].as_str().is_some());
    }

    #[test]
    fn live_ws_handshake_and_browser_get_version_over_tcp() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let opts = Arc::new(CdpServerOptions {
            port,
            bearer_token: None,
            allowed_origins: vec![],
            allow_private_network: false,
        });
        let server = thread::spawn(move || {
            if let Ok((s, _)) = listener.accept() {
                handle_client(s, port, &opts);
            }
        });
        let mut client = ws::client_connect(&format!("127.0.0.1:{}", port), "/devtools/browser").unwrap();
        ws::write_text(&mut client, r#"{"id":10,"method":"Browser.getVersion"}"#, true).unwrap();
        let reply = ws::read_frame(&mut client, 65536).unwrap();
        let ws::WsMessage::Text(txt) = reply else { panic!("expected text frame") };
        assert!(txt.contains("Kestrel/"));
        let _ = ws::write_frame(&mut client, 0x8, &[], true);
        server.join().unwrap();
    }

    #[test]
    fn flushes_cdp_events_before_command_reply() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let opts = Arc::new(CdpServerOptions {
            port,
            bearer_token: None,
            allowed_origins: vec![],
            allow_private_network: false,
        });
        let server = thread::spawn(move || {
            if let Ok((s, _)) = listener.accept() {
                handle_client(s, port, &opts);
            }
        });
        let mut client = ws::client_connect(&format!("127.0.0.1:{}", port), "/devtools/browser").unwrap();
        ws::write_text(&mut client, r#"{"id":1,"method":"Runtime.enable"}"#, true).unwrap();
        let first = ws::read_frame(&mut client, 65536).unwrap();
        let second = ws::read_frame(&mut client, 65536).unwrap();
        let ws::WsMessage::Text(t1) = first else { panic!("expected event frame first") };
        let ws::WsMessage::Text(t2) = second else { panic!("expected reply frame second") };
        assert!(t1.contains("Runtime.executionContextCreated"), "expected event first, got: {}", t1);
        assert!(t2.contains("\"id\":1"), "expected reply second, got: {}", t2);
        let _ = ws::write_frame(&mut client, 0x8, &[], true);
        server.join().unwrap();
    }

    #[test]
    fn dom_node_cache_is_bounded_and_cleared_on_reset() {
        let mut st = CdpConnState::new(9222, Some("tab-1".into()), false);
        for i in 0..(MAX_DOM_NODES + 5) {
            st.insert_dom_node(format!("document.querySelector('#el-{}')", i));
        }
        assert!(st.dom_nodes.len() <= MAX_DOM_NODES);
        st.clear_dom_nodes();
        assert!(st.dom_nodes.is_empty());
    }

    #[test]
    fn live_ws_rejects_disallowed_origin_and_bad_bearer() {
        use std::io::Read;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let opts = Arc::new(CdpServerOptions {
            port,
            bearer_token: Some("secret-token".into()),
            allowed_origins: vec!["http://localhost:3000".into()],
            allow_private_network: false,
        });

        let opts_a = Arc::clone(&opts);
        let server = thread::spawn(move || {
            for _ in 0..2 {
                if let Ok((s, _)) = listener.accept() {
                    handle_client(s, port, &opts_a);
                }
            }
        });

        // 1. Disallowed Origin must get 403 Forbidden.
        let mut s1 = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let req1 = format!(
            "GET /devtools/browser HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nOrigin: https://evil.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            port
        );
        s1.write_all(req1.as_bytes()).unwrap();
        let mut buf1 = String::new();
        s1.read_to_string(&mut buf1).unwrap();
        assert!(buf1.starts_with("HTTP/1.1 403"), "expected 403, got: {}", buf1);

        // 2. Allowed Origin without bearer token must get 401 Unauthorized.
        let mut s2 = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let req2 = format!(
            "GET /devtools/browser HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nOrigin: http://localhost:3000\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            port
        );
        s2.write_all(req2.as_bytes()).unwrap();
        let mut buf2 = String::new();
        s2.read_to_string(&mut buf2).unwrap();
        assert!(buf2.starts_with("HTTP/1.1 401"), "expected 401, got: {}", buf2);

        server.join().unwrap();
    }

    #[test]
    fn unsupported_mutating_cdp_methods_return_method_not_found() {
        let mut state = CdpConnState::new(9222, None, false);
        for method in [
            "Page.setBypassCSP",
            "Browser.grantPermissions",
            "Browser.resetPermissions",
            "Browser.close",
        ] {
            let msg = json!({ "id": 7, "method": method, "params": {} }).to_string();
            let raw = dispatch_cdp_message(&msg, &mut state);
            let parsed: Value = serde_json::from_str(&raw).unwrap();
            assert_eq!(
                parsed["error"]["code"], -32601,
                "expected -32601 for unsupported method {method}, got {parsed}"
            );
        }

        let dl_msg = json!({
            "id": 8,
            "method": "Browser.setDownloadBehavior",
            "params": { "behavior": "allow", "downloadPath": "/tmp" }
        })
        .to_string();
        let dl_parsed: Value = serde_json::from_str(&dispatch_cdp_message(&dl_msg, &mut state)).unwrap();
        assert_eq!(dl_parsed["error"]["code"], -32601);
    }

    #[test]
    fn unsupported_assertion_critical_cdp_methods_return_method_not_found() {
        let mut st = CdpConnState::new(9222, Some("tab-1".into()), false);
        for method in [
            "Fetch.enable",
            "Fetch.continueRequest",
            "Emulation.setGeolocationOverride",
            "Emulation.setTimezoneOverride",
        ] {
            let out = dispatch_cdp_message(&json!({ "id": 9, "method": method }).to_string(), &mut st);
            let v: Value = serde_json::from_str(&out).unwrap();
            assert_eq!(v["error"]["code"], -32601, "expected -32601 for {}", method);
        }

        let bad_vp = dispatch_cdp_message(
            &json!({ "id": 10, "method": "Emulation.setDeviceMetricsOverride", "params": { "width": 50, "height": 844 } }).to_string(),
            &mut st,
        );
        let bv: Value = serde_json::from_str(&bad_vp).unwrap();
        assert_eq!(bv["error"]["code"], -32602);
    }

    #[test]
    fn resolve_target_and_context_maps_session_and_explicit_context() {
        let mut state = CdpConnState::new(9222, Some("tab-default".into()), false);
        state.browser_contexts.push("kestrel-ctx-a".into());
        state.browser_contexts.push("kestrel-ctx-override".into());
        state.sessions.insert("sess-a".into(), "tab-a".into());
        state.target_contexts.insert("tab-a".into(), "kestrel-ctx-a".into());

        // Via sessionId -> targetId -> target_contexts
        let (tid, cid) = state.resolve_target_and_context(Some("sess-a"), &json!({})).unwrap();
        assert_eq!(tid.as_deref(), Some("tab-a"));
        assert_eq!(cid.as_deref(), Some("kestrel-ctx-a"));

        // Explicit browserContextId (with whitespace) overrides target mapping
        let (tid2, cid2) = state
            .resolve_target_and_context(
                Some("sess-a"),
                &json!({ "browserContextId": "  kestrel-ctx-override  " }),
            )
            .unwrap();
        assert_eq!(tid2.as_deref(), Some("tab-a"));
        assert_eq!(cid2.as_deref(), Some("kestrel-ctx-override"));

        // Unknown browserContextId is rejected with -32000
        let err = state
            .resolve_target_and_context(
                Some("sess-a"),
                &json!({ "browserContextId": "kestrel-ctx-missing" }),
            )
            .unwrap_err();
        assert_eq!(err.0, -32000);

        // Default target without mapped context returns None context
        let (tid3, cid3) = state.resolve_target_and_context(None, &json!({})).unwrap();
        assert_eq!(tid3.as_deref(), Some("tab-default"));
        assert_eq!(cid3, None);
    }

    #[test]
    fn dispatch_rejects_unknown_or_disposed_browser_context_id() {
        let mut state = CdpConnState::new(9222, None, false);
        for (method, params) in [
            ("Target.createTarget", json!({ "url": "about:blank", "browserContextId": "  kestrel-ctx-ghost  " })),
            ("Target.disposeBrowserContext", json!({ "browserContextId": "kestrel-ctx-ghost" })),
            ("Network.getCookies", json!({ "browserContextId": "kestrel-ctx-ghost" })),
            ("Network.setCookies", json!({ "browserContextId": "kestrel-ctx-ghost", "cookies": [] })),
            ("Network.clearBrowserCookies", json!({ "browserContextId": "kestrel-ctx-ghost" })),
        ] {
            let msg = json!({ "id": 42, "method": method, "params": params }).to_string();
            let parsed: Value = serde_json::from_str(&dispatch_cdp_message(&msg, &mut state)).unwrap();
            assert_eq!(
                parsed["error"]["code"], -32000,
                "expected -32000 for unknown context in {method}, got {parsed}"
            );
        }
    }

    #[test]
    fn dispose_context_state_cleans_targets_sessions_and_emits_events() {
        let mut state = CdpConnState::new(9222, Some("tab-ctx".into()), false);
        state.browser_contexts.push("kestrel-ctx-1".into());
        state.target_contexts.insert("tab-ctx".into(), "kestrel-ctx-1".into());
        state.target_urls.insert("tab-ctx".into(), "https://example.com".into());
        state.sessions.insert("sess-ctx".into(), "tab-ctx".into());
        let _ = state.insert_dom_node_with_selector(
            "document.querySelector('#a')".into(),
            "#a".into(),
            0,
        );
        assert!(!state.dom_nodes.is_empty());
        assert!(!state.dom_node_selectors.is_empty());

        // Keep an unrelated target intact.
        state.target_urls.insert("tab-keep".into(), "https://keep.example".into());
        state.sessions.insert("sess-keep".into(), "tab-keep".into());

        state.dispose_context_state("kestrel-ctx-1");

        assert!(!state.browser_contexts.contains(&"kestrel-ctx-1".to_string()));
        assert!(!state.target_contexts.contains_key("tab-ctx"));
        assert!(!state.target_urls.contains_key("tab-ctx"));
        assert!(!state.sessions.contains_key("sess-ctx"));
        assert_eq!(state.default_target_id, None);
        assert!(state.dom_nodes.is_empty());
        assert!(state.dom_node_selectors.is_empty());
        assert!(state.target_urls.contains_key("tab-keep"));
        assert!(state.sessions.contains_key("sess-keep"));

        let methods: Vec<&str> = state
            .out_events
            .iter()
            .filter_map(|e| e.get("method").and_then(Value::as_str))
            .collect();
        assert!(methods.contains(&"Target.detachedFromTarget"));
        assert!(methods.contains(&"Target.targetDestroyed"));
    }

    #[test]
    fn target_info_json_reports_assigned_browser_context_id() {
        let info = target_info_json("t1", "Title", "https://example.com", true, "kestrel-ctx-99");
        assert_eq!(info["browserContextId"], "kestrel-ctx-99");
        let default_info = target_info_json("t2", "Default", "about:blank", false, DEFAULT_CONTEXT_ID);
        assert_eq!(default_info["browserContextId"], DEFAULT_CONTEXT_ID);
    }

    #[test]
    fn cdp_private_network_opt_in_allows_loopback_keeps_imds_blocked() {
        let mut default_state = CdpConnState::new(9222, Some("tab-1".into()), false);
        let r_default = dispatch_cdp_message(
            r#"{"id":1,"method":"Page.navigate","params":{"url":"http://127.0.0.1:3000/"}}"#,
            &mut default_state,
        );
        assert!(r_default.contains("errorText"));

        let mut opt_in = CdpConnState::new(9222, Some("tab-1".into()), true);
        let r_loopback = dispatch_cdp_message(
            r#"{"id":2,"method":"Page.navigate","params":{"url":"http://127.0.0.1:3000/"}}"#,
            &mut opt_in,
        );
        assert!(!r_loopback.contains("errorText"), "expected loopback to pass URL guard, got: {r_loopback}");

        for blocked in [
            "http://169.254.169.254/latest/meta-data/",
            "http://metadata.google.internal/computeMetadata/v1/",
            "http://0.0.0.0:8080/",
            "http://[fe80::1]/",
            "http://[fd00:ec2::254]/latest/meta-data/",
        ] {
            let msg = json!({ "id": 3, "method": "Page.navigate", "params": { "url": blocked } }).to_string();
            let r_imds = dispatch_cdp_message(&msg, &mut opt_in);
            assert!(r_imds.contains("IMDS"), "expected IMDS block for {blocked}, got: {r_imds}");
        }
    }

    #[test]
    fn cdp_screencast_methods_are_routed_not_method_not_found() {
        let mut st = CdpConnState::new(9222, Some("tab-1".into()), false);
        for (method, params) in [
            ("Page.startScreencast", json!({ "format": "jpeg", "quality": 70, "maxWidth": 640 })),
            ("Page.screencastFrameAck", json!({ "sessionId": 1 })),
            ("Page.stopScreencast", json!({})),
        ] {
            let raw = dispatch_cdp_message(
                &json!({ "id": 55, "method": method, "params": params }).to_string(),
                &mut st,
            );
            let parsed: Value = serde_json::from_str(&raw).unwrap();
            let err_code = parsed.get("error").and_then(|e| e.get("code")).and_then(Value::as_i64);
            assert_ne!(
                err_code,
                Some(-32601),
                "expected {method} to be routed, got {parsed}"
            );
        }
    }

    #[test]
    fn cdp_dialogs_and_file_inputs_are_routed_and_validate_files() {
        let mut st = CdpConnState::new(9222, Some("tab-1".into()), false);

        // Page.handleJavaScriptDialog is routed (not -32601).
        let dlg_raw = dispatch_cdp_message(
            &json!({ "id": 60, "method": "Page.handleJavaScriptDialog", "params": { "accept": true, "promptText": "hi" } }).to_string(),
            &mut st,
        );
        let dlg: Value = serde_json::from_str(&dlg_raw).unwrap();
        assert_ne!(dlg.get("error").and_then(|e| e.get("code")).and_then(Value::as_i64), Some(-32601));

        // DOM.setFileInputFiles rejects empty files array with -32602.
        let empty_raw = dispatch_cdp_message(
            &json!({ "id": 61, "method": "DOM.setFileInputFiles", "params": { "files": [] } }).to_string(),
            &mut st,
        );
        let empty: Value = serde_json::from_str(&empty_raw).unwrap();
        assert_eq!(empty["error"]["code"], -32602);

        // DOM.setFileInputFiles rejects unknown nodeId with -32000.
        let bad_node_raw = dispatch_cdp_message(
            &json!({ "id": 62, "method": "DOM.setFileInputFiles", "params": { "nodeId": 999, "files": ["/tmp/a.txt"] } }).to_string(),
            &mut st,
        );
        let bad_node: Value = serde_json::from_str(&bad_node_raw).unwrap();
        assert_eq!(bad_node["error"]["code"], -32000);

        // DOM.setFileInputFiles with valid selector is routed (not -32601).
        let nid = st.insert_dom_node_with_selector(
            "document.querySelector(\"input[type='file']\")".into(),
            "input[type='file']".into(),
            0,
        );
        let file_raw = dispatch_cdp_message(
            &json!({ "id": 63, "method": "DOM.setFileInputFiles", "params": { "nodeId": nid, "files": ["/tmp/a.txt"] } }).to_string(),
            &mut st,
        );
        let file_val: Value = serde_json::from_str(&file_raw).unwrap();
        assert_ne!(file_val.get("error").and_then(|e| e.get("code")).and_then(Value::as_i64), Some(-32601));
    }

    #[test]
    fn hover_mouse_move_js_dispatches_pointer_and_mouse_transitions() {
        let js = hover_mouse_move_js(42.5, 99.0);
        assert!(js.contains("window.__kestrelHoveredEl"));
        assert!(js.contains("pointerout"));
        assert!(js.contains("mouseout"));
        assert!(js.contains("pointerleave"));
        assert!(js.contains("mouseleave"));
        assert!(js.contains("pointerover"));
        assert!(js.contains("mouseover"));
        assert!(js.contains("pointerenter"));
        assert!(js.contains("mouseenter"));
        assert!(js.contains("mousemove"));
        assert!(js.contains("pointerId:1"));
        assert!(js.contains("isPrimary:true"));
        assert!(js.contains("parentElement"));
        assert!(js.contains("contains("));
        assert!(js.contains("42.5"));
        assert!(js.contains("99"));
    }

    #[test]
    fn cdp_enable_disable_flags_track_event_polling() {
        let mut st = CdpConnState::new(9222, Some("tab-1".into()), false);
        assert!(!st.runtime_enabled);
        assert!(!st.network_enabled);
        assert!(!st.page_enabled);
        assert!(st.target_console_cursors.is_empty());
        assert!(st.target_network_cursors.is_empty());
        assert_eq!(st.alloc_request_id(), "kestrel-req-1");
        assert_eq!(st.alloc_request_id(), "kestrel-req-2");

        let _ = dispatch_cdp_message(r#"{"id":1,"method":"Runtime.enable"}"#, &mut st);
        assert!(st.runtime_enabled);
        let _ = dispatch_cdp_message(r#"{"id":2,"method":"Network.enable"}"#, &mut st);
        assert!(st.network_enabled);
        let _ = dispatch_cdp_message(r#"{"id":3,"method":"Page.enable"}"#, &mut st);
        assert!(st.page_enabled);

        let _ = dispatch_cdp_message(r#"{"id":4,"method":"Runtime.disable"}"#, &mut st);
        assert!(!st.runtime_enabled);
        let _ = dispatch_cdp_message(r#"{"id":5,"method":"Network.disable"}"#, &mut st);
        assert!(!st.network_enabled);
        let _ = dispatch_cdp_message(r#"{"id":6,"method":"Page.disable"}"#, &mut st);
        assert!(!st.page_enabled);

        // Verify per-target cursors are cleaned up on dispose_context_state.
        st.browser_contexts.push("ctx-cur".into());
        st.target_contexts.insert("tab-cur".into(), "ctx-cur".into());
        st.target_console_cursors.insert("tab-cur".into(), 10);
        st.target_network_cursors.insert("tab-cur".into(), 20);
        st.target_console_cursors.insert("tab-other".into(), 30);
        st.dispose_context_state("ctx-cur");
        assert!(!st.target_console_cursors.contains_key("tab-cur"));
        assert!(!st.target_network_cursors.contains_key("tab-cur"));
        assert_eq!(st.target_console_cursors.get("tab-other"), Some(&30));
    }

    #[test]
    fn build_cookies_get_payload_forwards_urls_array() {
        let with_urls = build_cookies_get_payload(
            Some("tab-1".into()),
            Some("ctx-1".into()),
            &json!({ "urls": ["https://a.example", "https://b.example/path"] }),
        );
        assert_eq!(with_urls["target_id"], json!("tab-1"));
        assert_eq!(with_urls["browser_context_id"], json!("ctx-1"));
        assert_eq!(
            with_urls["urls"],
            json!(["https://a.example", "https://b.example/path"])
        );

        let without_urls = build_cookies_get_payload(None, None, &json!({}));
        assert!(without_urls.get("urls").is_none());

        let non_array_urls = build_cookies_get_payload(
            None,
            None,
            &json!({ "urls": "https://a.example" }),
        );
        assert!(non_array_urls.get("urls").is_none());
    }
}
