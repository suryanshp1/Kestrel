use crate::shield;
use crate::url_guard;
use std::process::Command;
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

        let output = Command::new("/usr/bin/curl")
            .args([
                "-sS",
                "--compressed",
                "--max-time",
                &max_time,
                "--max-filesize",
                &max_bytes,
                "--proto",
                "=http,https",
                "-i",
                "-A",
                opts.user_agent,
                "-w",
                &format!("{}{}", status_marker, "%{http_code}"),
                &target,
            ])
            .output()
            .map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&output.stdout).into_owned();
        let (raw, code) = if let Some(pos) = text.rfind(status_marker) {
            let parsed = text[pos + status_marker.len()..].trim().parse::<u32>().unwrap_or(0);
            (&text[..pos], parsed)
        } else {
            (text.as_str(), if output.status.success() { 200 } else { 0 })
        };

        let (headers, body) = if let Some(pos) = raw.find(header_sep) {
            (&raw[..pos], &raw[pos + header_sep.len()..])
        } else if let Some(pos) = raw.find("\n\n") {
            (&raw[..pos], &raw[pos + 2..])
        } else {
            ("", raw)
        };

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
