use std::io::BufRead;
use std::sync::{Mutex, MutexGuard, RwLock, RwLockReadGuard, RwLockWriteGuard};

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
}

/// Parses an HTTP/1.x request line and up to `max_headers` header lines safely.
pub fn parse_http_request_head<R: BufRead>(
    reader: &mut R,
    max_headers: usize,
) -> Option<HttpRequestHead> {
    let mut raw_request_line = String::new();
    if reader.read_line(&mut raw_request_line).unwrap_or(0) == 0 {
        return None;
    }
    let mut parts = raw_request_line.split_whitespace();
    let method = parts.next()?.to_string();
    let target = parts.next()?.to_string();

    let mut headers = Vec::new();
    let mut line = String::new();
    for _ in 0..max_headers {
        line.clear();
        if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.push((k.trim().to_ascii_lowercase(), v.trim().to_string()));
        }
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
