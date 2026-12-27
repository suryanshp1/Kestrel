import Foundation

struct ReaderArticle: Equatable, Sendable {
    let title: String
    let byline: String
    let host: String
    let paragraphs: [String]
    let readingTimeMinutes: Int
}

enum ReaderTypography: String, Codable, CaseIterable, Sendable {
    case serif
    case sans
    case mono

    var cssFontFamily: String {
        switch self {
        case .serif: return "Charter, 'Iowan Old Style', Georgia, serif"
        case .sans: return "-apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif"
        case .mono: return "'SF Mono', ui-monospace, Menlo, monospace"
        }
    }
}

/// Pure, strict-CSP Reader Mode renderer that accepts only plain-text article blocks
/// and escapes every untrusted character so scripts/HTML can never execute inside Reader view.
enum ReaderModeController {
    nonisolated static let minFontSizePx = 14
    nonisolated static let maxFontSizePx = 28

    nonisolated static func estimateReadingTime(wordCount: Int) -> Int {
        guard wordCount > 0 else { return 1 }
        return max(1, Int((Double(wordCount) / 225.0).rounded(.up)))
    }

    nonisolated static func escapeHTML(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    nonisolated static func parseArticleJSON(_ json: String) -> ReaderArticle? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let title = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let byline = (obj["byline"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host = (obj["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawBlocks = (obj["blocks"] as? [String]) ?? []
        let paragraphs = rawBlocks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return nil }
        let words = paragraphs.reduce(0) { $0 + $1.split(whereSeparator: { $0.isWhitespace }).count }
        return ReaderArticle(
            title: title.isEmpty ? (host.isEmpty ? "Article" : host) : title,
            byline: byline,
            host: host,
            paragraphs: paragraphs,
            readingTimeMinutes: estimateReadingTime(wordCount: words)
        )
    }

    nonisolated static func renderHTML(
        article: ReaderArticle,
        typography: ReaderTypography = .serif,
        fontSizePx: Int = 18,
        dark: Bool = false
    ) -> String {
        let clampedSize = max(minFontSizePx, min(maxFontSizePx, fontSizePx))
        let bg = dark ? "#141517" : "#F6F5F2"
        let ink = dark ? "#ECEBE7" : "#17181A"
        let muted = dark ? "#9FA3AA" : "#555961"
        let accent = dark ? "#68B0A1" : "#1F4B43"
        let hairline = dark ? "#2A2C30" : "#E0DDD6"

        var metaParts: [String] = []
        if !article.host.isEmpty { metaParts.append(escapeHTML(article.host)) }
        if !article.byline.isEmpty { metaParts.append(escapeHTML(article.byline)) }
        metaParts.append("\(article.readingTimeMinutes) min read")
        let metaLine = metaParts.joined(separator: " · ")

        let bodyHTML = article.paragraphs.map { raw -> String in
            if raw.hasPrefix("## ") {
                return "<h2>\(escapeHTML(String(raw.dropFirst(3))))</h2>"
            }
            if raw.hasPrefix("# ") {
                return "<h2>\(escapeHTML(String(raw.dropFirst(2))))</h2>"
            }
            if raw.hasPrefix("> ") {
                return "<blockquote>\(escapeHTML(String(raw.dropFirst(2))))</blockquote>"
            }
            return "<p>\(escapeHTML(raw))</p>"
        }.joined(separator: "\n")

        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <title>\(escapeHTML(article.title))</title>
        <style>
          body { margin: 0; padding: 3.5rem 1.5rem 5rem; background: \(bg); color: \(ink); font-family: \(typography.cssFontFamily); font-size: \(clampedSize)px; line-height: 1.68; -webkit-font-smoothing: antialiased; }
          article { max-width: 68ch; margin: 0 auto; }
          header { margin-bottom: 2.2rem; padding-bottom: 1.25rem; border-bottom: 1px solid \(hairline); }
          h1 { font-size: 1.9em; line-height: 1.22; letter-spacing: -0.02em; margin: 0 0 0.65rem; font-weight: 600; }
          .meta { font-family: -apple-system, BlinkMacSystemFont, sans-serif; font-size: 0.8rem; color: \(muted); letter-spacing: 0.01em; }
          h2 { font-size: 1.28em; line-height: 1.32; margin: 2rem 0 0.65rem; font-weight: 600; }
          p { margin: 0 0 1.2em; }
          blockquote { margin: 1.5rem 0; padding: 0.25rem 0 0.25rem 1rem; border-left: 3px solid \(accent); color: \(muted); font-style: italic; }
        </style>
        </head>
        <body>
        <article>
          <header>
            <h1>\(escapeHTML(article.title))</h1>
            <div class="meta">\(metaLine)</div>
          </header>
          \(bodyHTML)
        </article>
        </body>
        </html>
        """
    }
}
