use regex::Regex;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::{LazyLock, OnceLock};

static LIGHTPANDA_BIN: OnceLock<Option<PathBuf>> = OnceLock::new();

/// Resolves and caches the optional Lightpanda binary path from fixed trusted directories only
/// (never executes `which` against an attacker-influenceable `$PATH`).
pub fn lightpanda_path() -> Option<&'static PathBuf> {
    use std::os::unix::fs::PermissionsExt;
    LIGHTPANDA_BIN
        .get_or_init(|| {
            let candidates = [
                "/opt/homebrew/bin/lightpanda",
                "/usr/local/bin/lightpanda",
            ];
            for c in candidates {
                let p = PathBuf::from(c);
                if let Ok(meta) = std::fs::symlink_metadata(&p) {
                    if meta.file_type().is_file() && (meta.permissions().mode() & 0o022) == 0 {
                        return Some(p);
                    }
                }
            }
            None
        })
        .as_ref()
}

fn is_safe_markdown_url(raw: &str) -> bool {
    let cleaned: String = raw.chars().filter(|c| !c.is_ascii_control() && !c.is_whitespace()).collect();
    let lower = cleaned.to_ascii_lowercase();
    if lower.is_empty() {
        return false;
    }
    lower.starts_with("http://")
        || lower.starts_with("https://")
        || lower.starts_with('/')
        || lower.starts_with('#')
        || lower.starts_with("./")
        || lower.starts_with("../")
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

/// Linear-time single-pass HTML-to-Markdown converter stripping scripts, styles, SVGs, comments,
/// and ARIA noise. Preserves headings, links, images, lists, blockquotes, fenced code, inline code,
/// and GFM tables without multi-pass regex allocations or backtracking risk.
pub fn html_to_markdown(html: &str, max_chars: usize) -> String {
    let mut out = String::with_capacity(html.len().min(max_chars.max(64)));
    let mut skip_tag: Option<&'static str> = None;
    let mut in_pre = false;
    let mut in_code = false;
    let mut link_href: Option<String> = None;
    let mut link_text = String::new();
    let mut table_row_cells: Vec<String> = Vec::new();
    let mut table_row_is_header = false;
    let mut cell_buf: Option<String> = None;

    let bytes = html.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;

    let push_text = |chunk: &str,
                     in_pre: bool,
                     out: &mut String,
                     link_href: &Option<String>,
                     link_text: &mut String,
                     cell_buf: &mut Option<String>| {
        if chunk.is_empty() {
            return;
        }
        let decoded = decode_entities(chunk);
        if let Some(cb) = cell_buf.as_mut() {
            cb.push_str(&decoded);
        } else if link_href.is_some() {
            link_text.push_str(&decoded);
        } else if in_pre {
            out.push_str(&decoded);
        } else {
            let mut last_space = out.ends_with([' ', '\n', '\t']) || out.is_empty();
            for ch in decoded.chars() {
                if ch.is_whitespace() {
                    if !last_space {
                        out.push(' ');
                        last_space = true;
                    }
                } else {
                    out.push(ch);
                    last_space = false;
                }
            }
        }
    };

    while i < len {
        if out.len() > max_chars.saturating_mul(2).max(4096) {
            break;
        }
        if bytes[i] != b'<' {
            let start = i;
            while i < len && bytes[i] != b'<' {
                i += 1;
            }
            if skip_tag.is_none() {
                push_text(&html[start..i], in_pre, &mut out, &link_href, &mut link_text, &mut cell_buf);
            }
            continue;
        }

        // HTML comment <!-- ... -->
        if html[i..].starts_with("<!--") {
            if let Some(end_rel) = html[i + 4..].find("-->") {
                i += 4 + end_rel + 3;
                continue;
            } else {
                break;
            }
        }

        // Locate closing '>' respecting quoted attribute values.
        let tag_start = i + 1;
        let mut j = tag_start;
        let mut quote: Option<u8> = None;
        while j < len {
            let b = bytes[j];
            if let Some(q) = quote {
                if b == q {
                    quote = None;
                }
            } else if b == b'"' || b == b'\'' {
                quote = Some(b);
            } else if b == b'>' {
                break;
            }
            j += 1;
        }
        if j >= len {
            break;
        }
        let raw_tag = html[tag_start..j].trim();
        i = j + 1;

        if raw_tag.is_empty() || raw_tag.starts_with('!') || raw_tag.starts_with('?') {
            continue;
        }

        let is_close = raw_tag.starts_with('/');
        let inner_tag = if is_close { raw_tag[1..].trim_start() } else { raw_tag };
        let name_end = inner_tag
            .find(|c: char| c.is_whitespace() || c == '/')
            .unwrap_or(inner_tag.len());
        let tag_name = inner_tag[..name_end].to_ascii_lowercase();
        let attrs = if !is_close && name_end < inner_tag.len() {
            &inner_tag[name_end..]
        } else {
            ""
        };

        // Inside skipped container (<script>, <style>, <noscript>, <svg>): ignore until matching close.
        if let Some(active_skip) = skip_tag {
            if is_close && tag_name == active_skip {
                skip_tag = None;
            }
            continue;
        }
        if !is_close {
            match tag_name.as_str() {
                "script" => { skip_tag = Some("script"); continue; }
                "style" => { skip_tag = Some("style"); continue; }
                "noscript" => { skip_tag = Some("noscript"); continue; }
                "svg" => { skip_tag = Some("svg"); continue; }
                "title" => { skip_tag = Some("title"); continue; }
                _ => {}
            }
        }

        match (is_close, tag_name.as_str()) {
            (false, "pre") => {
                in_pre = true;
                ensure_newline(&mut out);
                out.push_str("```\n");
            }
            (true, "pre") => {
                in_pre = false;
                if !out.ends_with('\n') {
                    out.push('\n');
                }
                out.push_str("```\n");
            }
            (false, "code") if !in_pre => {
                in_code = true;
                if let Some(cb) = cell_buf.as_mut() {
                    cb.push('`');
                } else if link_href.is_some() {
                    link_text.push('`');
                } else {
                    out.push('`');
                }
            }
            (true, "code") if in_code => {
                in_code = false;
                if let Some(cb) = cell_buf.as_mut() {
                    cb.push('`');
                } else if link_href.is_some() {
                    link_text.push('`');
                } else {
                    out.push('`');
                }
            }
            (false, "img") => {
                let alt = extract_html_attr(attrs, "alt").unwrap_or_default();
                if let Some(src) = extract_html_attr(attrs, "src").filter(|s| is_safe_markdown_url(s.trim())) {
                    let md = format!("![{}]({})", alt.trim(), src.trim());
                    if let Some(cb) = cell_buf.as_mut() {
                        cb.push_str(&md);
                    } else if link_href.is_some() {
                        link_text.push_str(&md);
                    } else {
                        out.push_str(&md);
                    }
                }
            }
            (false, "a") => {
                if let Some(href) = extract_html_attr(attrs, "href") {
                    let trimmed = href.trim().to_string();
                    if is_safe_markdown_url(&trimmed) {
                        link_href = Some(trimmed);
                        link_text.clear();
                    }
                }
            }
            (true, "a") => {
                if let Some(href) = link_href.take() {
                    let clean_text = normalize_ws(&link_text);
                    link_text.clear();
                    let rendered = if clean_text.is_empty() {
                        String::new()
                    } else {
                        format!("[{}]({})", clean_text, href)
                    };
                    if let Some(cb) = cell_buf.as_mut() {
                        cb.push_str(&rendered);
                    } else {
                        out.push_str(&rendered);
                    }
                }
            }
            (false, "h1" | "h2" | "h3" | "h4" | "h5" | "h6") => {
                let level = tag_name.as_bytes()[1].saturating_sub(b'0').clamp(1, 6) as usize;
                ensure_newline(&mut out);
                for _ in 0..level {
                    out.push('#');
                }
                out.push(' ');
            }
            (true, "h1" | "h2" | "h3" | "h4" | "h5" | "h6") => {
                ensure_newline(&mut out);
            }
            (false, "li") => {
                ensure_newline(&mut out);
                out.push_str("- ");
            }
            (true, "li") => {
                ensure_newline(&mut out);
            }
            (false, "blockquote") => {
                ensure_newline(&mut out);
                out.push_str("> ");
            }
            (true, "blockquote") => {
                ensure_newline(&mut out);
            }
            (false, "tr") => {
                table_row_cells.clear();
                table_row_is_header = false;
            }
            (false, "th") => {
                table_row_is_header = true;
                cell_buf = Some(String::new());
            }
            (false, "td") => {
                cell_buf = Some(String::new());
            }
            (true, "th" | "td") => {
                if let Some(cb) = cell_buf.take() {
                    table_row_cells.push(normalize_ws(&cb));
                }
            }
            (true, "tr") => {
                if let Some(cb) = cell_buf.take() {
                    table_row_cells.push(normalize_ws(&cb));
                }
                if !table_row_cells.is_empty() {
                    ensure_newline(&mut out);
                    out.push_str("| ");
                    out.push_str(&table_row_cells.join(" | "));
                    out.push_str(" |\n");
                    if table_row_is_header {
                        out.push_str("| ");
                        for i in 0..table_row_cells.len() {
                            if i > 0 {
                                out.push_str(" | ");
                            }
                            out.push_str("---");
                        }
                        out.push_str(" |\n");
                    }
                    table_row_cells.clear();
                }
            }
            (false, "br") => {
                if let Some(cb) = cell_buf.as_mut() {
                    cb.push(' ');
                } else {
                    out.push('\n');
                }
            }
            (false, "hr") => {
                ensure_newline(&mut out);
                out.push_str("---\n");
            }
            (_, "p" | "div" | "section" | "article" | "header" | "footer" | "main" | "ul" | "ol" | "table" | "thead" | "tbody") => {
                ensure_newline(&mut out);
            }
            _ => {}
        }
    }

    // Flush any dangling link buffer gracefully.
    if let Some(href) = link_href.take() {
        let clean_text = normalize_ws(&link_text);
        if !clean_text.is_empty() {
            out.push_str(&format!("[{}]({})", clean_text, href));
        }
    }

    // Final normalization: collapse blank runs and tighten list/table rows.
    let mut lines: Vec<String> = Vec::new();
    let mut in_fenced = false;
    let mut blank_run = 0usize;
    for raw_line in out.lines() {
        if raw_line.trim() == "```" {
            in_fenced = !in_fenced;
            blank_run = 0;
            lines.push("```".to_string());
            continue;
        }
        if in_fenced {
            lines.push(raw_line.to_string());
            continue;
        }
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            blank_run += 1;
            if blank_run <= 1 && !lines.is_empty() {
                lines.push(String::new());
            }
            continue;
        }
        blank_run = 0;
        lines.push(trimmed.to_string());
    }

        let mut tightened: Vec<String> = Vec::with_capacity(lines.len());
    let mut iter = lines.into_iter().peekable();
    while let Some(line) = iter.next() {
        if line.is_empty() && !tightened.is_empty() {
            if let Some(next) = iter.peek() {
                let prev = tightened.last().unwrap();
                let both_list = prev.starts_with("- ") && next.starts_with("- ");
                let both_table = prev.starts_with("| ") && next.starts_with("| ");
                if both_list || both_table {
                    continue;
                }
            }
        }
        tightened.push(line);
    }

    tightened.join("\n").trim().chars().take(max_chars.max(1)).collect()
}

fn ensure_newline(out: &mut String) {
    if !out.is_empty() && !out.ends_with('\n') {
        out.push('\n');
    }
}

/// Extracts a quoted or unquoted HTML attribute value case-insensitively without regex allocations.
fn extract_html_attr(attrs: &str, name: &str) -> Option<String> {
    let bytes = attrs.as_bytes();
    let name_bytes = name.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        if bytes[i] == b'/' || bytes[i] == b'>' {
            i += 1;
            continue;
        }
        let key_start = i;
        while i < bytes.len() && !bytes[i].is_ascii_whitespace() && bytes[i] != b'=' && bytes[i] != b'/' && bytes[i] != b'>' {
            i += 1;
        }
        if i == key_start {
            i += 1;
            continue;
        }
        let key = &bytes[key_start..i];
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] != b'=' {
            continue;
        }
        i += 1; // skip '='
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let val = if i < bytes.len() && (bytes[i] == b'"' || bytes[i] == b'\'') {
            let q = bytes[i];
            i += 1;
            let v_start = i;
            while i < bytes.len() && bytes[i] != q {
                i += 1;
            }
            let slice = &attrs[v_start..i];
            if i < bytes.len() {
                i += 1;
            }
            slice
        } else {
            let v_start = i;
            while i < bytes.len() && !bytes[i].is_ascii_whitespace() && bytes[i] != b'>' {
                i += 1;
            }
            &attrs[v_start..i]
        };
        if key.len() == name_bytes.len() && key.iter().zip(name_bytes.iter()).all(|(a, b)| a.eq_ignore_ascii_case(b)) {
            return Some(decode_entities(val));
        }
    }
    None
}

/// Single-pass HTML entity decoder avoiding 7 intermediate String allocations.
fn decode_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp..];
        if let Some(semi) = after.find(';').filter(|&p| p <= 10) {
            let ent = &after[1..semi];
            let decoded = match ent {
                "amp" => Some('&'),
                "lt" => Some('<'),
                "gt" => Some('>'),
                "quot" => Some('"'),
                "#39" | "apos" => Some('\''),
                "nbsp" => Some(' '),
                _ if ent.starts_with("#x") || ent.starts_with("#X") => {
                    u32::from_str_radix(&ent[2..], 16).ok().and_then(char::from_u32)
                }
                _ if ent.starts_with('#') => ent[1..].parse::<u32>().ok().and_then(char::from_u32),
                _ => None,
            };
            if let Some(ch) = decoded {
                out.push(ch);
                rest = &after[semi + 1..];
                continue;
            }
        }
        out.push('&');
        rest = &after[1..];
    }
    out.push_str(rest);
    out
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

    #[test]
    fn tokenizer_handles_comments_entities_and_nested_code() {
        let html = r#"<!-- hidden --><style>.x{color:red}</style><p>AT&amp;T &mdash; &#65; &lt;ok&gt; <code>fn f()</code></p><img alt="Logo" src="https://x.test/logo.png"><a href="javascript:alert(1)">Skip</a>"#;
        let md = html_to_markdown(html, 1000);
        assert!(md.contains("AT&T"), "got: {}", md);
        assert!(md.contains("A <ok>"), "got: {}", md);
        assert!(md.contains("`fn f()`"), "got: {}", md);
        assert!(md.contains("![Logo](https://x.test/logo.png)"), "got: {}", md);
        assert!(!md.contains("hidden") && !md.contains("color:red") && !md.contains("javascript:"));
    }

    #[test]
    fn self_closing_tags_with_slash_do_not_hang_markdown_or_axtree() {
        let html = r#"<html><head><title>Doc Title</title></head><body><img src="/a.png" /><img alt="Logo" src="/b.png"/><a href="/next" />Next</a><h1>Real Heading</h1></body></html>"#;
        let md = html_to_markdown(html, 1000);
        assert!(md.contains("![](/a.png)"), "got: {}", md);
        assert!(md.contains("![Logo](/b.png)"), "got: {}", md);
        assert!(md.contains("# Real Heading"), "got: {}", md);
        assert!(!md.contains("Doc Title"), "head <title> should not duplicate into body markdown, got: {}", md);

        let snap = html_to_axtree(html, "https://example.com", 32);
        assert!(!snap.markdown.is_empty());
    }
}
