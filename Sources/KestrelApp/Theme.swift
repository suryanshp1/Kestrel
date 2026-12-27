import AppKit

enum ThemeAppearance: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark

    var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct ThemePreset: Identifiable, Sendable {
    let id: String
    let name: String
    let lightHex: String
    let darkHex: String
}

struct AccentPalette: Equatable, Sendable {
    let selectedHex: String
    let lightHex: String
    let darkHex: String
    let softLightHex: String
    let softDarkHex: String
}

/// Architectural light/dark instrument palette aligned with Taste Skill 2.6 (Resources/web/styles.css).
/// Supports user-selected accent colors (presets or custom hex) and System / Light / Dark appearance.
enum KestrelTheme {
    static let defaultAccentHex = "#1F4B43"
    static let accentHexKey = "kestrel.themeAccentHex"
    static let appearanceKey = "kestrel.themeAppearance"
    static let didChangeNotification = Notification.Name("kestrel.themeDidChange")

    static let presets: [ThemePreset] = [
        ThemePreset(id: "forest", name: "Forest", lightHex: "#1F4B43", darkHex: "#68B0A1"),
        ThemePreset(id: "slate", name: "Slate", lightHex: "#2F4B6E", darkHex: "#7FA6D4"),
        ThemePreset(id: "cobalt", name: "Cobalt", lightHex: "#2352A0", darkHex: "#6B9DF2"),
        ThemePreset(id: "teal", name: "Teal", lightHex: "#15626B", darkHex: "#5BB8C2"),
        ThemePreset(id: "indigo", name: "Indigo", lightHex: "#433899", darkHex: "#968EE8"),
        ThemePreset(id: "plum", name: "Plum", lightHex: "#7A2E5C", darkHex: "#D482B3"),
        ThemePreset(id: "terracotta", name: "Terracotta", lightHex: "#A13D2D", darkHex: "#E07D6D"),
        ThemePreset(id: "amber", name: "Amber", lightHex: "#8F5B12", darkHex: "#E0AD5E"),
        ThemePreset(id: "graphite", name: "Graphite", lightHex: "#363A40", darkHex: "#A3A8B2"),
    ]

    private final class ThemeStateBox: @unchecked Sendable {
        let lock = NSLock()
        var palette: AccentPalette
        var appearance: ThemeAppearance

        init() {
            let savedHex = UserDefaults.standard.string(forKey: KestrelTheme.accentHexKey) ?? KestrelTheme.defaultAccentHex
            self.palette = KestrelTheme.derivePalette(from: savedHex)
            let savedAppearance = UserDefaults.standard.string(forKey: KestrelTheme.appearanceKey) ?? ThemeAppearance.system.rawValue
            self.appearance = ThemeAppearance(rawValue: savedAppearance) ?? .system
        }
    }

    private static let stateBox = ThemeStateBox()

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static func activePalette() -> AccentPalette {
        stateBox.lock.lock(); defer { stateBox.lock.unlock() }
        return stateBox.palette
    }

    static var currentAppearance: ThemeAppearance {
        stateBox.lock.lock(); defer { stateBox.lock.unlock() }
        return stateBox.appearance
    }

    static var currentAccentHex: String {
        activePalette().selectedHex
    }

    static func normalizeHex(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard stripped.count == 6,
              stripped.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return "#" + stripped.uppercased()
    }

    static func rgb(from hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        guard let norm = normalizeHex(hex) else { return nil }
        let s = norm.dropFirst()
        guard let val = UInt32(s, radix: 16) else { return nil }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return (r, g, b)
    }

    static func hexString(r: CGFloat, g: CGFloat, b: CGFloat) -> String {
        let ri = Int((max(0, min(1, r)) * 255.0).rounded())
        let gi = Int((max(0, min(1, g)) * 255.0).rounded())
        let bi = Int((max(0, min(1, b)) * 255.0).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    static func blend(
        _ fg: (r: CGFloat, g: CGFloat, b: CGFloat),
        onto bg: (r: CGFloat, g: CGFloat, b: CGFloat),
        alpha: CGFloat
    ) -> String {
        let a = max(0, min(1, alpha))
        return hexString(
            r: bg.r * (1 - a) + fg.r * a,
            g: bg.g * (1 - a) + fg.g * a,
            b: bg.b * (1 - a) + fg.b * a
        )
    }

    private static func adjustForContrast(
        rgb base: (r: CGFloat, g: CGFloat, b: CGFloat),
        isDarkSurface: Bool
    ) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let color = NSColor(srgbRed: base.r, green: base.g, blue: base.b, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        let lum = 0.2126 * base.r + 0.7152 * base.g + 0.0722 * base.b
        if isDarkSurface {
            // Ensure dark-mode accents stay readable on #141517 charcoal.
            let targetB = lum < 0.36 ? max(b, 0.76) : max(b, 0.68)
            let targetS = min(s, 0.56)
            let adjusted = NSColor(calibratedHue: h, saturation: targetS, brightness: targetB, alpha: 1)
                .usingColorSpace(.sRGB) ?? color
            return (adjusted.redComponent, adjusted.greenComponent, adjusted.blueComponent)
        } else {
            // Prevent overly bright custom colors (e.g. neon yellow/cyan) from disappearing on #F6F5F2 stone.
            let targetB = lum > 0.62 ? min(b, 0.54) : b
            let adjusted = NSColor(calibratedHue: h, saturation: s, brightness: targetB, alpha: 1)
                .usingColorSpace(.sRGB) ?? color
            return (adjusted.redComponent, adjusted.greenComponent, adjusted.blueComponent)
        }
    }

    static func derivePalette(from rawHex: String) -> AccentPalette {
        let normalized = normalizeHex(rawHex) ?? defaultAccentHex
        if let preset = presets.first(where: { $0.lightHex.caseInsensitiveCompare(normalized) == .orderedSame }) {
            let lRGB = rgb(from: preset.lightHex)!
            let dRGB = rgb(from: preset.darkHex)!
            return AccentPalette(
                selectedHex: preset.lightHex,
                lightHex: preset.lightHex,
                darkHex: preset.darkHex,
                softLightHex: blend(lRGB, onto: (1.0, 1.0, 1.0), alpha: 0.11),
                softDarkHex: blend(dRGB, onto: (0.078, 0.082, 0.090), alpha: 0.20)
            )
        }

        let base = rgb(from: normalized) ?? (0.122, 0.294, 0.263)
        let lRGB = adjustForContrast(rgb: base, isDarkSurface: false)
        let dRGB = adjustForContrast(rgb: base, isDarkSurface: true)
        return AccentPalette(
            selectedHex: normalized,
            lightHex: hexString(r: lRGB.r, g: lRGB.g, b: lRGB.b),
            darkHex: hexString(r: dRGB.r, g: dRGB.g, b: dRGB.b),
            softLightHex: blend(lRGB, onto: (1.0, 1.0, 1.0), alpha: 0.11),
            softDarkHex: blend(dRGB, onto: (0.078, 0.082, 0.090), alpha: 0.20)
        )
    }

    static func color(from hex: String) -> NSColor {
        guard let c = rgb(from: hex) else {
            return NSColor(srgbRed: 0.122, green: 0.294, blue: 0.263, alpha: 1)
        }
        return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
    }

    @MainActor
    static func apply(accentHex: String? = nil, appearance: ThemeAppearance? = nil, persist: Bool = true, postNotification: Bool = true) {
        var changed = false
        stateBox.lock.lock()
        if let accentHex {
            let next = derivePalette(from: accentHex)
            if next != stateBox.palette {
                stateBox.palette = next
                changed = true
            }
            if persist {
                UserDefaults.standard.set(next.selectedHex, forKey: accentHexKey)
            }
        }
        if let appearance {
            if appearance != stateBox.appearance {
                stateBox.appearance = appearance
                changed = true
            }
            if persist {
                UserDefaults.standard.set(appearance.rawValue, forKey: appearanceKey)
            }
        }
        let currentApp = stateBox.appearance
        stateBox.lock.unlock()

        if let app = NSApp {
            app.appearance = currentApp.nsAppearance
        }
        if changed && postNotification {
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    static func payloadDictionary() -> [String: Any] {
        let p = activePalette()
        return [
            "accentHex": p.selectedHex,
            "lightHex": p.lightHex,
            "darkHex": p.darkHex,
            "softLightHex": p.softLightHex,
            "softDarkHex": p.softDarkHex,
            "appearance": currentAppearance.rawValue,
            "presets": presets.map { preset in
                [
                    "id": preset.id,
                    "name": preset.name,
                    "lightHex": preset.lightHex,
                    "darkHex": preset.darkHex,
                ]
            },
        ]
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

    static let accent = NSColor(name: nil) { appearance in
        let p = activePalette()
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return color(from: isDark ? p.darkHex : p.lightHex)
    }

    static let accentSoft = NSColor(name: nil) { appearance in
        let p = activePalette()
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return color(from: isDark ? p.softDarkHex : p.softLightHex)
    }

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
