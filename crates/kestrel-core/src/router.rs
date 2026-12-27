use regex::Regex;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::{LazyLock, OnceLock};

static LIGHTPANDA_BIN: OnceLock<Option<PathBuf>> = OnceLock::new();

/// Resolves and caches the optional Lightpanda binary path once per process.
pub fn lightpanda_path() -> Option<&'static PathBuf> {
    LIGHTPANDA_BIN
        .get_or_init(|| {
            std::process::Command::new("which")
                .arg("lightpanda")
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| PathBuf::from(String::from_utf8_lossy(&o.stdout).trim()))
                .filter(|p| p.exists())
        })
        .as_ref()
}

static SCRIPT_STYLE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?is)<script\b[^>]*>.*?</script>|<style\b[^>]*>.*?</style>|<noscript\b[^>]*>.*?</noscript>|<svg\b[^>]*>.*?</svg>")
        .unwrap()
});
static TAG_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<[^>]+>").unwrap());
static INTERACTIVE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a>|<button\b([^>]*)>(.*?)</button>|<select\b([^>]*)>(.*?)</select>|<textarea\b([^>]*)>(.*?)</textarea>|<input\b([^>]*)/?>")
        .unwrap()
});
static ATTR_HREF_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)(?:href|aria-label|placeholder|name|type|value)=["']([^"']{1,120})["']"#).unwrap());
static TURNSTILE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)(cf-turnstile|challenges\.cloudflare\.com|just a moment\.\.\.|verify you are human|captcha|recaptcha|hcaptcha)")
        .unwrap()
});
static AUTH_WALL_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)(type=["']password["']|sign\s+in\s+to\s+continue|log\s+in\s+to\s+your\s+account|/login|/signin)"#)
        .unwrap()
});

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AxElement {
    pub ref_id: String,
    pub role: String,
    pub label: String,
    pub detail: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AxTreeSnapshot {
    pub url: String,
    pub elements: Vec<AxElement>,
    pub ax_text: String,
    pub markdown: String,
    pub token_estimate: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RouterDecision {
    pub url: String,
    pub lane: String, // "zero_paint" | "authenticated_visual"
    pub needs_visual_fallback: bool,
    pub fallback_reason: Option<String>,
    pub lightpanda_sidecar_detected: bool,
    pub snapshot: AxTreeSnapshot,
}

static HTML_COMMENT_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?s)<!--.*?-->").unwrap());
static PRE_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<pre\b[^>]*>(.*?)</pre>").unwrap());
static CODE_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<code\b[^>]*>(.*?)</code>").unwrap());
static LINK_MD_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?is)<a\b[^>]*href=["']([^"']+)["'][^>]*>(.*?)</a>"#).unwrap());
static IMG_MD_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<img\b([^>]*)/?>").unwrap());
static HEADING_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<h([1-6])\b[^>]*>(.*?)</h[1-6]>").unwrap());
static LI_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<li\b[^>]*>(.*?)</li>").unwrap());
static BLOCKQUOTE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<blockquote\b[^>]*>(.*?)</blockquote>").unwrap());
static TR_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<tr\b[^>]*>(.*?)</tr>").unwrap());
static TH_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<th\b").unwrap());
static CELL_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<t[hd]\b[^>]*>(.*?)</t[hd]>").unwrap());
static BLOCK_BREAK_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)</?(?:p|div|section|article|header|footer|main|ul|ol|table|thead|tbody|br\s*/?|hr\s*/?)[^>]*>").unwrap());
static ATTR_ALT_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?i)alt=["']([^"']*)["']"#).unwrap());
static ATTR_SRC_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?i)src=["']([^"']+)["']"#).unwrap());

/// Iterative HTML-to-Markdown converter stripping scripts, styles, SVGs, comments, and ARIA noise.
/// Preserves headings, links, images, lists, blockquotes, code blocks, inline code, and tables.
pub fn html_to_markdown(html: &str, max_chars: usize) -> String {
    let mut s = SCRIPT_STYLE_RE.replace_all(html, " ").into_owned();
    s = HTML_COMMENT_RE.replace_all(&s, " ").into_owned();

    // Protect fenced code blocks using placeholders so inner tags/whitespace stay intact.
    let mut code_blocks: Vec<String> = Vec::new();
    s = PRE_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let inner_raw = caps.get(1).map(|m| m.as_str()).unwrap_or("");
            let code_text = decode_entities(&TAG_RE.replace_all(inner_raw, ""));
            let trimmed = code_text.trim();
            let idx = code_blocks.len();
            code_blocks.push(format!("\n```\n{}\n```\n", trimmed));
            format!("\n__KESTREL_CODE_{}__\n", idx)
        })
        .into_owned();

    s = CODE_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let inner = decode_entities(&TAG_RE.replace_all(caps.get(1).map(|m| m.as_str()).unwrap_or(""), ""));
            let t = inner.trim();
            if t.is_empty() { String::new() } else { format!("`{}`", t) }
        })
        .into_owned();

    s = IMG_MD_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let attrs = caps.get(1).map(|m| m.as_str()).unwrap_or("");
            let alt = ATTR_ALT_RE.captures(attrs).and_then(|c| c.get(1)).map(|m| m.as_str()).unwrap_or("");
            let src = ATTR_SRC_RE.captures(attrs).and_then(|c| c.get(1)).map(|m| m.as_str()).unwrap_or("");
            if src.is_empty() { String::new() } else { format!("![{}]({})", alt.trim(), src.trim()) }
        })
        .into_owned();

    s = LINK_MD_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let href = caps.get(1).map(|m| m.as_str().trim()).unwrap_or("");
            let text = normalize_ws(&decode_entities(&TAG_RE.replace_all(caps.get(2).map(|m| m.as_str()).unwrap_or(""), "")));
            if text.is_empty() || href.starts_with("javascript:") {
                text
            } else {
                format!("[{}]({})", text, href)
            }
        })
        .into_owned();

    s = HEADING_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let level: usize = caps.get(1).and_then(|m| m.as_str().parse().ok()).unwrap_or(2).clamp(1, 6);
            let text = normalize_ws(&decode_entities(&TAG_RE.replace_all(caps.get(2).map(|m| m.as_str()).unwrap_or(""), "")));
            if text.is_empty() { String::new() } else { format!("\n{} {}\n", "#".repeat(level), text) }
        })
        .into_owned();

    s = TR_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let row = caps.get(1).map(|m| m.as_str()).unwrap_or("");
            let is_header = TH_RE.is_match(row);
            let cells: Vec<String> = CELL_RE
                .captures_iter(row)
                .map(|c| normalize_ws(&decode_entities(&TAG_RE.replace_all(c.get(1).map(|m| m.as_str()).unwrap_or(""), ""))))
                .collect();
            if cells.is_empty() {
                String::new()
            } else if is_header {
                let sep = vec!["---"; cells.len()].join(" | ");
                format!("\n| {} |\n| {} |\n", cells.join(" | "), sep)
            } else {
                format!("\n| {} |\n", cells.join(" | "))
            }
        })
        .into_owned();

    s = LI_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let text = normalize_ws(&decode_entities(&TAG_RE.replace_all(caps.get(1).map(|m| m.as_str()).unwrap_or(""), "")));
            if text.is_empty() { String::new() } else { format!("\n- {}\n", text) }
        })
        .into_owned();

    s = BLOCKQUOTE_RE
        .replace_all(&s, |caps: &regex::Captures| {
            let text = normalize_ws(&decode_entities(&TAG_RE.replace_all(caps.get(1).map(|m| m.as_str()).unwrap_or(""), "")));
            if text.is_empty() { String::new() } else { format!("\n> {}\n", text) }
        })
        .into_owned();

    s = BLOCK_BREAK_RE.replace_all(&s, "\n").into_owned();
    s = TAG_RE.replace_all(&s, " ").into_owned();
    s = decode_entities(&s);

    let mut lines: Vec<String> = Vec::new();
    let mut blank_run = 0usize;
    for raw_line in s.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            blank_run += 1;
            if blank_run <= 1 && !lines.is_empty() {
                lines.push(String::new());
            }
            continue;
        }
        blank_run = 0;
        let collapsed = trimmed.split_whitespace().collect::<Vec<_>>().join(" ");
        if let Some(rest) = collapsed.strip_prefix("__KESTREL_CODE_") {
            if let Some(idx_str) = rest.strip_suffix("__") {
                if let Ok(idx) = idx_str.parse::<usize>() {
                    if let Some(block) = code_blocks.get(idx) {
                        lines.push(block.trim_matches('\n').to_string());
                        continue;
                    }
                }
            }
        }
        lines.push(collapsed);
    }

    // Tighten blank lines between consecutive Markdown list items or table rows.
    let mut tightened: Vec<String> = Vec::with_capacity(lines.len());
    for i in 0..lines.len() {
        if lines[i].is_empty() && !tightened.is_empty() && i + 1 < lines.len() {
            let prev = tightened.last().unwrap();
            let next = &lines[i + 1];
            let both_list = prev.starts_with("- ") && next.starts_with("- ");
            let both_table = prev.starts_with("| ") && next.starts_with("| ");
            if both_list || both_table {
                continue;
            }
        }
        tightened.push(lines[i].clone());
    }

    tightened.join("\n").trim().chars().take(max_chars.max(1)).collect()
}

fn decode_entities(input: &str) -> String {
    input
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'")
        .replace("&nbsp;", " ")
}

/// Converts raw HTML into an ad-stripped semantic Accessibility Tree with integer `@eN` refs
/// targeting the ~120 tokens/step profile instead of ~1,500-token vision screenshots.
pub fn html_to_axtree(html: &str, page_url: &str, max_elements: usize) -> AxTreeSnapshot {
    let cleaned = SCRIPT_STYLE_RE.replace_all(html, " ");
    let mut elements = Vec::new();
    let mut ax_lines = Vec::new();

    for cap in INTERACTIVE_RE.captures_iter(&cleaned) {
        if elements.len() >= max_elements.max(1) {
            break;
        }
        let (tag, attrs, inner) = if let (Some(a), Some(i)) = (cap.get(1), cap.get(2)) {
            ("a", a.as_str(), i.as_str())
        } else if let (Some(a), Some(i)) = (cap.get(3), cap.get(4)) {
            ("button", a.as_str(), i.as_str())
        } else if let (Some(a), Some(i)) = (cap.get(5), cap.get(6)) {
            ("select", a.as_str(), i.as_str())
        } else if let (Some(a), Some(i)) = (cap.get(7), cap.get(8)) {
            ("textarea", a.as_str(), i.as_str())
        } else if let Some(a) = cap.get(9) {
            ("input", a.as_str(), "")
        } else {
            continue;
        };
        let inner_text = normalize_ws(&TAG_RE.replace_all(inner, " "));

        let mut detail = None;
        let mut label = inner_text;
        for acap in ATTR_HREF_RE.captures_iter(attrs) {
            let val = acap.get(1).map(|m| m.as_str().trim()).unwrap_or("");
            if !val.is_empty() {
                if label.is_empty() {
                    label = val.chars().take(64).collect();
                } else if detail.is_none() && val != label {
                    detail = Some(val.chars().take(80).collect());
                }
            }
        }
        if label.is_empty() {
            continue;
        }
        let role = match tag {
            "a" => "link",
            "button" => "button",
            "input" => "textbox",
            "select" => "combobox",
            "textarea" => "textbox",
            _ => "control",
        };
        let ref_id = format!("@e{}", elements.len() + 1);
        let short_label: String = label.chars().take(72).collect();
        ax_lines.push(format!("{} {} \"{}\"", ref_id, role, short_label));
        elements.push(AxElement {
            ref_id,
            role: role.into(),
            label: short_label,
            detail,
        });
    }

    let markdown = html_to_markdown(html, 3000);
    let ax_text = ax_lines.join("\n");
    let combined_chars = ax_text.len() + markdown.len().min(600);
    let token_estimate = (combined_chars / 4).max(1);

    AxTreeSnapshot {
        url: page_url.to_string(),
        elements,
        ax_text,
        markdown,
        token_estimate,
    }
}

/// Adaptive Task Router deciding whether a task stays in the Zero-Paint Headless Worker Pool
/// or promotes automatically to the Authenticated Visual WKWebView Lane.
pub fn classify_route(
    url: &str,
    http_status: u32,
    html_or_text: &str,
    requires_auth: bool,
    has_overlay: bool,
) -> RouterDecision {
    let snapshot = html_to_axtree(html_or_text, url, 64);
    let lightpanda_available = lightpanda_path().is_some();

    let fallback_reason = if requires_auth || AUTH_WALL_RE.is_match(html_or_text) {
        Some("Authentication wall or login form detected — promoting to persistent Visual WKWebView lane".into())
    } else if http_status == 403 || http_status == 429 {
        Some(format!(
            "HTTP {} challenge — promoting to Visual WKWebView lane",
            http_status
        ))
    } else if TURNSTILE_RE.is_match(html_or_text) {
        Some("Bot/CAPTCHA challenge detected — pausing for Visual WKWebView / human check".into())
    } else if has_overlay {
        Some("Interactive CSS overlay detected — promoting to Visual WKWebView lane".into())
    } else if snapshot.markdown.trim().len() < 40 && snapshot.elements.is_empty() {
        Some("Sparse/JS-hydrated DOM — promoting to Visual WKWebView lane".into())
    } else {
        None
    };

    let needs_visual_fallback = fallback_reason.is_some();
    let lane = if needs_visual_fallback {
        "authenticated_visual"
    } else {
        "zero_paint"
    };

    RouterDecision {
        url: url.to_string(),
        lane: lane.into(),
        needs_visual_fallback,
        fallback_reason,
        lightpanda_sidecar_detected: lightpanda_available,
        snapshot,
    }
}

fn normalize_ws(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn routes_public_html_to_zero_paint() {
        let html = r#"<html><body><h1>Docs</h1><p>This is a complete public documentation page with plenty of readable text for zero-paint extraction.</p><a href="/guide">Read guide</a><button>Copy snippet</button></body></html>"#;
        let d = classify_route("https://docs.example.com", 200, html, false, false);
        assert_eq!(d.lane, "zero_paint");
        assert!(!d.needs_visual_fallback);
        assert!(d.snapshot.ax_text.contains("@e1 link \"Read guide\""));
    }

    #[test]
    fn promotes_auth_and_turnstile_to_visual() {
        let d = classify_route(
            "https://app.example.com",
            403,
            "<div>Just a moment... cf-turnstile</div>",
            false,
            false,
        );
        assert_eq!(d.lane, "authenticated_visual");
        assert!(d.needs_visual_fallback);
    }

    #[test]
    fn converts_html_structure_to_markdown() {
        let html = r#"<html><body><script>evil()</script><h1>Guide</h1><p>Read <a href="https://example.com">docs</a>.</p><ul><li>One</li><li>Two</li></ul><table><thead><tr><th>Name</th><th>Role</th></tr></thead><tbody><tr><td>Alice</td><td>Admin</td></tr></tbody></table><pre><code>let x = 1;</code></pre></body></html>"#;
        let md = html_to_markdown(html, 1000);
        assert!(md.contains("# Guide"), "got: {}", md);
        assert!(md.contains("[docs](https://example.com)"), "got: {}", md);
        assert!(md.contains("- One\n- Two"), "list items should be tight, got: {}", md);
        assert!(md.contains("| Name | Role |\n| --- | --- |\n| Alice | Admin |"), "table should have GFM separator, got: {}", md);
        assert!(md.contains("```"), "got: {}", md);
        assert!(!md.contains("evil()"), "got: {}", md);
    }
}
