use std::io::{self, BufRead};
use std::sync::{Mutex, MutexGuard, RwLock, RwLockReadGuard, RwLockWriteGuard};

/// Default per-line cap for local HTTP/1.x request head parsing (8 KiB).
pub const MAX_HTTP_HEADER_LINE_BYTES: usize = 8192;

/// Reads a single line from `reader` into `out`, enforcing a hard byte ceiling to stop OOM DoS.
pub fn read_bounded_line<R: BufRead>(
    reader: &mut R,
    out: &mut String,
    max_bytes: usize,
) -> io::Result<usize> {
    out.clear();
    let mut total = 0usize;
    let mut bytes = Vec::new();
    loop {
        let buf = reader.fill_buf()?;
        if buf.is_empty() {
            break;
        }
        let nl = buf.iter().position(|&b| b == b'\n');
        let take = nl.map_or(buf.len(), |i| i + 1);
        if total + take > max_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "HTTP line exceeds maximum allowed length",
            ));
        }
        bytes.extend_from_slice(&buf[..take]);
        reader.consume(take);
        total += take;
        if nl.is_some() {
            break;
        }
    }
    out.push_str(&String::from_utf8_lossy(&bytes));
    Ok(total)
}

/// Constant-time byte comparison to prevent timing side-channels on local bearer/proxy tokens.
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter()
        .zip(b.iter())
        .fold(0u8, |acc, (x, y)| acc | (x ^ y))
        == 0
}

/// Acquires a mutex, recovering the inner value if a previous holder panicked.
pub fn lock_or_recover<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

/// Acquires a shared read lock, recovering the inner value if poisoned.
pub fn read_or_recover<T>(lock: &RwLock<T>) -> RwLockReadGuard<'_, T> {
    lock.read().unwrap_or_else(|e| e.into_inner())
}

/// Acquires an exclusive write lock, recovering the inner value if poisoned.
pub fn write_or_recover<T>(lock: &RwLock<T>) -> RwLockWriteGuard<'_, T> {
    lock.write().unwrap_or_else(|e| e.into_inner())
}

/// Parsed HTTP/1.x request head (method, target, lowercased header name -> trimmed value).
pub struct HttpRequestHead {
    pub method: String,
    pub target: String,
    pub raw_request_line: String,
    pub headers: Vec<(String, String)>,
}

impl HttpRequestHead {
    pub fn header(&self, name_lower: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k == name_lower)
            .map(|(_, v)| v.as_str())
    }

    pub fn has_duplicate_header(&self, name_lower: &str) -> bool {
        self.headers.iter().filter(|(k, _)| k == name_lower).count() > 1
    }

    pub fn has_duplicate_security_headers(&self) -> bool {
        const SENSITIVE: &[&str] = &[
            "host",
            "origin",
            "authorization",
            "proxy-authorization",
            "transfer-encoding",
            "sec-websocket-key",
            "upgrade",
        ];
        SENSITIVE.iter().any(|h| self.has_duplicate_header(h))
    }
}

/// Validates a loopback `Host` header strictly: exact `127.0.0.1`, `localhost`, or `[::1]`
/// with an optional numeric port matching `expected_port` (rejects trailing garbage like `[::1]evil.example`).
pub fn is_valid_loopback_host(host: Option<&str>, expected_port: u16) -> bool {
    let Some(raw) = host.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    let lower = raw.to_ascii_lowercase();
    let (h, port_str) = if let Some(rest) = lower.strip_prefix('[') {
        let Some((addr, after)) = rest.split_once(']') else {
            return false;
        };
        if addr != "::1" {
            return false;
        }
        if after.is_empty() {
            ("[::1]", None)
        } else if let Some(p) = after.strip_prefix(':') {
            ("[::1]", Some(p))
        } else {
            return false;
        }
    } else if let Some((addr, p)) = lower.split_once(':') {
        (addr, Some(p))
    } else {
        (lower.as_str(), None)
    };
    if !matches!(h, "127.0.0.1" | "localhost" | "[::1]") {
        return false;
    }
    if let Some(p) = port_str {
        if p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        return p.parse::<u16>().ok() == Some(expected_port);
    }
    true
}

/// Validates an HTTP `Origin` header against an allowlist.
/// Absent `Origin` (`None`) is permitted for non-browser CLI/local clients; explicit empty `Origin: ""`
/// or `"null"` is rejected unless explicitly listed in `allowlist`.
pub fn is_allowed_origin(origin: Option<&str>, allowlist: &[String]) -> bool {
    let Some(raw) = origin else {
        return true;
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    allowlist.iter().any(|entry| entry.eq_ignore_ascii_case(trimmed))
}

/// Parses an HTTP/1.x request line and up to `max_headers` header lines safely (bounded line length).
pub fn parse_http_request_head<R: BufRead>(
    reader: &mut R,
    max_headers: usize,
) -> Option<HttpRequestHead> {
    let mut raw_request_line = String::new();
    match read_bounded_line(reader, &mut raw_request_line, MAX_HTTP_HEADER_LINE_BYTES) {
        Ok(0) | Err(_) => return None,
        Ok(_) => {}
    }
    let mut parts = raw_request_line.split_whitespace();
    let method = parts.next()?.to_string();
    let target = parts.next()?.to_string();

    let mut headers = Vec::new();
    let mut line = String::new();
    let mut saw_end = false;
    for _ in 0..max_headers {
        match read_bounded_line(reader, &mut line, MAX_HTTP_HEADER_LINE_BYTES) {
            Ok(0) => {
                saw_end = true;
                break;
            }
            Ok(_) if line == "\r\n" || line == "\n" => {
                saw_end = true;
                break;
            }
            Ok(_) => {
                if line.trim_end_matches(&['\r', '\n'][..]).contains('\r') {
                    return None;
                }
                if let Some((k, v)) = line.split_once(':') {
                    // Reject whitespace before ':' (RFC 9112 §5.1 header smuggling guard).
                    if k.is_empty() || k.bytes().any(|b| b.is_ascii_whitespace()) {
                        return None;
                    }
                    headers.push((k.to_ascii_lowercase(), v.trim().to_string()));
                }
            }
            Err(_) => return None,
        }
    }
    if !saw_end {
        return None;
    }

    Some(HttpRequestHead {
        method,
        target,
        raw_request_line,
        headers,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn constant_time_eq_compares_bytes_accurately() {
        assert!(constant_time_eq(b"secret-token", b"secret-token"));
        assert!(!constant_time_eq(b"secret-token", b"secret-tokeN"));
        assert!(!constant_time_eq(b"short", b"longer"));
        assert!(constant_time_eq(b"", b""));
    }

    #[test]
    fn parses_http_request_head_and_caps_headers() {
        let raw = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer abc\r\nContent-Length: 2\r\n\r\n{}";
        let mut cursor = Cursor::new(raw.as_bytes());
        let head = parse_http_request_head(&mut cursor, 64).expect("head");
        assert_eq!(head.method, "POST");
        assert_eq!(head.target, "/mcp");
        assert_eq!(head.header("authorization"), Some("Bearer abc"));
        assert_eq!(head.header("content-length"), Some("2"));
        assert_eq!(head.header("origin"), None);
    }

    #[test]
    fn lock_or_recover_survives_poisoned_mutex() {
        use std::sync::Arc;
        let m = Arc::new(Mutex::new(42));
        let m2 = Arc::clone(&m);
        let _ = std::thread::spawn(move || {
            let _g = m2.lock().unwrap();
            panic!("intentional poison");
        })
        .join();
        assert_eq!(*lock_or_recover(&m), 42);
    }
}
