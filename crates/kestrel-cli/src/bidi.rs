use crate::core_ffi::{camel, router, shield, url_guard};
use crate::{util, ws};
use serde_json::{json, Value};
use std::io::Write;
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use uuid::Uuid;

const MAX_BIDI_CONNECTIONS: usize = 16;
const BIDI_THREAD_STACK_BYTES: usize = 1024 * 1024;

struct ConnGuard(Arc<AtomicUsize>);
impl Drop for ConnGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Local, origin-authenticated WebDriver BiDi WebSocket server (`ws://127.0.0.1:<port>/session`).
/// Enforces PRD FR-13 / OWASP ASI07:
/// - Strictly binds to 127.0.0.1 (never 0.0.0.0)
/// - Rejects browser cross-origin `Origin:` headers (stops drive-by webpage hijacks)
/// - Requires ephemeral bearer token (via `Authorization: Bearer <tok>` or JSON `"token"`)
pub fn run_bidi_server(port: u16) -> std::io::Result<()> {
    let listener = TcpListener::bind(("127.0.0.1", port))?;
    let bound_port = listener.local_addr()?.port();
    let token = Uuid::new_v4().simple().to_string();

    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "protocol": "WebDriver BiDi (RFC 6455 WebSocket)",
            "endpoint": format!("ws://127.0.0.1:{}/session", bound_port),
            "bearer_token": token,
            "exposure": "loopback-only + origin-guard (ASI07 compliant)"
        }))
        .unwrap()
    );

    let allowed_origins: Arc<Vec<String>> = Arc::new(
        std::env::var("KESTREL_BIDI_ALLOWED_ORIGINS")
            .unwrap_or_default()
            .split(',')
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect(),
    );

    let active_conns = Arc::new(AtomicUsize::new(0));
    for stream in listener.incoming().flatten() {
        if active_conns.fetch_add(1, Ordering::AcqRel) >= MAX_BIDI_CONNECTIONS {
            active_conns.fetch_sub(1, Ordering::AcqRel);
            let mut s = stream;
            let _ = s.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            continue;
        }
        let tok = token.clone();
        let origins = Arc::clone(&allowed_origins);
        let guard = ConnGuard(Arc::clone(&active_conns));
        let mut fallback = stream.try_clone().ok();
        let spawned = std::thread::Builder::new()
            .name("kestrel-bidi".into())
            .stack_size(BIDI_THREAD_STACK_BYTES)
            .spawn(move || {
                let _guard = guard;
                handle_bidi_client(stream, &tok, &origins);
            });
        if spawned.is_err() {
            if let Some(ref mut s) = fallback {
                let _ = s.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }
        }
    }
    Ok(())
}

fn is_loopback_host(host: Option<&str>, expected_port: u16) -> bool {
    util::is_valid_loopback_host(host, expected_port)
}

fn is_allowed_origin(origin: Option<&str>, allowlist: &[String]) -> bool {
    util::is_allowed_origin(origin, allowlist)
}

fn handle_bidi_client(mut stream: TcpStream, expected_token: &str, allowed_origins: &[String]) {
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(15)));
    let _ = stream.set_write_timeout(Some(std::time::Duration::from_secs(10)));
    let mut reader = std::io::BufReader::new(match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });
    let Some(head) = util::parse_http_request_head(&mut reader, 64) else {
        return;
    };
    let ws_key = head.header("sec-websocket-key").map(String::from);
    let origin = head.header("origin").map(String::from);
    let host = head.header("host");
    let header_token = head.header("authorization").and_then(|val| {
        val.strip_prefix("Bearer ")
            .or_else(|| val.strip_prefix("bearer "))
            .map(|b| b.trim().to_string())
    });

    if head.has_duplicate_security_headers() {
        let _ = stream.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }
    let bound_port = stream.local_addr().map(|a| a.port()).unwrap_or(0);
    if !is_loopback_host(host, bound_port) || !is_allowed_origin(origin.as_deref(), allowed_origins) {
        let _ = stream.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }

    // Header-only bearer authentication (no query-string token leakage).
    let presented_token = header_token.as_deref().unwrap_or("");
    let pre_authed = !presented_token.is_empty()
        && util::constant_time_eq(presented_token.as_bytes(), expected_token.as_bytes());

    let ws_path = head.target.split('?').next().unwrap_or("");
    let is_ws_upgrade = head
        .header("upgrade")
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"))
        && head
            .header("connection")
            .is_some_and(|v| v.to_ascii_lowercase().contains("upgrade"));

    if let Some(key) = ws_key {
        if head.method != "GET" {
            let _ = stream.write_all(b"HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        if !is_ws_upgrade {
            let _ = stream.write_all(b"HTTP/1.1 426 Upgrade Required\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        if ws_path != "/session" && !ws_path.starts_with("/session/") {
            let _ = stream.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        if !pre_authed {
            let _ = stream.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        let accept = ws::compute_accept_key(&key);
        let resp = format!(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {}\r\n\r\n",
            accept
        );
        if stream.write_all(resp.as_bytes()).is_err() {
            return;
        }
        let _ = stream.flush();
        let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(120)));

        loop {
            match ws::read_server_frame(&mut reader, 1024 * 1024) {
                Ok(ws::WsMessage::Text(txt)) => {
                    if txt.trim().is_empty() {
                        continue;
                    }
                    let reply = process_bidi_json(&txt, expected_token, pre_authed);
                    if ws::write_text(&mut stream, &reply, false).is_err() {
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
    } else {
        let _ = stream.write_all(b"HTTP/1.1 426 Upgrade Required\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }
}

fn process_bidi_json(raw: &str, expected_token: &str, header_authed: bool) -> String {
    let Ok(msg) = serde_json::from_str::<Value>(raw) else {
        return json!({ "type": "error", "error": "invalid argument", "message": "Malformed JSON" }).to_string();
    };
    let id = msg.get("id").cloned().unwrap_or(Value::Null);
    let tok = msg.get("token").and_then(Value::as_str).unwrap_or("");
    let tok_ok = !tok.is_empty() && util::constant_time_eq(tok.as_bytes(), expected_token.as_bytes());
    if !header_authed && !tok_ok {
        return json!({
            "type": "error",
            "id": id,
            "error": "invalid session",
            "message": "Missing or invalid ephemeral bearer token (ASI07)"
        })
        .to_string();
    }
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));
    let result = match method {
        "session.status" => json!({ "ready": true, "transport": "websocket", "message": "Kestrel BiDi ready" }),
        "browsingContext.navigate" => {
            let url = params.get("url").and_then(Value::as_str).unwrap_or("");
            let v = url_guard::validate_url(url, "agent_readonly");
            let _ = camel::audit_append(
                "bidi",
                "webdriver",
                "navigate",
                url,
                if v.allowed { "allowed" } else { "blocked" },
                v.reason.as_deref().unwrap_or("ok"),
            );
            json!(v)
        }
        "browsingContext.getTree" => json!({
            "contexts": [{ "context": "active", "url": "kestrel://start", "shield": shield::get_stats() }]
        }),
        "kestrel.axSnapshot" => {
            let html = params.get("html").and_then(Value::as_str).unwrap_or("");
            let url = params.get("url").and_then(Value::as_str).unwrap_or("about:blank");
            json!(router::html_to_axtree(html, url, 64))
        }
        _ => json!({ "error": "unknown command", "method": method }),
    };
    json!({ "type": "success", "id": id, "result": result }).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_external_web_origins() {
        assert!(!is_allowed_origin(Some("https://evil.example"), &[]));
        assert!(!is_allowed_origin(Some("null"), &[]));
        assert!(!is_allowed_origin(Some("http://localhost.evil.com"), &[]));
        assert!(!is_allowed_origin(Some("http://127.0.0.1.evil.com:8080"), &[]));
        assert!(!is_allowed_origin(Some("http://127.0.0.1:8080"), &[]));
        assert!(!is_allowed_origin(Some("http://localhost:3000"), &[]));
        assert!(!is_allowed_origin(Some(""), &[]));
        assert!(is_allowed_origin(None, &[]));
        assert!(is_loopback_host(Some("127.0.0.1:9222"), 9222));
        assert!(is_loopback_host(Some("localhost:9222"), 9222));
        assert!(is_loopback_host(Some("[::1]:9222"), 9222));
        assert!(!is_loopback_host(Some("[::1]evil.example"), 9222));
        assert!(!is_loopback_host(Some("evil.example:9222"), 9222));
    }

    #[test]
    fn requires_valid_bearer_token() {
        let bad = process_bidi_json(r#"{"id":1,"method":"session.status"}"#, "secret-tok", false);
        assert!(bad.contains("invalid session"));
        let ok = process_bidi_json(r#"{"id":2,"method":"session.status","token":"secret-tok"}"#, "secret-tok", false);
        assert!(ok.contains("\"ready\":true"));
        assert!(ok.contains("\"transport\":\"websocket\""));
    }
}
