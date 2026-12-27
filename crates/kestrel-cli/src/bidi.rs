use kestrel_core::{camel, router, shield, url_guard, util, ws};
use serde_json::{json, Value};
use std::io::Write;
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use uuid::Uuid;

const MAX_BIDI_CONNECTIONS: usize = 16;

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

    let active_conns = Arc::new(AtomicUsize::new(0));
    for stream in listener.incoming().flatten() {
        if active_conns.fetch_add(1, Ordering::AcqRel) >= MAX_BIDI_CONNECTIONS {
            active_conns.fetch_sub(1, Ordering::AcqRel);
            let mut s = stream;
            let _ = s.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            continue;
        }
        let tok = token.clone();
        let counter = Arc::clone(&active_conns);
        std::thread::spawn(move || {
            handle_bidi_client(stream, &tok);
            counter.fetch_sub(1, Ordering::AcqRel);
        });
    }
    Ok(())
}

fn is_allowed_origin(origin: Option<&str>) -> bool {
    let Some(raw) = origin.map(str::trim).filter(|s| !s.is_empty()) else {
        return true; // Non-browser local CLI/SDK client
    };
    let lower = raw.to_ascii_lowercase();
    let Some(rest) = lower.strip_prefix("http://") else {
        // Reject `null`, `file://`, `https://`, and arbitrary schemes from browser contexts.
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = if authority.starts_with('[') {
        authority.split(']').next().map(|h| format!("{}]", h)).unwrap_or_default()
    } else {
        authority.split(':').next().unwrap_or("").to_string()
    };
    matches!(host.as_str(), "127.0.0.1" | "localhost" | "[::1]")
}

fn extract_query_token(request_line: &str) -> Option<String> {
    let target = request_line.split_whitespace().nth(1)?;
    let query = target.split_once('?')?.1;
    for pair in query.split('&') {
        if let Some(val) = pair.strip_prefix("token=") {
            if !val.is_empty() {
                return Some(val.to_string());
            }
        }
    }
    None
}

fn handle_bidi_client(mut stream: TcpStream, expected_token: &str) {
    let mut reader = std::io::BufReader::new(match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });
    let Some(head) = util::parse_http_request_head(&mut reader, 64) else {
        return;
    };
    let request_line = head.raw_request_line.clone();
    let ws_key = head.header("sec-websocket-key").map(String::from);
    let origin = head.header("origin").map(String::from);
    let header_token = head.header("authorization").and_then(|val| {
        val.strip_prefix("Bearer ")
            .or_else(|| val.strip_prefix("bearer "))
            .map(|b| b.trim().to_string())
    });

    if !is_allowed_origin(origin.as_deref()) {
        let _ = stream.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }

    let query_token = extract_query_token(&request_line);
    let presented_token = header_token.as_deref().or(query_token.as_deref()).unwrap_or("");
    let pre_authed = !presented_token.is_empty()
        && util::constant_time_eq(presented_token.as_bytes(), expected_token.as_bytes());

    if let Some(key) = ws_key {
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

        loop {
            match ws::read_frame(&mut reader, 1024 * 1024) {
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
        // Plain newline-delimited JSON-RPC fallback over loopback only (still token-gated).
        let _ = writeln!(stream, "{}", process_bidi_json(&request_line, expected_token, header_token.as_deref() == Some(expected_token)));
    }
}

fn process_bidi_json(raw: &str, expected_token: &str, header_authed: bool) -> String {
    let Ok(msg) = serde_json::from_str::<Value>(raw) else {
        return json!({ "type": "error", "error": "invalid argument", "message": "Malformed JSON" }).to_string();
    };
    let id = msg.get("id").cloned().unwrap_or(Value::Null);
    let tok = msg.get("token").and_then(Value::as_str).unwrap_or("");
    if !header_authed && tok != expected_token {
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
        assert!(!is_allowed_origin(Some("https://evil.example")));
        assert!(!is_allowed_origin(Some("null")));
        assert!(!is_allowed_origin(Some("http://localhost.evil.com")));
        assert!(!is_allowed_origin(Some("http://127.0.0.1.evil.com:8080")));
        assert!(is_allowed_origin(None));
        assert!(is_allowed_origin(Some("http://127.0.0.1:8080")));
        assert!(is_allowed_origin(Some("http://localhost:3000")));
        assert!(is_allowed_origin(Some("http://[::1]:9222")));
    }

    #[test]
    fn extracts_query_token() {
        assert_eq!(extract_query_token("GET /session?token=abc123 HTTP/1.1").as_deref(), Some("abc123"));
        assert_eq!(extract_query_token("GET /session?foo=1&token=xyz HTTP/1.1").as_deref(), Some("xyz"));
        assert_eq!(extract_query_token("GET /session HTTP/1.1"), None);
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
