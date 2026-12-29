use crate::shield;
use crate::url_guard;
use std::io::Read;
use std::net::{SocketAddr, ToSocketAddrs};
use std::process::{Command, Stdio};
use url::Url;

pub struct HttpFetchOptions<'a> {
    pub profile: &'a str,
    pub allow_private_network: bool,
    pub max_hops: usize,
    pub max_time_secs: u32,
    pub max_filesize_bytes: usize,
    pub user_agent: &'a str,
}

impl<'a> HttpFetchOptions<'a> {
    pub fn zero_paint(profile: &'a str) -> Self {
        Self {
            profile,
            allow_private_network: false,
            max_hops: 5,
            max_time_secs: 10,
            max_filesize_bytes: 2 * 1024 * 1024,
            user_agent: "KestrelZeroPaint/0.1 (+https://kestrel.local)",
        }
    }
}

/// Fetches a URL using macOS system `/usr/bin/curl` (zero extra TLS crate bloat) while
/// manually validating every HTTP redirect hop against `url_guard` and `shield` to stop
/// 302 SSRF bypasses to loopback/private IPs or `file://`.
pub fn fetch_checked(initial_url: &str, opts: &HttpFetchOptions<'_>) -> Result<(u32, String, String), String> {
    let header_sep = "\r\n\r\n";
    let status_marker = "\n__KESTREL_STATUS__:";
    let mut current = initial_url.to_string();
    let max_time = opts.max_time_secs.to_string();
    let max_bytes = opts.max_filesize_bytes.to_string();

    for _hop in 0..=opts.max_hops {
        let val = url_guard::validate_url_with_options(&current, opts.profile, opts.allow_private_network);
        if !val.allowed {
            return Err(format!(
                "Redirect blocked ({}): {}",
                val.owasp_id.unwrap_or_else(|| "ASI03".into()),
                val.reason.unwrap_or_else(|| "Unsafe redirect target".into())
            ));
        }
        let target = val.normalized_url.unwrap_or_else(|| current.clone());
        if shield::check_url(&target, &target, "document").blocked {
            return Err("Redirect blocked by adblock-rust Shield".into());
        }

        // Resolve DNS once and pin IP into curl (--resolve) to stop DNS rebinding SSRF bypasses.
        let parsed_target = Url::parse(&target).map_err(|e| format!("Invalid URL: {}", e))?;
        let host = parsed_target
            .host_str()
            .ok_or_else(|| "Missing host in URL".to_string())?
            .trim_matches(|c| c == '[' || c == ']');
        let port = parsed_target.port_or_known_default().unwrap_or(443);
        let resolved: Vec<SocketAddr> = (host, port)
            .to_socket_addrs()
            .map(|it| it.collect())
            .map_err(|e| format!("DNS resolution failed: {}", e))?;
        if resolved.is_empty() {
            return Err("DNS resolution returned no addresses".into());
        }
        if opts.profile != "human" {
            if let Some(bad) = resolved.iter().find(|a| url_guard::is_always_blocked_ip(a.ip())) {
                return Err(format!(
                    "Redirect blocked (ASI03): DNS resolved to link-local/metadata IP {}",
                    bad.ip()
                ));
            }
            if !opts.allow_private_network {
                if let Some(bad) = resolved.iter().find(|a| url_guard::is_private_or_loopback_ip(a.ip())) {
                    return Err(format!(
                        "Redirect blocked (ASI03): DNS resolved to private/loopback IP {}",
                        bad.ip()
                    ));
                }
            }
        }
        let pinned_ip = resolved[0].ip();
        let formatted_host = if host.contains(':') {
            format!("[{}]", host)
        } else {
            host.to_string()
        };
        let resolve_arg = if pinned_ip.is_ipv6() {
            format!("{}:{}:[{}]", formatted_host, port, pinned_ip)
        } else {
            format!("{}:{}:{}", formatted_host, port, pinned_ip)
        };

        // Do not pass --compressed (unbounded decompression bomb bypasses --max-filesize);
        // clear proxy env vars and bound stdout bytes directly.
        let mut child = Command::new("/usr/bin/curl")
            .env_remove("HTTP_PROXY")
            .env_remove("HTTPS_PROXY")
            .env_remove("ALL_PROXY")
            .env_remove("NO_PROXY")
            .env_remove("http_proxy")
            .env_remove("https_proxy")
            .env_remove("all_proxy")
            .env_remove("no_proxy")
            .env_remove("CURL_HOME")
            .env_remove("SSL_CERT_FILE")
            .env_remove("SSL_CERT_DIR")
            .env_remove("KESTREL_MCP_TOKEN")
            .env_remove("KESTREL_CDP_TOKEN")
            .env_remove("KESTREL_VAULT_PASS")
            .args([
                "-q",
                "-sS",
                "--max-time",
                &max_time,
                "--max-filesize",
                &max_bytes,
                "--proto",
                "=http,https",
                "--resolve",
                &resolve_arg,
                "-i",
                "-A",
                opts.user_agent,
                "-w",
                &format!("{}{}", status_marker, "%{http_code}"),
                "--",
                &target,
            ])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| e.to_string())?;

        let cap = opts.max_filesize_bytes.saturating_add(128 * 1024);
        let mut buf = Vec::new();
        if let Some(stdout) = child.stdout.take() {
            stdout.take(cap as u64 + 1).read_to_end(&mut buf).map_err(|e| e.to_string())?;
        }
        if buf.len() > cap {
            let _ = child.kill();
            let _ = child.wait();
            return Err("Response exceeded maximum allowed byte limit".into());
        }
        let status = child.wait().map_err(|e| e.to_string())?;
        let text = String::from_utf8(buf)
            .unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned());
        let (raw, code) = if let Some(pos) = text.rfind(status_marker) {
            let parsed = text[pos + status_marker.len()..].trim().parse::<u32>().unwrap_or(0);
            (&text[..pos], parsed)
        } else {
            (text.as_str(), if status.success() { 200 } else { 0 })
        };
        if code == 0 {
            return Err("HTTP fetch failed (timeout, TLS error, or size limit exceeded)".into());
        }

        // Split after the final HTTP header block (skipping all 1xx interim headers, e.g. 100/102/103).
        let (mut headers, mut body) = ("", raw);
        let mut rem = raw;
        loop {
            let split = rem
                .find(header_sep)
                .map(|p| (p, header_sep.len()))
                .or_else(|| rem.find("\n\n").map(|p| (p, 2)));
            let Some((pos, sep_len)) = split else { break };
            let candidate_hdrs = &rem[..pos];
            let candidate_body = &rem[pos + sep_len..];
            headers = candidate_hdrs;
            body = candidate_body;
            let status_code = candidate_hdrs
                .lines()
                .next()
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|s| s.parse::<u16>().ok())
                .unwrap_or(0);
            if (100..200).contains(&status_code) && candidate_body.starts_with("HTTP/") {
                rem = candidate_body;
                continue;
            }
            break;
        }

        if matches!(code, 301 | 302 | 303 | 307 | 308) {
            let loc = headers.lines().find_map(|l| {
                let lower = l.to_ascii_lowercase();
                if lower.starts_with("location:") {
                    Some(l["location:".len()..].trim().to_string())
                } else {
                    None
                }
            });
            if let Some(next_raw) = loc {
                let resolved = Url::parse(&target)
                    .ok()
                    .and_then(|base| base.join(&next_raw).ok())
                    .map(|u| u.to_string())
                    .unwrap_or(next_raw);
                current = resolved;
                continue;
            }
        }
        return Ok((code, target, body.to_string()));
    }
    Err(format!("Too many redirects (max {})", opts.max_hops))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_loopback_and_file_without_spawning_curl() {
        let opts = HttpFetchOptions::zero_paint("agent_readonly");
        let err = fetch_checked("http://127.0.0.1:9999/secret", &opts).unwrap_err();
        assert!(err.contains("Redirect blocked"));

        let err2 = fetch_checked("file:///etc/passwd", &opts).unwrap_err();
        assert!(err2.contains("Redirect blocked"));
    }
}
