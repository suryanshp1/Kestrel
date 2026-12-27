use crate::camel;
use crate::shield;
use crate::url_guard;
use crate::util::{constant_time_eq, lock_or_recover};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::thread;
use std::time::Duration;
use url::Url;
use uuid::Uuid;

const MAX_ACTIVE_CONNS: usize = 64;
const MAX_HTTP_BODY_BYTES: usize = 10 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BlockedEgressEvent {
    pub timestamp: String,
    pub target: String,
    pub reason: String,
    pub owasp_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProxyStartResult {
    pub running: bool,
    pub port: u16,
    pub host: String,
    pub token: String,
    pub profile: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProxyStats {
    pub running: bool,
    pub port: u16,
    pub profile: String,
    pub allowlist_count: usize,
    pub inspected_requests: u64,
    pub blocked_requests: u64,
    pub recent_blocks: Vec<BlockedEgressEvent>,
}

struct ProxyConfig {
    allowlist: Vec<String>,
    profile: String,
    token: String,
    port: u16,
    inspected: u64,
    blocked: u64,
    recent_blocks: Vec<BlockedEgressEvent>,
}

struct ProxyHandle {
    stop_flag: Arc<AtomicBool>,
    port: u16,
    config: Arc<Mutex<ProxyConfig>>,
}

static ACTIVE_PROXY: LazyLock<Mutex<Option<ProxyHandle>>> = LazyLock::new(|| Mutex::new(None));

pub fn try_start_proxy(allowlist: Vec<String>, profile: &str) -> Result<ProxyStartResult, String> {
    stop_proxy();
    let listener = TcpListener::bind("127.0.0.1:0")
        .map_err(|e| format!("Failed to bind loopback proxy: {}", e))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("Failed to read loopback proxy addr: {}", e))?
        .port();
    let token = Uuid::new_v4().simple().to_string();
    let stop_flag = Arc::new(AtomicBool::new(false));
    let config = Arc::new(Mutex::new(ProxyConfig {
        allowlist,
        profile: profile.to_string(),
        token: token.clone(),
        port,
        inspected: 0,
        blocked: 0,
        recent_blocks: Vec::new(),
    }));

    let sf = stop_flag.clone();
    let cfg = config.clone();
    let active_conns = Arc::new(AtomicUsize::new(0));
    thread::spawn(move || {
        // Blocking accept eliminates the 20 ms polling sleep; stop_proxy() wakes via self-connect.
        for incoming in listener.incoming() {
            if sf.load(Ordering::Relaxed) {
                break;
            }
            match incoming {
                Ok(mut stream) => {
                    if active_conns.load(Ordering::Relaxed) >= MAX_ACTIVE_CONNS {
                        let _ = stream.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        continue;
                    }
                    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
                    let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));
                    active_conns.fetch_add(1, Ordering::Relaxed);
                    let c = cfg.clone();
                    let counter = active_conns.clone();
                    thread::spawn(move || {
                        handle_connection(stream, c);
                        counter.fetch_sub(1, Ordering::Relaxed);
                    });
                }
                Err(_) => break,
            }
        }
    });

    {
        let mut guard = lock_or_recover(&ACTIVE_PROXY);
        *guard = Some(ProxyHandle { stop_flag, port, config });
    }

    Ok(ProxyStartResult {
        running: true,
        port,
        host: "127.0.0.1".into(),
        token,
        profile: profile.to_string(),
    })
}

pub fn start_proxy(allowlist: Vec<String>, profile: &str) -> ProxyStartResult {
    try_start_proxy(allowlist, profile).unwrap_or_else(|_| ProxyStartResult {
        running: false,
        port: 0,
        host: "127.0.0.1".into(),
        token: String::new(),
        profile: profile.to_string(),
    })
}

pub fn stop_proxy() -> bool {
    if let Ok(mut guard) = ACTIVE_PROXY.lock() {
        if let Some(handle) = guard.take() {
            handle.stop_flag.store(true, Ordering::Relaxed);
            // Wake the blocking accept() loop immediately.
            let _ = TcpStream::connect(("127.0.0.1", handle.port));
            return true;
        }
    }
    false
}

pub fn configure_proxy(allowlist: Vec<String>, profile: &str) {
    if let Ok(guard) = ACTIVE_PROXY.lock() {
        if let Some(handle) = guard.as_ref() {
            if let Ok(mut cfg) = handle.config.lock() {
                cfg.allowlist = allowlist;
                cfg.profile = profile.to_string();
            }
        }
    }
}

pub fn proxy_stats() -> ProxyStats {
    if let Ok(guard) = ACTIVE_PROXY.lock() {
        if let Some(handle) = guard.as_ref() {
            if let Ok(cfg) = handle.config.lock() {
                return ProxyStats {
                    running: true,
                    port: cfg.port,
                    profile: cfg.profile.clone(),
                    allowlist_count: cfg.allowlist.len(),
                    inspected_requests: cfg.inspected,
                    blocked_requests: cfg.blocked,
                    recent_blocks: cfg.recent_blocks.clone(),
                };
            }
        }
    }
    ProxyStats {
        running: false,
        port: 0,
        profile: "inactive".into(),
        allowlist_count: 0,
        inspected_requests: 0,
        blocked_requests: 0,
        recent_blocks: Vec::new(),
    }
}

fn record_block(cfg: &Arc<Mutex<ProxyConfig>>, target: &str, reason: &str, owasp_id: &str) {
    if let Ok(mut c) = cfg.lock() {
        c.blocked += 1;
        c.recent_blocks.insert(
            0,
            BlockedEgressEvent {
                timestamp: Utc::now().to_rfc3339(),
                target: target.chars().take(120).collect(),
                reason: reason.to_string(),
                owasp_id: owasp_id.to_string(),
            },
        );
        if c.recent_blocks.len() > 50 {
            c.recent_blocks.truncate(50);
        }
    }
}

fn verify_proxy_auth(headers: &[String], expected_token: &str) -> bool {
    use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
    if expected_token.is_empty() {
        return false;
    }
    for h in headers {
        let lower = h.to_ascii_lowercase();
        if let Some(rest) = lower.strip_prefix("proxy-authorization:") {
            let trimmed_orig = h[h.len() - rest.len()..].trim();
            if let Some(b64) = trimmed_orig.strip_prefix("Basic ").or_else(|| trimmed_orig.strip_prefix("basic ")) {
                if let Ok(decoded) = B64.decode(b64.trim()) {
                    if let Ok(creds) = std::str::from_utf8(&decoded) {
                        let pass = creds.split_once(':').map(|(_, p)| p).unwrap_or(creds);
                        if constant_time_eq(pass.as_bytes(), expected_token.as_bytes()) {
                            return true;
                        }
                    }
                }
            } else if let Some(bearer) = trimmed_orig.strip_prefix("Bearer ").or_else(|| trimmed_orig.strip_prefix("bearer ")) {
                if constant_time_eq(bearer.trim().as_bytes(), expected_token.as_bytes()) {
                    return true;
                }
            }
        }
    }
    false
}

fn write_proxy_auth_required(stream: &mut TcpStream) -> std::io::Result<()> {
    let msg = "Proxy authentication required (Kestrel ephemeral token)";
    write!(
        stream,
        "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"KestrelLoopback\"\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        msg.len(),
        msg
    )
}

fn is_allowed_fqdn(host: &str, allowlist: &[String]) -> bool {
    if allowlist.is_empty() {
        return true;
    }
    let hl = host.to_ascii_lowercase();
    allowlist.iter().any(|entry| {
        let el = entry.trim().to_ascii_lowercase();
        !el.is_empty() && (hl == el || hl.ends_with(&format!(".{}", el)))
    })
}

fn handle_connection(mut client: TcpStream, cfg: Arc<Mutex<ProxyConfig>>) {
    let mut reader = BufReader::new(match client.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });

    let mut request_line = String::new();
    if reader.read_line(&mut request_line).unwrap_or(0) == 0 {
        return;
    }
    let parts: Vec<&str> = request_line.split_whitespace().collect();
    if parts.len() < 2 {
        return;
    }
    let method = parts[0];
    let target = parts[1];

    // Drain headers (limit to avoid memory abuse)
    let mut headers = Vec::new();
    let mut line = String::new();
    for _ in 0..64 {
        line.clear();
        if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        headers.push(line.clone());
    }

    let (allowlist, profile, expected_token) = {
        let mut c = lock_or_recover(&cfg);
        c.inspected += 1;
        (c.allowlist.clone(), c.profile.clone(), c.token.clone())
    };

    // ASI07: Enforce ephemeral loopback proxy token so rogue local processes cannot hijack egress.
    if !verify_proxy_auth(&headers, &expected_token) {
        record_block(&cfg, target, "Missing or invalid loopback proxy token", "ASI07");
        let _ = write_proxy_auth_required(&mut client);
        return;
    }

    // Inspect target host & URL against adblock-rust + allowlist + CometJacking DLP
    let host_only = if method.eq_ignore_ascii_case("CONNECT") {
        target.split(':').next().unwrap_or(target).to_string()
    } else {
        Url::parse(target)
            .ok()
            .and_then(|u| u.host_str().map(String::from))
            .unwrap_or_default()
    };

    // Layer 1 check in proxy
    let check_target = if method.eq_ignore_ascii_case("CONNECT") {
        format!("https://{}", host_only)
    } else {
        target.to_string()
    };
    let shield_res = shield::check_url(&check_target, &check_target, "other");
    if shield_res.blocked {
        record_block(&cfg, &check_target, "Blocked by adblock-rust filter", "SHIELD");
        let _ = write_forbidden(&mut client, "Blocked by Kestrel Shield");
        return;
    }

    if !host_only.is_empty() && !is_allowed_fqdn(&host_only, &allowlist) {
        record_block(&cfg, &host_only, "FQDN not in Agent egress allowlist", "ASI02");
        let _ = write_forbidden(&mut client, "Blocked by Kestrel Egress Allowlist");
        return;
    }

    // CometJacking URL check for non-CONNECT HTTP proxy requests
    if !method.eq_ignore_ascii_case("CONNECT") {
        let v = url_guard::validate_url(target, &profile);
        if !v.allowed {
            record_block(
                &cfg,
                target,
                v.reason.as_deref().unwrap_or("Blocked by URL guard"),
                v.owasp_id.as_deref().unwrap_or("ASI01"),
            );
            let _ = write_forbidden(&mut client, "Blocked by Kestrel URL Guard");
            return;
        }
        let scan = camel::scan_text(target, &host_only);
        if !scan.clean {
            record_block(&cfg, target, "Base64/secret exfiltration blocked in URL", "ASI02");
            let _ = write_forbidden(&mut client, "Blocked by Kestrel DLP Proxy");
            return;
        }
    }

    // Validate CONNECT target has no control chars or userinfo@ smuggling.
    if method.eq_ignore_ascii_case("CONNECT")
        && (target.contains('@') || target.bytes().any(|b| b < 0x20 || b == 0x7f))
    {
        record_block(&cfg, target, "Malformed CONNECT authority", "ASI05");
        let _ = write_forbidden(&mut client, "Blocked malformed CONNECT target");
        return;
    }

    // For CONNECT tunnels, resolve & validate target IPs against SSRF rules before dialing (no TLS MITM).
    if method.eq_ignore_ascii_case("CONNECT") {
        let upstream_addr = if target.contains(':') {
            target.to_string()
        } else {
            format!("{}:443", target)
        };
        let resolved: Vec<SocketAddr> = upstream_addr
            .to_socket_addrs()
            .map(|it| it.collect())
            .unwrap_or_default();
        if resolved.is_empty() {
            let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
            return;
        }
        if profile != "human" && resolved.iter().any(|a| url_guard::is_private_or_loopback_ip(a.ip())) {
            record_block(&cfg, &upstream_addr, "Blocked private/loopback IP after DNS resolution (SSRF guard)", "ASI03");
            let _ = write_forbidden(&mut client, "Blocked private/loopback target IP");
            return;
        }
        match TcpStream::connect_timeout(&resolved[0], Duration::from_secs(10)) {
            Ok(mut upstream) => {
                let _ = upstream.set_read_timeout(Some(Duration::from_secs(30)));
                let _ = upstream.set_write_timeout(Some(Duration::from_secs(30)));
                let _ = client.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n");
                let _ = client.flush();
                let mut u_clone = match upstream.try_clone() {
                    Ok(u) => u,
                    Err(_) => return,
                };
                let mut c_clone = match client.try_clone() {
                    Ok(c) => c,
                    Err(_) => return,
                };
                let t1 = thread::spawn(move || {
                    let _ = std::io::copy(&mut c_clone, &mut u_clone);
                });
                let _ = std::io::copy(&mut upstream, &mut client);
                let _ = t1.join();
            }
            Err(_) => {
                let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
            }
        }
        return;
    }

    // Plain HTTP forward with $removeparam tracking cleanup and Content-Length body relay.
    let content_length: usize = headers
        .iter()
        .find_map(|h| {
            let lower = h.to_ascii_lowercase();
            lower
                .strip_prefix("content-length:")
                .and_then(|v| v.trim().parse::<usize>().ok())
        })
        .unwrap_or(0);
    if content_length > MAX_HTTP_BODY_BYTES {
        let _ = write_forbidden(&mut client, "Request body exceeds proxy limit");
        return;
    }
    let mut body = vec![0u8; content_length];
    if content_length > 0 && reader.read_exact(&mut body).is_err() {
        let _ = write_forbidden(&mut client, "Incomplete HTTP request body");
        return;
    }

    let cleaned_url = url_guard::clean_tracking_url(target);
    let Ok(parsed) = Url::parse(&cleaned_url) else {
        let _ = write_forbidden(&mut client, "Invalid URL");
        return;
    };
    let port = parsed.port_or_known_default().unwrap_or(80);
    let addr = format!("{}:{}", parsed.host_str().unwrap_or(""), port);
    let resolved_http: Vec<SocketAddr> = addr
        .to_socket_addrs()
        .map(|it| it.collect())
        .unwrap_or_default();
    if resolved_http.is_empty() {
        let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
        return;
    }
    if profile != "human" && resolved_http.iter().any(|a| url_guard::is_private_or_loopback_ip(a.ip())) {
        record_block(&cfg, &addr, "Blocked private/loopback IP after DNS resolution (SSRF guard)", "ASI03");
        let _ = write_forbidden(&mut client, "Blocked private/loopback target IP");
        return;
    }
    let path_q = match parsed.query() {
        Some(q) => format!("{}?{}", parsed.path(), q),
        None => parsed.path().to_string(),
    };
    if let Ok(mut upstream) = TcpStream::connect_timeout(&resolved_http[0], Duration::from_secs(10)) {
        let _ = upstream.set_read_timeout(Some(Duration::from_secs(30)));
        let _ = upstream.set_write_timeout(Some(Duration::from_secs(30)));
        let _ = write!(upstream, "{} {} HTTP/1.1\r\n", method, path_q);
        for h in &headers {
            let hl = h.to_ascii_lowercase();
            if !hl.starts_with("proxy-connection:") && !hl.starts_with("proxy-authorization:") {
                let _ = upstream.write_all(h.as_bytes());
            }
        }
        let _ = upstream.write_all(b"Connection: close\r\n\r\n");
        if !body.is_empty() {
            let _ = upstream.write_all(&body);
        }
        let _ = upstream.flush();
        let mut buf = [0u8; 8192];
        while let Ok(n) = upstream.read(&mut buf) {
            if n == 0 {
                break;
            }
            if client.write_all(&buf[..n]).is_err() {
                break;
            }
        }
    } else {
        let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
    }
}

fn write_forbidden(stream: &mut TcpStream, msg: &str) -> std::io::Result<()> {
    write!(
        stream,
        "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        msg.len(),
        msg
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{engine::general_purpose::STANDARD as B64, Engine as _};

    #[test]
    fn enforces_proxy_token_auth() {
        let token = "ephemeral-secret-token";
        let basic = format!("Proxy-Authorization: Basic {}\r\n", B64.encode(format!("kestrel:{}", token)));
        assert!(verify_proxy_auth(&[basic], token));
        let bearer = format!("Proxy-Authorization: Bearer {}\r\n", token);
        assert!(verify_proxy_auth(&[bearer], token));
        let wrong = format!("Proxy-Authorization: Basic {}\r\n", B64.encode("kestrel:wrong"));
        assert!(!verify_proxy_auth(&[wrong], token));
        assert!(!verify_proxy_auth(&[], token));
    }

    #[test]
    fn rejects_unauthenticated_loopback_request() {
        let started = start_proxy(vec!["example.com".into()], "lockdown");
        let mut stream = TcpStream::connect(("127.0.0.1", started.port)).expect("connect");
        stream
            .write_all(b"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
            .unwrap();
        let mut resp = String::new();
        let _ = stream.read_to_string(&mut resp);
        stop_proxy();
        assert!(resp.starts_with("HTTP/1.1 407"), "Expected 407, got: {}", resp);
    }
}
