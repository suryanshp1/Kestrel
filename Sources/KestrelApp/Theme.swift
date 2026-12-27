import AppKit

/// Architectural light/dark instrument palette aligned with Taste Skill 2.6 (Resources/web/styles.css).
/// Zero purple, zero neon, zero gradient slop.
enum KestrelTheme {
    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static let ground = dynamic(
        light: NSColor(srgbRed: 0.965, green: 0.961, blue: 0.949, alpha: 1), // #F6F5F2 warm stone
        dark:  NSColor(srgbRed: 0.078, green: 0.082, blue: 0.090, alpha: 1)  // #141517 charcoal
    )

    static let sidebar = dynamic(
        light: NSColor(srgbRed: 0.937, green: 0.929, blue: 0.910, alpha: 1), // #EFEDE8
        dark:  NSColor(srgbRed: 0.106, green: 0.114, blue: 0.125, alpha: 1)  // #1B1D20
    )

    static let surface = dynamic(
        light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1),
        dark:  NSColor(srgbRed: 0.137, green: 0.149, blue: 0.169, alpha: 1)  // #23262B
    )

    static let ink = dynamic(
        light: NSColor(srgbRed: 0.090, green: 0.094, blue: 0.102, alpha: 1), // #17181A
        dark:  NSColor(srgbRed: 0.925, green: 0.922, blue: 0.906, alpha: 1)  // #ECEBE7
    )

    static let inkMuted = dynamic(
        light: NSColor(srgbRed: 0.333, green: 0.349, blue: 0.380, alpha: 1), // #555961
        dark:  NSColor(srgbRed: 0.624, green: 0.639, blue: 0.667, alpha: 1)  // #9FA3AA
    )

    static let hairline = dynamic(
        light: NSColor(srgbRed: 0.847, green: 0.835, blue: 0.804, alpha: 1), // #D8D5CD
        dark:  NSColor(srgbRed: 0.180, green: 0.196, blue: 0.220, alpha: 1)  // #2E3238
    )

    static let accent = dynamic(
        light: NSColor(srgbRed: 0.122, green: 0.294, blue: 0.263, alpha: 1), // #1F4B43 forest-slate
        dark:  NSColor(srgbRed: 0.408, green: 0.690, blue: 0.631, alpha: 1)  // #68B0A1
    )

    static let danger = dynamic(
        light: NSColor(srgbRed: 0.651, green: 0.227, blue: 0.169, alpha: 1), // #A63A2B terracotta-brick
        dark:  NSColor(srgbRed: 0.875, green: 0.467, blue: 0.404, alpha: 1)  // #DF7767
    )

    static let warn = dynamic(
        light: NSColor(srgbRed: 0.510, green: 0.325, blue: 0.078, alpha: 1), // #825314
        dark:  NSColor(srgbRed: 0.875, green: 0.690, blue: 0.412, alpha: 1)  // #DFB069
    )

    static func uiFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: weight)
    }

    static func monoFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }

    static let widevineAppHints: [String: String] = [
        "open.spotify.com": "Spotify"
    ]
}
