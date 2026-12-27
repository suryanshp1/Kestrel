import AppKit

/// Precision Omnibox combining protocol/security glyph, host-vs-path visual hierarchy,
/// inline loading progress hairline, Shield toggle pill, and Export/Capture trigger.
@MainActor
final class OmniboxView: NSView, NSTextFieldDelegate {
    struct URLParts: Equatable, Sendable {
        let scheme: String
        let host: String
        let rest: String
    }

    nonisolated static func splitURLParts(_ raw: String) -> URLParts {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://") else {
            return URLParts(scheme: "", host: trimmed, rest: "")
        }
        let scheme = String(trimmed[..<schemeEnd.upperBound])
        let afterScheme = trimmed[schemeEnd.upperBound...]
        if let slashIdx = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            let host = String(afterScheme[..<slashIdx])
            let rest = String(afterScheme[slashIdx...])
            return URLParts(scheme: scheme, host: host, rest: rest)
        }
        return URLParts(scheme: scheme, host: String(afterScheme), rest: "")
    }

    private let securityIcon = NSImageView()
    let textField = NSTextField()
    private let shieldBtn = NSButton()
    private let exportBtn = NSButton()
    private let progressLayer = CALayer()
    private var currentRawURL = ""
    private var isEditing = false

    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onShieldClicked: (() -> Void)?
    var onExportClicked: ((NSView) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let w = progressLayer.bounds.width
        progressLayer.frame = CGRect(x: 0, y: 0, width: w, height: 2)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        applyFormattedURL(currentRawURL)
    }

    private func buildUI() {
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        layer?.masksToBounds = true

        progressLayer.backgroundColor = KestrelTheme.accent.cgColor
        progressLayer.opacity = 0
        progressLayer.frame = CGRect(x: 0, y: 0, width: 0, height: 2)
        layer?.addSublayer(progressLayer)

        securityIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        securityIcon.contentTintColor = KestrelTheme.inkMuted
        securityIcon.translatesAutoresizingMaskIntoConstraints = false
        securityIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        securityIcon.heightAnchor.constraint(equalToConstant: 14).isActive = true

        textField.placeholderString = "Search or enter website"
        textField.font = KestrelTheme.uiFont(size: 13)
        textField.textColor = KestrelTheme.ink
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.isEditable = true
        textField.isSelectable = true
        textField.lineBreakMode = .byTruncatingMiddle
        textField.delegate = self
        textField.translatesAutoresizingMaskIntoConstraints = false

        shieldBtn.image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Shield status")
        shieldBtn.imagePosition = .imageLeading
        shieldBtn.title = "0"
        shieldBtn.bezelStyle = .recessed
        shieldBtn.isBordered = false
        shieldBtn.font = KestrelTheme.monoFont(size: 10.5, weight: .medium)
        shieldBtn.contentTintColor = KestrelTheme.accent
        shieldBtn.toolTip = "Ad & tracker blocking for this site"
        shieldBtn.target = self
        shieldBtn.action = #selector(shieldTapped)
        shieldBtn.setContentHuggingPriority(.required, for: .horizontal)
        shieldBtn.translatesAutoresizingMaskIntoConstraints = false
        shieldBtn.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        shieldBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true

        exportBtn.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Export page")
        exportBtn.isBordered = false
        exportBtn.contentTintColor = KestrelTheme.inkMuted
        exportBtn.toolTip = "Share or export page"
        exportBtn.target = self
        exportBtn.action = #selector(exportTapped)
        exportBtn.translatesAutoresizingMaskIntoConstraints = false
        exportBtn.widthAnchor.constraint(equalToConstant: 22).isActive = true
        exportBtn.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let trailStack = NSStackView(views: [shieldBtn, exportBtn])
        trailStack.orientation = .horizontal
        trailStack.spacing = 6
        trailStack.alignment = .centerY
        trailStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(securityIcon)
        addSubview(textField)
        addSubview(trailStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),

            securityIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            securityIcon.centerYAnchor.constraint(equalTo: centerYAnchor),

            textField.leadingAnchor.constraint(equalTo: securityIcon.trailingAnchor, constant: 7),
            textField.trailingAnchor.constraint(equalTo: trailStack.leadingAnchor, constant: -8),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),

            trailStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            trailStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateColors()
    }

    private func updateColors() {
        layer?.backgroundColor = KestrelTheme.surface.cgColor
        layer?.borderColor = (isEditing ? KestrelTheme.accent : KestrelTheme.hairline).cgColor
        progressLayer.backgroundColor = KestrelTheme.accent.cgColor
    }

    func setURL(_ urlString: String, isInternal: Bool) {
        currentRawURL = urlString
        let lower = urlString.lowercased()
        if isInternal {
            securityIcon.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Internal page")
            securityIcon.contentTintColor = KestrelTheme.accent
        } else if lower.hasPrefix("https://") {
            securityIcon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Secure HTTPS")
            securityIcon.contentTintColor = KestrelTheme.accent
        } else if lower.hasPrefix("http://") {
            securityIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Insecure HTTP")
            securityIcon.contentTintColor = KestrelTheme.warn
        } else {
            securityIcon.image = NSImage(systemSymbolName: "globe", accessibilityDescription: "Address")
            securityIcon.contentTintColor = KestrelTheme.inkMuted
        }
        guard !isEditing else { return }
        applyFormattedURL(urlString)
    }

    private func applyFormattedURL(_ urlString: String) {
        let parts = Self.splitURLParts(urlString)
        let attr = NSMutableAttributedString()
        let baseFont = KestrelTheme.uiFont(size: 13)
        let hostFont = KestrelTheme.uiFont(size: 13, weight: .medium)
        if !parts.scheme.isEmpty {
            attr.append(NSAttributedString(string: parts.scheme, attributes: [.font: baseFont, .foregroundColor: KestrelTheme.inkMuted]))
        }
        attr.append(NSAttributedString(string: parts.host, attributes: [.font: hostFont, .foregroundColor: KestrelTheme.ink]))
        if !parts.rest.isEmpty {
            attr.append(NSAttributedString(string: parts.rest, attributes: [.font: baseFont, .foregroundColor: KestrelTheme.inkMuted]))
        }
        textField.attributedStringValue = attr
    }

    func setShieldState(enabled: Bool, blockedCount: UInt64, isInternal: Bool) {
        shieldBtn.isEnabled = !isInternal
        shieldBtn.isHidden = isInternal
        exportBtn.isHidden = isInternal
        if isInternal {
            shieldBtn.title = ""
            shieldBtn.image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Shield active")
            shieldBtn.contentTintColor = KestrelTheme.inkMuted
        } else if enabled {
            shieldBtn.title = blockedCount > 0 ? " \(blockedCount)" : ""
            shieldBtn.image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Shield on")
            shieldBtn.contentTintColor = KestrelTheme.accent
        } else {
            shieldBtn.title = " off"
            shieldBtn.image = NSImage(systemSymbolName: "shield.slash", accessibilityDescription: "Shield paused")
            shieldBtn.contentTintColor = KestrelTheme.warn
        }
    }

    func setProgress(_ progress: Double) {
        let clamped = max(0, min(1, progress))
        let targetWidth = bounds.width * CGFloat(clamped)
        CATransaction.begin()
        CATransaction.setAnimationDuration(clamped >= 1.0 ? 0.18 : 0.12)
        progressLayer.frame = CGRect(x: 0, y: 0, width: targetWidth, height: 2)
        progressLayer.opacity = (clamped > 0.01 && clamped < 0.995) ? 1.0 : 0.0
        CATransaction.commit()
    }

    func focusAndSelectAll() {
        isEditing = true
        updateColors()
        textField.stringValue = currentRawURL
        window?.makeFirstResponder(textField)
        textField.selectText(nil)
    }

    var isFocused: Bool {
        guard let tv = window?.firstResponder as? NSTextView else { return false }
        return tv.delegate as AnyObject? === textField
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        isEditing = true
        updateColors()
        textField.stringValue = currentRawURL
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        isEditing = false
        updateColors()
        applyFormattedURL(currentRawURL)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let val = textField.stringValue
            isEditing = false
            updateColors()
            onSubmit?(val)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            isEditing = false
            updateColors()
            applyFormattedURL(currentRawURL)
            onCancel?()
            return true
        }
        return false
    }

    @objc private func shieldTapped() { onShieldClicked?() }
    @objc private func exportTapped() { onExportClicked?(exportBtn) }
}
