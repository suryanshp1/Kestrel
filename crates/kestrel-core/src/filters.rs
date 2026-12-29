use crate::shield;
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FilterListSpec {
    pub id: String,
    pub name: String,
    pub url: String,
    pub filename: String,
    pub enabled: bool,
    pub cached_bytes: u64,
    pub cached_rules: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FilterUpdateSummary {
    pub updated_lists: usize,
    pub failed_lists: Vec<String>,
    pub total_cached_rules: usize,
    pub shield_summary: shield::ShieldInitSummary,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FilterClearResult {
    pub removed_files: usize,
    pub reclaimed_bytes: u64,
    pub shield_summary: shield::ShieldInitSummary,
}

pub fn filters_dir() -> PathBuf {
    let base = dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Library")
        .join("Application Support")
        .join("Kestrel")
        .join("filters");
    let _ = fs::create_dir_all(&base);
    base
}

fn default_specs() -> Vec<(&'static str, &'static str, &'static str, &'static str)> {
    vec![
        (
            "easylist",
            "EasyList",
            "https://easylist.to/easylist/easylist.txt",
            "easylist.txt",
        ),
        (
            "easyprivacy",
            "EasyPrivacy",
            "https://easylist.to/easylist/easyprivacy.txt",
            "easyprivacy.txt",
        ),
        (
            "peterlowe",
            "Peter Lowe's Ad & Tracking List",
            "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=1&mimetype=plaintext",
            "peterlowe.txt",
        ),
        (
            "ubo_annoyances",
            "uBlock Annoyances (Cookies)",
            "https://ublockorigin.github.io/uAssets/filters/annoyances-cookies.txt",
            "ubo_annoyances.txt",
        ),
        (
            "custom",
            "Custom User Rules",
            "",
            "custom.txt",
        ),
    ]
}

fn count_filter_rules_in_file(path: &std::path::Path) -> usize {
    let Ok(file) = fs::File::open(path) else {
        return 0;
    };
    let mut reader = BufReader::new(file);
    let mut line = String::new();
    let mut count = 0usize;
    loop {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {
                let tr = line.trim();
                if !tr.is_empty() && !tr.starts_with('!') && !tr.starts_with('[') {
                    count += 1;
                }
            }
        }
    }
    count
}

pub fn list_status() -> Vec<FilterListSpec> {
    let dir = filters_dir();
    default_specs()
        .into_iter()
        .map(|(id, name, url, filename)| {
            let path = dir.join(filename);
            let (cached_bytes, cached_rules) = if let Ok(meta) = fs::metadata(&path) {
                (meta.len(), count_filter_rules_in_file(&path))
            } else {
                (0, 0)
            };
            FilterListSpec {
                id: id.into(),
                name: name.into(),
                url: url.into(),
                filename: filename.into(),
                enabled: true,
                cached_bytes,
                cached_rules,
            }
        })
        .collect()
}

pub fn load_cached_rules_text() -> String {
    let dir = filters_dir();
    let mut combined = String::new();
    for (_, _, _, filename) in default_specs() {
        let path = dir.join(filename);
        if let Ok(content) = fs::read_to_string(&path) {
            combined.push('\n');
            combined.push_str(&content);
        }
    }
    combined
}

pub fn append_custom_rule(rule: &str) -> Result<shield::ShieldInitSummary, String> {
    let trimmed = rule.trim();
    if trimmed.is_empty() {
        return Err("Rule cannot be empty".into());
    }
    if trimmed.len() > 512 || trimmed.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
        return Err("Invalid filter rule (length or control character violation)".into());
    }
    // Block arbitrary scriptlet injections from untrusted sources.
    if trimmed.contains("##+js(") || trimmed.contains("#@#+js(") {
        return Err("Scriptlet rules (+js) are not permitted via append_custom_rule".into());
    }
    let path = filters_dir().join("custom.txt");
    static CUSTOM_RULES_LOCK: std::sync::LazyLock<std::sync::Mutex<()>> =
        std::sync::LazyLock::new(|| std::sync::Mutex::new(()));
    {
        let _guard = crate::util::lock_or_recover(&CUSTOM_RULES_LOCK);
        let mut existing = fs::read_to_string(&path).unwrap_or_default();
        if !existing.lines().any(|l| l.trim() == trimmed) {
            if !existing.is_empty() && !existing.ends_with('\n') {
                existing.push('\n');
            }
            existing.push_str(trimmed);
            existing.push('\n');
            let tmp_path = path.with_extension(format!("txt.{}.tmp", uuid::Uuid::new_v4().simple()));
            let mut file = fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .open(&tmp_path)
                .map_err(|e| format!("Write custom.txt tmp failed: {}", e))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
            }
            use std::io::Write;
            if let Err(e) = file.write_all(existing.as_bytes()).and_then(|()| file.sync_all()) {
                let _ = fs::remove_file(&tmp_path);
                return Err(format!("Write custom.txt failed: {}", e));
            }
            drop(file);
            if let Err(e) = fs::rename(&tmp_path, &path) {
                let _ = fs::remove_file(&tmp_path);
                return Err(format!("Rename custom.txt failed: {}", e));
            }
        }
    }
    let all = load_cached_rules_text();
    Ok(shield::init_shield(&all, true))
}

/// Explicitly opt-in HTTPS updater pulling standard ABP/uBO filter lists using macOS system curl.
/// Never runs automatically on fresh install (preserves 0 telemetry bytes SLA).
pub fn update_filter_lists() -> FilterUpdateSummary {
    let dir = filters_dir();
    let mut updated_lists = 0usize;
    let mut failed_lists = Vec::new();
    let mut total_cached_rules = 0usize;

    for (_, name, url, filename) in default_specs() {
        if url.is_empty() {
            continue;
        }
        let dest = dir.join(filename);
        let tmp = dir.join(format!("{}.{}.tmp", filename, uuid::Uuid::new_v4().simple()));
        let status = Command::new("/usr/bin/curl")
            .env_remove("HTTP_PROXY")
            .env_remove("HTTPS_PROXY")
            .env_remove("ALL_PROXY")
            .env_remove("NO_PROXY")
            .env_remove("http_proxy")
            .env_remove("https_proxy")
            .env_remove("all_proxy")
            .env_remove("no_proxy")
            .env_remove("KESTREL_MCP_TOKEN")
            .env_remove("KESTREL_CDP_TOKEN")
            .env_remove("KESTREL_VAULT_PASS")
            .args([
                "-q",
                "-fsSL",
                "--proto",
                "=https",
                "--proto-redir",
                "=https",
                "--max-time",
                "20",
                "--max-filesize",
                "15728640",
                "--retry",
                "1",
                "-o",
                &tmp.to_string_lossy(),
                "--",
                url,
            ])
            .status();

        match status {
            Ok(s) if s.success() => {
                if let Ok(text) = fs::read_to_string(&tmp) {
                    let count = text
                        .lines()
                        .filter(|l| {
                            let tr = l.trim();
                            !tr.is_empty() && !tr.starts_with('!') && !tr.starts_with('[')
                        })
                        .count();
                    if count > 10 && fs::rename(&tmp, &dest).is_ok() {
                        updated_lists += 1;
                        total_cached_rules += count;
                    } else {
                        let _ = fs::remove_file(&tmp);
                        failed_lists.push(name.to_string());
                    }
                } else {
                    let _ = fs::remove_file(&tmp);
                    failed_lists.push(name.to_string());
                }
            }
            _ => {
                let _ = fs::remove_file(&tmp);
                failed_lists.push(name.to_string());
            }
        }
    }

    let combined = load_cached_rules_text();
    let shield_summary = shield::init_shield(&combined, true);
    FilterUpdateSummary {
        updated_lists,
        failed_lists,
        total_cached_rules,
        shield_summary,
    }
}

pub fn downloaded_cache_bytes() -> u64 {
    downloaded_cache_bytes_at(&filters_dir())
}

fn downloaded_cache_bytes_at(dir: &std::path::Path) -> u64 {
    default_specs()
        .into_iter()
        .filter(|(_, _, url, _)| !url.is_empty())
        .map(|(_, _, _, filename)| fs::metadata(dir.join(filename)).map(|m| m.len()).unwrap_or(0))
        .sum()
}

pub fn custom_rules_bytes() -> u64 {
    fs::metadata(filters_dir().join("custom.txt"))
        .map(|m| m.len())
        .unwrap_or(0)
}

/// Removes only downloaded third-party filter lists; preserves user-authored `custom.txt`.
pub fn clear_downloaded_lists() -> FilterClearResult {
    let (removed_files, reclaimed_bytes) = clear_downloaded_lists_at(&filters_dir());
    let remaining = load_cached_rules_text();
    let shield_summary = shield::init_shield(&remaining, true);
    FilterClearResult {
        removed_files,
        reclaimed_bytes,
        shield_summary,
    }
}

fn clear_downloaded_lists_at(dir: &std::path::Path) -> (usize, u64) {
    let mut removed = 0usize;
    let mut reclaimed = 0u64;
    for (_, _, url, filename) in default_specs() {
        // Never delete custom.txt (empty URL marks user-authored rules).
        if url.is_empty() {
            continue;
        }
        let path = dir.join(filename);
        if let Ok(meta) = fs::metadata(&path) {
            let size = meta.len();
            if fs::remove_file(&path).is_ok() {
                removed += 1;
                reclaimed += size;
            }
        }
    }
    (removed, reclaimed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clear_downloaded_lists_preserves_custom_rules() {
        let dir = std::env::temp_dir().join(format!("kestrel-filters-test-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("easylist.txt"), "||ads.example^\n").unwrap();
        fs::write(dir.join("easyprivacy.txt"), "||track.example^\n").unwrap();
        fs::write(dir.join("custom.txt"), "example.com##.banner\n").unwrap();

        assert!(downloaded_cache_bytes_at(&dir) > 0);
        let (removed, reclaimed) = clear_downloaded_lists_at(&dir);
        assert_eq!(removed, 2);
        assert!(reclaimed > 0);
        assert!(!dir.join("easylist.txt").exists());
        assert!(!dir.join("easyprivacy.txt").exists());
        assert_eq!(downloaded_cache_bytes_at(&dir), 0);
        assert!(dir.join("custom.txt").exists());
        assert_eq!(
            fs::read_to_string(dir.join("custom.txt")).unwrap(),
            "example.com##.banner\n"
        );
        let _ = fs::remove_dir_all(&dir);
    }
}
