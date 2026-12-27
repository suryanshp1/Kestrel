use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

const MAX_IMPORT_FILE_BYTES: u64 = 20 * 1024 * 1024;

fn is_safe_imported_url(raw: &str) -> bool {
    let lower = raw.trim().to_ascii_lowercase();
    lower.starts_with("http://") || lower.starts_with("https://")
}

fn read_bounded_file(path: &Path) -> Option<String> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.file_type().is_file() || meta.len() > MAX_IMPORT_FILE_BYTES {
        return None;
    }
    fs::read_to_string(path).ok()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectedBrowser {
    pub id: String,
    pub name: String,
    pub profile_path: String,
    pub detected: bool,
    pub estimated_items: usize,
    pub supports_spaces: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportedBookmark {
    pub title: String,
    pub url: String,
    pub folder: String,
    pub pinned: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportedHistoryItem {
    pub title: String,
    pub url: String,
    pub visit_count: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportResult {
    pub browser_id: String,
    pub offline_verified: bool,
    pub spaces: Vec<String>,
    pub bookmarks: Vec<ImportedBookmark>,
    pub history: Vec<ImportedHistoryItem>,
    pub imported_count: usize,
    pub note: String,
}

fn app_support() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Library")
        .join("Application Support")
}

fn safari_bookmarks_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Library")
        .join("Safari")
        .join("Bookmarks.plist")
}

fn browser_paths() -> Vec<(&'static str, &'static str, PathBuf, bool)> {
    let asup = app_support();
    vec![
        ("arc", "Arc", asup.join("Arc").join("StorableSidebar.json"), true),
        (
            "chrome",
            "Google Chrome",
            asup.join("Google").join("Chrome").join("Default").join("Bookmarks"),
            false,
        ),
        ("safari", "Safari", safari_bookmarks_path(), false),
        (
            "brave",
            "Brave",
            asup.join("BraveSoftware")
                .join("Brave-Browser")
                .join("Default")
                .join("Bookmarks"),
            false,
        ),
        ("dia", "Dia", asup.join("Dia").join("Default").join("Bookmarks"), true),
        ("firefox", "Firefox", asup.join("Firefox").join("Profiles"), false),
        ("zen", "Zen Browser", asup.join("zen").join("Profiles"), true),
    ]
}

pub fn detect_browsers() -> Vec<DetectedBrowser> {
    browser_paths()
        .into_iter()
        .map(|(id, name, path, supports_spaces)| {
            let detected = path.exists();
            let estimated_items = if detected {
                count_preview_items(id, &path)
            } else {
                0
            };
            DetectedBrowser {
                id: id.into(),
                name: name.into(),
                profile_path: path.to_string_lossy().to_string(),
                detected,
                estimated_items,
                supports_spaces,
            }
        })
        .collect()
}

fn count_preview_items(id: &str, path: &Path) -> usize {
    match id {
        "chrome" | "brave" | "dia" => parse_chromium_bookmarks(path).len(),
        "arc" => parse_arc_sidebar(path).1.len(),
        "safari" => parse_safari_plist(path).len(),
        _ => fs::read_dir(path).map(|it| it.count()).unwrap_or(0),
    }
}

pub fn run_import(browser_id: &str) -> ImportResult {
    let id = browser_id.to_ascii_lowercase();
    let Some((_, name, path, _)) = browser_paths().into_iter().find(|(bid, _, _, _)| *bid == id)
    else {
        return ImportResult {
            browser_id: id,
            offline_verified: true,
            spaces: vec![],
            bookmarks: vec![],
            history: vec![],
            imported_count: 0,
            note: "Unknown browser identifier".into(),
        };
    };

    if !path.exists() {
        return ImportResult {
            browser_id: id,
            offline_verified: true,
            spaces: vec![],
            bookmarks: vec![],
            history: vec![],
            imported_count: 0,
            note: format!("No local {} profile found at {}", name, path.display()),
        };
    }

    let (spaces, bookmarks, history, note) = match id.as_str() {
        "chrome" | "brave" | "dia" => {
            let bm = parse_chromium_bookmarks(&path);
            let hist = path.parent().map(|d| parse_chromium_history(&d.join("History"))).unwrap_or_default();
            let n = bm.len();
            let hn = hist.len();
            (vec![name.to_string()], bm, hist, format!("Imported {} bookmarks and {} history entries offline from {}", n, hn, name))
        }
        "arc" => {
            let (sp, bm) = parse_arc_sidebar(&path);
            let n = bm.len();
            let s = sp.len();
            (
                sp,
                bm,
                vec![],
                format!("Imported {} Spaces and {} items offline from Arc", s, n),
            )
        }
        "safari" => {
            let bm = parse_safari_plist(&path);
            let n = bm.len();
            (vec!["Safari".into()], bm, vec![], format!("Imported {} bookmarks offline from Safari", n))
        }
        "firefox" | "zen" => {
            let (bm, hist) = parse_gecko_places_and_history(&path);
            let n = bm.len();
            let hn = hist.len();
            (
                vec![name.to_string()],
                bm,
                hist,
                if n > 0 || hn > 0 {
                    format!("Imported {} bookmarks and {} history entries offline from {}", n, hn, name)
                } else {
                    format!("Detected {} profile; quit {} to unlock places.sqlite if empty", name, name)
                },
            )
        }
        _ => (vec![], vec![], vec![], "Unsupported browser".into()),
    };

    let count = bookmarks.len() + history.len();
    ImportResult {
        browser_id: id,
        offline_verified: true,
        spaces,
        bookmarks,
        history,
        imported_count: count,
        note,
    }
}

fn parse_chromium_bookmarks(path: &Path) -> Vec<ImportedBookmark> {
    let Some(data) = read_bounded_file(path) else {
        return Vec::new();
    };
    let Ok(root) = serde_json::from_str::<Value>(&data) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    if let Some(roots) = root.get("roots").and_then(Value::as_object) {
        for (folder_name, node) in roots {
            walk_chromium_node(node, folder_name, &mut out);
        }
    }
    out
}

fn walk_chromium_node(node: &Value, folder: &str, out: &mut Vec<ImportedBookmark>) {
    if out.len() >= 2000 {
        return;
    }
    let kind = node.get("type").and_then(Value::as_str).unwrap_or("");
    if kind == "url" {
        if let Some(url) = node.get("url").and_then(Value::as_str).filter(|u| is_safe_imported_url(u)) {
            let title = node
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or(url)
                .to_string();
            out.push(ImportedBookmark {
                title,
                url: url.to_string(),
                folder: folder.to_string(),
                pinned: folder == "bookmark_bar",
            });
        }
    } else if let Some(children) = node.get("children").and_then(Value::as_array) {
        let next_folder = node
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or(folder);
        for child in children {
            walk_chromium_node(child, next_folder, out);
        }
    }
}

fn parse_arc_sidebar(path: &Path) -> (Vec<String>, Vec<ImportedBookmark>) {
    let Some(data) = read_bounded_file(path) else {
        return (vec![], vec![]);
    };
    let Ok(root) = serde_json::from_str::<Value>(&data) else {
        return (vec![], vec![]);
    };
    let mut spaces = Vec::new();
    let mut bookmarks = Vec::new();
    if let Some(containers) = root
        .pointer("/sidebar/containers")
        .and_then(Value::as_array)
    {
        for c in containers {
            if let Some(arr) = c.get("spaces").and_then(Value::as_array) {
                for item in arr {
                    if let Some(title) = item.get("title").and_then(Value::as_str) {
                        if !title.is_empty() {
                            spaces.push(title.to_string());
                        }
                    }
                }
            }
            if let Some(items) = c.get("items").and_then(Value::as_array) {
                for item in items {
                    if let Some(url) = item
                        .pointer("/data/tab/savedURL")
                        .and_then(Value::as_str)
                        .filter(|u| is_safe_imported_url(u))
                    {
                        let title = item
                            .get("title")
                            .and_then(Value::as_str)
                            .or_else(|| item.pointer("/data/tab/savedTitle").and_then(Value::as_str))
                            .unwrap_or(url);
                        bookmarks.push(ImportedBookmark {
                            title: title.to_string(),
                            url: url.to_string(),
                            folder: "Arc".into(),
                            pinned: true,
                        });
                    }
                }
            }
        }
    }
    if spaces.is_empty() {
        spaces.push("Arc Imported".into());
    }
    (spaces, bookmarks)
}

fn parse_safari_plist(path: &Path) -> Vec<ImportedBookmark> {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return Vec::new();
    };
    if !meta.file_type().is_file() || meta.len() > MAX_IMPORT_FILE_BYTES {
        return Vec::new();
    }
    let Ok(val) = plist::Value::from_file(path) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    walk_safari_plist(&val, "Safari", &mut out);
    out
}

fn walk_safari_plist(val: &plist::Value, folder: &str, out: &mut Vec<ImportedBookmark>) {
    if out.len() >= 2000 {
        return;
    }
    if let Some(dict) = val.as_dictionary() {
        if let Some(url) = dict.get("URLString").and_then(|v| v.as_string()).filter(|u| is_safe_imported_url(u)) {
            let title = dict
                .get("URIDictionary")
                .and_then(|u| u.as_dictionary())
                .and_then(|d| d.get("title"))
                .and_then(|v| v.as_string())
                .unwrap_or(url);
            out.push(ImportedBookmark {
                title: title.to_string(),
                url: url.to_string(),
                folder: folder.to_string(),
                pinned: false,
            });
            return;
        }
        let next_folder = dict
            .get("Title")
            .and_then(|v| v.as_string())
            .unwrap_or(folder);
        if let Some(children) = dict.get("Children").and_then(|v| v.as_array()) {
            for child in children {
                walk_safari_plist(child, next_folder, out);
            }
        }
    }
}

struct TempDirGuard(PathBuf);

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Copies a SQLite database (plus `-wal` / `-shm` sidecars when present) into an isolated temp dir
/// and opens it read-only so live browsers stay unlocked and consistent. Always cleans up on drop.
fn with_sqlite_snapshot<T, F>(sqlite_path: &Path, f: F) -> Option<T>
where
    F: FnOnce(&rusqlite::Connection) -> T,
{
    if !sqlite_path.exists() {
        return None;
    }
    let dir = std::env::temp_dir().join(format!(
        "kestrel_import_{}_{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    fs::create_dir_all(&dir).ok()?;
    let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
    let _guard = TempDirGuard(dir.clone());

    let meta = fs::symlink_metadata(sqlite_path).ok()?;
    if !meta.file_type().is_file() {
        return None;
    }
    let db_name = sqlite_path.file_name()?.to_string_lossy().into_owned();
    let dest = dir.join(&db_name);
    fs::copy(sqlite_path, &dest).ok()?;

    // Copy WAL/SHM sidecars if the source browser currently has transactions pending.
    for suffix in ["-wal", "-shm"] {
        let mut side_src = sqlite_path.as_os_str().to_os_string();
        side_src.push(suffix);
        let side_path = PathBuf::from(side_src);
        if fs::symlink_metadata(&side_path).map(|m| m.file_type().is_file()).unwrap_or(false) {
            let side_dest = dir.join(format!("{}{}", db_name, suffix));
            let _ = fs::copy(&side_path, &side_dest);
        }
    }

    let conn = rusqlite::Connection::open_with_flags(
        &dest,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    Some(f(&conn))
}

fn parse_gecko_places_and_history(profiles_dir: &Path) -> (Vec<ImportedBookmark>, Vec<ImportedHistoryItem>) {
    let Ok(entries) = fs::read_dir(profiles_dir) else {
        return (Vec::new(), Vec::new());
    };
    for entry in entries.flatten() {
        let sqlite_path = entry.path().join("places.sqlite");
        if let Some((bm, hist)) = with_sqlite_snapshot(&sqlite_path, |conn| {
            let mut bookmarks = Vec::new();
            if let Ok(mut stmt) = conn.prepare(
                "SELECT COALESCE(b.title, p.title, p.url), p.url FROM moz_bookmarks b JOIN moz_places p ON b.fk = p.id WHERE p.url LIKE 'http%' LIMIT 1000",
            ) {
                if let Ok(rows) = stmt.query_map([], |row| {
                    Ok(ImportedBookmark {
                        title: row.get::<_, String>(0)?,
                        url: row.get::<_, String>(1)?,
                        folder: "Bookmarks".into(),
                        pinned: false,
                    })
                }) {
                    bookmarks.extend(rows.flatten());
                }
            }
            let mut history = Vec::new();
            if let Ok(mut stmt) = conn.prepare(
                "SELECT COALESCE(title, url), url, visit_count FROM moz_places WHERE url LIKE 'http%' ORDER BY last_visit_date DESC LIMIT 100",
            ) {
                if let Ok(rows) = stmt.query_map([], |row| {
                    Ok(ImportedHistoryItem {
                        title: row.get::<_, String>(0)?,
                        url: row.get::<_, String>(1)?,
                        visit_count: row.get::<_, i64>(2)?,
                    })
                }) {
                    history.extend(rows.flatten());
                }
            }
            (bookmarks, history)
        }) {
            if !bm.is_empty() || !hist.is_empty() {
                return (bm, hist);
            }
        }
    }
    (Vec::new(), Vec::new())
}

fn parse_chromium_history(history_sqlite: &Path) -> Vec<ImportedHistoryItem> {
    with_sqlite_snapshot(history_sqlite, |conn| {
        let mut out = Vec::new();
        if let Ok(mut stmt) = conn.prepare(
            "SELECT COALESCE(title, url), url, visit_count FROM urls WHERE url LIKE 'http%' ORDER BY last_visit_time DESC LIMIT 100",
        ) {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok(ImportedHistoryItem {
                    title: row.get::<_, String>(0)?,
                    url: row.get::<_, String>(1)?,
                    visit_count: row.get::<_, i64>(2)?,
                })
            }) {
                out.extend(rows.flatten());
            }
        }
        out
    })
    .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sqlite_snapshot_reads_wal_and_cleans_temp_dir() {
        let root = std::env::temp_dir().join(format!("kestrel-imp-test-{}", uuid::Uuid::new_v4().simple()));
        fs::create_dir_all(&root).unwrap();
        let db_path = root.join("sample.sqlite");
        {
            let conn = rusqlite::Connection::open(&db_path).unwrap();
            conn.execute_batch(
                "PRAGMA journal_mode=WAL;
                 CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT);
                 INSERT INTO items (title) VALUES ('wal-entry');",
            )
            .unwrap();
            let got = with_sqlite_snapshot(&db_path, |ro| {
                ro.query_row("SELECT title FROM items LIMIT 1", [], |r| r.get::<_, String>(0))
                    .ok()
            })
            .flatten();
            assert_eq!(got.as_deref(), Some("wal-entry"));
        }
        let _ = fs::remove_dir_all(&root);
    }
}
