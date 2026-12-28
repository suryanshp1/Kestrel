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
const CDP_THREAD_STACK_BYTES: usize = 256 * 1024;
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
}

/// Per-connection CDP state tracking flat `sessionId` mappings, target URLs, and DOM node refs.
struct CdpConnState {
    bound_port: u16,
    default_target_id: Option<String>,
    sessions: HashMap<String, String>, // sessionId -> targetId
    target_urls: HashMap<String, String>, // targetId -> last known URL
    auto_attach: bool,
    discover_targets: bool,
    lifecycle_enabled: bool,
    browser_contexts: Vec<String>,
    next_node_id: u64,
    dom_nodes: std::collections::BTreeMap<u64, String>, // nodeId -> CSS selector expression in page
    next_loader_id: u64,
    next_script_id: u64,
    preload_scripts: Vec<(String, String)>, // (identifier, source)
    next_ctx_id: u64,
    out_events: Vec<Value>,
}

impl CdpConnState {
    fn new(bound_port: u16, default_target_id: Option<String>) -> Self {
        Self {
            bound_port,
            default_target_id,
            sessions: HashMap::new(),
            target_urls: HashMap::new(),
            auto_attach: false,
            discover_targets: false,
            lifecycle_enabled: false,
            browser_contexts: vec![DEFAULT_CONTEXT_ID.to_string()],
            next_node_id: 2,
            dom_nodes: std::collections::BTreeMap::new(),
            next_loader_id: 1,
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

    fn clear_dom_nodes(&mut self) {
        self.dom_nodes.clear();
    }

    fn insert_dom_node(&mut self, expr: String) -> u64 {
        if self.dom_nodes.len() >= MAX_DOM_NODES {
            self.dom_nodes.pop_first();
        }
        let nid = self.next_node_id;
        self.next_node_id += 1;
        self.dom_nodes.insert(nid, expr);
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

fn target_info_json(target_id: &str, title: &str, url: &str, attached: bool) -> Value {
    json!({
        "targetId": target_id,
        "type": "page",
        "title": title,
        "url": url,
        "attached": attached,
        "canAccessOpener": false,
        "browserContextId": DEFAULT_CONTEXT_ID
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

    if is_ws && (path == "/devtools/browser" || path.starts_with("/devtools/browser/") || path.starts_with("/devtools/page/")) {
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
        let mut state = CdpConnState::new(bound_port, default_target);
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
            let target_url = if qs.is_empty() { "about:blank" } else { qs };
            if target_url != "about:blank" {
                let guard = url_guard::validate_url(target_url, "agent_readonly");
                if !guard.allowed {
                    let reason = guard.reason.unwrap_or_else(|| "Blocked by Kestrel URL Guard".into());
                    let _ = camel::audit_append("cdp", "http", "create_target", target_url, "blocked", &reason);
                    write_json(&mut stream, "403 Forbidden", &json!({ "error": reason }));
                    return;
                }
            }
            match call_gui("cdp_create_target", json!({ "url": target_url })) {
                Ok(res) => {
                    let id = res.get("targetId").and_then(Value::as_str).unwrap_or("");
                    let title = res.get("title").and_then(Value::as_str).unwrap_or("");
                    let url = res.get("url").and_then(Value::as_str).unwrap_or(target_url);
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
            state.browser_contexts.push(cid.clone());
            Ok(json!({ "browserContextId": cid }))
        }
        "Target.disposeBrowserContext" => {
            if let Some(cid) = params.get("browserContextId").and_then(Value::as_str) {
                state.browser_contexts.retain(|c| c != cid);
            }
            Ok(json!({}))
        }
        "Target.getTargets" => {
            let targets: Vec<Value> = live_targets()
                .into_iter()
                .map(|(tid, title, url, attached)| target_info_json(&tid, &title, &url, attached))
                .collect();
            Ok(json!({ "targetInfos": targets }))
        }
        "Target.getTargetInfo" => {
            let wanted = state.resolve_target(session_id, &params);
            let found = live_targets()
                .into_iter()
                .find(|(tid, _, _, _)| wanted.as_deref() == Some(tid.as_str()));
            if let Some((tid, title, url, attached)) = found {
                Ok(json!({ "targetInfo": target_info_json(&tid, &title, &url, attached) }))
            } else {
                let fallback_id = wanted.unwrap_or_else(|| "browser".to_string());
                Ok(json!({ "targetInfo": target_info_json(&fallback_id, "Kestrel", "about:blank", false) }))
            }
        }
        "Target.setDiscoverTargets" => {
            state.discover_targets = params.get("discover").and_then(Value::as_bool).unwrap_or(false);
            if state.discover_targets {
                for (tid, title, url, attached) in live_targets() {
                    state.target_urls.insert(tid.clone(), url.clone());
                    state.emit(
                        "Target.targetCreated",
                        json!({ "targetInfo": target_info_json(&tid, &title, &url, attached) }),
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
                    let sid = state.ensure_session_for(&tid);
                    state.emit(
                        "Target.attachedToTarget",
                        json!({
                            "sessionId": sid,
                            "targetInfo": target_info_json(&tid, &title, &url, true),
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
            if url != "about:blank" {
                let guard = url_guard::validate_url(url, "agent_readonly");
                if !guard.allowed {
                    let reason = guard.reason.unwrap_or_else(|| "Blocked by Kestrel URL Guard".into());
                    let _ = camel::audit_append("cdp", "playwright", "create_target", url, "blocked", &reason);
                    return cdp_err(id, session_id, -32000, &reason);
                }
            }
            match call_gui("cdp_create_target", json!({ "url": url, "background": bg })) {
                Ok(res) => {
                    let tid = res.get("targetId").and_then(Value::as_str).unwrap_or("").to_string();
                    let live_url = res.get("url").and_then(Value::as_str).unwrap_or(url).to_string();
                    let title = res.get("title").and_then(Value::as_str).unwrap_or("").to_string();
                    let _ = camel::audit_append("cdp", "playwright", "create_target", &live_url, "ok", "Native WKWebView CDP target");
                    state.default_target_id = Some(tid.clone());
                    state.target_urls.insert(tid.clone(), live_url.clone());
                    let info = target_info_json(&tid, &title, &live_url, state.auto_attach);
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
                state.emit(
                    "Target.attachedToTarget",
                    json!({
                        "sessionId": sid,
                        "targetInfo": target_info_json(&tid, "", &url, true),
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
            let tid = state.resolve_target(session_id, &params).unwrap_or_default();
            let url = state.target_urls.get(&tid).cloned().unwrap_or_else(|| "about:blank".into());
            if !tid.is_empty() {
                state.emit_lifecycle(&tid, &url, session_id);
            }
            Ok(json!({}))
        }
        "Page.disable" => Ok(json!({})),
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
        "Page.setBypassCSP" | "Page.handleJavaScriptDialog" => {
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
            if url != "about:blank" {
                let guard = url_guard::validate_url(url, "agent_readonly");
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
            }
            let tid = state.resolve_target(session_id, &params);
            match call_gui("cdp_navigate", json!({ "target_id": tid, "url": url })) {
                Ok(res) => {
                    let frame_id = res
                        .get("frameId")
                        .and_then(Value::as_str)
                        .map(String::from)
                        .or(tid)
                        .unwrap_or_else(|| "main".into());
                    let live_url = res.get("url").and_then(Value::as_str).unwrap_or(url).to_string();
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
            call_gui(
                "cdp_screenshot",
                json!({ "target_id": tid, "format": fmt, "quality": quality }),
            )
            .map(|r| json!({ "data": r.get("data").and_then(Value::as_str).unwrap_or("") }))
            .map_err(|e| (-32000, e))
        }
        "Page.printToPDF" => {
            let tid = state.resolve_target(session_id, &params);
            call_gui("cdp_print_pdf", json!({ "target_id": tid }))
                .map(|r| json!({ "data": r.get("data").and_then(Value::as_str).unwrap_or("") }))
                .map_err(|e| (-32000, e))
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
        "Page.getLayoutMetrics" => Ok(json!({
            "layoutViewport": { "pageX": 0, "pageY": 0, "clientWidth": 1280, "clientHeight": 800 },
            "visualViewport": { "offsetX": 0, "offsetY": 0, "pageX": 0, "pageY": 0, "clientWidth": 1280, "clientHeight": 800, "scale": 1, "zoom": 1 },
            "contentSize": { "x": 0, "y": 0, "width": 1280, "height": 800 },
            "cssLayoutViewport": { "pageX": 0, "pageY": 0, "clientWidth": 1280, "clientHeight": 800 },
            "cssVisualViewport": { "offsetX": 0, "offsetY": 0, "pageX": 0, "pageY": 0, "clientWidth": 1280, "clientHeight": 800, "scale": 1, "zoom": 1 },
            "cssContentSize": { "x": 0, "y": 0, "width": 1280, "height": 800 }
        })),

        // --- Runtime domain ---
        "Runtime.enable" => {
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
        "Runtime.disable"
        | "Runtime.runIfWaitingForDebugger"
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
                    let nid = state.insert_dom_node(format!("document.querySelector({})", sel_json));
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
                        let nid = state.insert_dom_node(format!("document.querySelectorAll({})[{}]", sel_json, i));
                        ids.push(nid);
                    }
                    Ok(json!({ "nodeIds": ids }))
                }
                Err(e) => Err((-32000, e)),
            }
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
                "mousePressed" => format!(
                    "(() => {{ const el = document.elementFromPoint({x}, {y}); if (!el) return false; el.dispatchEvent(new MouseEvent('mousedown', {{bubbles:true,cancelable:true,clientX:{x},clientY:{y}}})); return true; }})()"
                ),
                "mouseReleased" => format!(
                    "(() => {{ const el = document.elementFromPoint({x}, {y}); if (!el) return false; el.dispatchEvent(new MouseEvent('mouseup', {{bubbles:true,cancelable:true,clientX:{x},clientY:{y}}})); el.dispatchEvent(new MouseEvent('click', {{bubbles:true,cancelable:true,clientX:{x},clientY:{y}}})); if (typeof el.focus === 'function') el.focus(); return true; }})()"
                ),
                _ => format!(
                    "(() => {{ const el = document.elementFromPoint({x}, {y}); if (!el) return false; el.dispatchEvent(new MouseEvent('mousemove', {{bubbles:true,clientX:{x},clientY:{y}}})); return true; }})()"
                ),
            };
            let _ = eval_on_gui(tid.as_deref(), &expr, false);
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
        "Network.enable"
        | "Network.disable"
        | "Network.setExtraHTTPHeaders"
        | "Network.setUserAgentOverride"
        | "Network.setCacheDisabled"
        | "Network.emulateNetworkConditions" => Ok(json!({})),
        "Network.getCookies" => call_gui("cdp_cookies_get", json!({}))
            .map(|r| json!({ "cookies": r.get("cookies").cloned().unwrap_or_else(|| json!([])) }))
            .map_err(|e| (-32000, e)),
        "Network.setCookies" => {
            let cookies = params.get("cookies").cloned().unwrap_or_else(|| json!([]));
            call_gui("cdp_cookies_set", json!({ "cookies": cookies }))
                .map(|_| json!({}))
                .map_err(|e| (-32000, e))
        }
        "Network.clearBrowserCookies" => call_gui("cdp_cookies_clear", json!({}))
            .map(|_| json!({}))
            .map_err(|e| (-32000, e)),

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

    match result {
        Ok(val) => cdp_ok(id, session_id, val),
        Err((code, msg)) => cdp_err(id, session_id, code, &msg),
    }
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
        let mut st = CdpConnState::new(9222, None);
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
        let mut st = CdpConnState::new(9222, Some("tab-1".into()));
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
        let mut st = CdpConnState::new(9222, Some("tab-1".into()));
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
        let mut state = CdpConnState::new(9222, None);
        for method in [
            "Page.setBypassCSP",
            "Page.handleJavaScriptDialog",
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
}
