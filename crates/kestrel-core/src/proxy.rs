use crate::camel;
use crate::shield;
use crate::url_guard;
use crate::util::{constant_time_eq, lock_or_recover};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::thread;
use std::time::Duration;
use url::Url;
use uuid::Uuid;

const MAX_ACTIVE_CONNS: usize = 64;
const MAX_HTTP_BODY_BYTES: usize = 10 * 1024 * 1024;
const MAX_LINE_BYTES: usize = 8192;

fn read_bounded_line<R: BufRead>(reader: &mut R, out: &mut String, max_bytes: usize) -> std::io::Result<usize> {
    out.clear();
    let mut total = 0usize;
    loop {
        let buf = reader.fill_buf()?;
        if buf.is_empty() {
            return Ok(total);
        }
        let nl_pos = buf.iter().position(|&b| b == b'\n');
        let take = nl_pos.map(|p| p + 1).unwrap_or(buf.len());
        if total + take > max_bytes {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "HTTP header line exceeds limit",
            ));
        }
        let chunk = std::str::from_utf8(&buf[..take])
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "Invalid UTF-8 header"))?;
        out.push_str(chunk);
        reader.consume(take);
        total += take;
        if nl_pos.is_some() {
            return Ok(total);
        }
    }
}

fn parse_connect_host_and_port(target: &str) -> Option<(String, u16)> {
    if target.starts_with('[') {
        let end = target.find(']')?;
        let host = target[..=end].to_string();
        let rest = &target[end + 1..];
        let port = if rest.is_empty() {
            443
        } else if let Some(p) = rest.strip_prefix(':') {
            p.parse::<u16>().ok()?
        } else {
            return None;
        };
        Some((host, port))
    } else if let Some((h, p)) = target.rsplit_once(':') {
        let port = p.parse::<u16>().ok()?;
        Some((h.to_string(), port))
    } else {
        Some((target.to_string(), 443))
    }
}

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

struct ConnGuard(Arc<AtomicUsize>);
impl Drop for ConnGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Relaxed);
    }
}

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
                    let guard = ConnGuard(active_conns.clone());
                    let mut fallback = stream.try_clone().ok();
                    let spawned = thread::Builder::new()
                        .stack_size(256 * 1024)
                        .spawn(move || {
                            let _guard = guard;
                            handle_connection(stream, c);
                        });
                    if spawned.is_err() {
                        if let Some(ref mut s) = fallback {
                            let _ = s.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        }
                    }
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
        if el.is_empty() {
            return false;
        }
        if hl == el {
            return true;
        }
        hl.len() > el.len()
            && hl.ends_with(&el)
            && hl.as_bytes()[hl.len() - el.len() - 1] == b'.'
    })
}

fn handle_connection(mut client: TcpStream, cfg: Arc<Mutex<ProxyConfig>>) {
    let mut reader = BufReader::new(match client.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });

    let mut request_line = String::new();
    if read_bounded_line(&mut reader, &mut request_line, MAX_LINE_BYTES).unwrap_or(0) == 0 {
        return;
    }
    let parts: Vec<&str> = request_line.split_whitespace().collect();
    if parts.len() < 2 {
        return;
    }
    let method = parts[0];
    let target = parts[1];

    // Drain headers with strict count and line-size limits to avoid memory abuse.
    let mut headers = Vec::new();
    let mut line = String::new();
    for _ in 0..64 {
        match read_bounded_line(&mut reader, &mut line, MAX_LINE_BYTES) {
            Ok(0) => break,
            Ok(_) if line == "\r\n" || line == "\n" => break,
            Ok(_) => headers.push(std::mem::take(&mut line)),
            Err(_) => {
                let _ = write_forbidden(&mut client, "Header line too large");
                return;
            }
        }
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
    let (host_only, connect_port) = if method.eq_ignore_ascii_case("CONNECT") {
        let Some((h, p)) = parse_connect_host_and_port(target) else {
            record_block(&cfg, target, "Malformed CONNECT authority", "ASI05");
            let _ = write_forbidden(&mut client, "Blocked malformed CONNECT target");
            return;
        };
        (h, Some(p))
    } else {
        let h = Url::parse(target)
            .ok()
            .and_then(|u| u.host_str().map(String::from))
            .unwrap_or_default();
        (h, None)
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

    // URL Guard check for both plain HTTP and CONNECT targets.
    let guard_url = if method.eq_ignore_ascii_case("CONNECT") {
        format!("https://{}:{}/", host_only, connect_port.unwrap_or(443))
    } else {
        target.to_string()
    };
    let v = url_guard::validate_url(&guard_url, &profile);
    if !v.allowed {
        record_block(
            &cfg,
            &guard_url,
            v.reason.as_deref().unwrap_or("Blocked by URL guard"),
            v.owasp_id.as_deref().unwrap_or("ASI01"),
        );
        let _ = write_forbidden(&mut client, "Blocked by Kestrel URL Guard");
        return;
    }
    if !method.eq_ignore_ascii_case("CONNECT") {
        let scan = camel::scan_text(target, &host_only);
        if !scan.clean {
            record_block(&cfg, target, "Base64/secret exfiltration blocked in URL", "ASI02");
            let _ = write_forbidden(&mut client, "Blocked by Kestrel DLP Proxy");
            return;
        }
    }

    // Validate CONNECT target has no control chars, userinfo@ smuggling, or restricted non-web ports.
    if method.eq_ignore_ascii_case("CONNECT") {
        let port = connect_port.unwrap_or(443);
        if target.contains('@')
            || target.bytes().any(|b| b < 0x20 || b == 0x7f)
            || !matches!(port, 80 | 443 | 8080 | 8443)
        {
            record_block(&cfg, target, "Malformed or disallowed CONNECT target/port", "ASI05");
            let _ = write_forbidden(&mut client, "Blocked CONNECT target/port");
            return;
        }
    }

    // For CONNECT tunnels, resolve & validate target IPs against SSRF rules before dialing (no TLS MITM).
    if method.eq_ignore_ascii_case("CONNECT") {
        let upstream_addr = format!("{}:{}", host_only, connect_port.unwrap_or(443));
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
                    let _ = u_clone.shutdown(Shutdown::Write);
                });
                let _ = std::io::copy(&mut upstream, &mut client);
                let _ = client.shutdown(Shutdown::Write);
                let _ = t1.join();
            }
            Err(_) => {
                let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
            }
        }
        return;
    }

    // Reject Transfer-Encoding: chunked and conflicting/duplicate Content-Length (request smuggling guard).
    if headers.iter().any(|h| h.to_ascii_lowercase().starts_with("transfer-encoding:")) {
        let _ = write_forbidden(&mut client, "Transfer-Encoding is not permitted through proxy");
        return;
    }
    let cl_values: Vec<usize> = headers
        .iter()
        .filter_map(|h| {
            let lower = h.to_ascii_lowercase();
            lower
                .strip_prefix("content-length:")
                .and_then(|v| v.trim().parse::<usize>().ok())
        })
        .collect();
    if cl_values.len() > 1 && cl_values.windows(2).any(|w| w[0] != w[1]) {
        let _ = write_forbidden(&mut client, "Conflicting Content-Length headers rejected");
        return;
    }
    let content_length: usize = cl_values.first().copied().unwrap_or(0);
    if content_length > MAX_HTTP_BODY_BYTES {
        let _ = write_forbidden(&mut client, "Request body exceeds proxy limit");
        return;
    }
    let mut body = vec![0u8; content_length];
    if content_length > 0 && reader.read_exact(&mut body).is_err() {
        let _ = write_forbidden(&mut client, "Incomplete HTTP request body");
        return;
    }
    // Scan plain HTTP request body for secret/token exfiltration when not in human mode.
    if profile != "human" && !body.is_empty() {
        let body_text = String::from_utf8_lossy(&body);
        if !camel::scan_text(&body_text, &host_only).clean {
            record_block(&cfg, target, "Secret/exfiltration payload blocked in HTTP request body", "ASI02");
            let _ = write_forbidden(&mut client, "Blocked by Kestrel DLP Proxy");
            return;
        }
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
            if !hl.starts_with("proxy-connection:")
                && !hl.starts_with("proxy-authorization:")
                && !hl.starts_with("connection:")
            {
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
