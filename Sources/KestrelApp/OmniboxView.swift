import AppKit

/// Minimal NSButton showing a pointing hand cursor on hover for clickable omnibox badges.
private final class SecurityIconButton: NSButton {
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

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

    nonisolated static func formattedZoomLabel(_ zoom: Double) -> String? {
        let clamped = BrowserStore.clampedZoom(zoom)
        guard abs(clamped - 1.0) >= 0.01 else { return nil }
        return "\(Int((clamped * 100.0).rounded()))%"
    }

    private let securityIcon = SecurityIconButton()
    let textField = NSTextField()
    private let zoomBtn = NSButton()
    private let keyBtn = NSButton()
    private let starBtn = NSButton()
    private let shieldBtn = NSButton()
    private let exportBtn = NSButton()
    private let progressLayer = CALayer()
    private var currentRawURL = ""
    private var currentZoomLabel: String?
    private var isEditing = false

    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onQueryChanged: ((String) -> Void)?
    var onMoveSelection: ((Int) -> Bool)?
    var onAcceptSelection: (() -> Bool)?
    var onEndEditing: (() -> Void)?
    var onSecurityIconClicked: ((NSView) -> Void)?
    var onZoomResetClicked: (() -> Void)?
    var onAutofillClicked: ((NSView) -> Void)?
    var onBookmarkClicked: ((NSView) -> Void)?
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

        securityIcon.isBordered = false
        securityIcon.imagePosition = .imageOnly
        securityIcon.imageScaling = .scaleProportionallyDown
        securityIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        securityIcon.contentTintColor = KestrelTheme.inkMuted
        securityIcon.toolTip = "Site information & security"
        securityIcon.target = self
        securityIcon.action = #selector(securityIconTapped)
        securityIcon.translatesAutoresizingMaskIntoConstraints = false
        securityIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        securityIcon.heightAnchor.constraint(equalToConstant: 22).isActive = true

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

        zoomBtn.bezelStyle = .recessed
        zoomBtn.isBordered = false
        zoomBtn.wantsLayer = true
        zoomBtn.layer?.cornerRadius = 5
        zoomBtn.layer?.borderWidth = 0.5
        zoomBtn.font = KestrelTheme.monoFont(size: 10.5, weight: .medium)
        zoomBtn.contentTintColor = KestrelTheme.inkMuted
        zoomBtn.toolTip = "Reset zoom to 100% (⌘0)"
        zoomBtn.target = self
        zoomBtn.action = #selector(zoomResetTapped)
        zoomBtn.setContentHuggingPriority(.required, for: .horizontal)
        zoomBtn.isHidden = true
        zoomBtn.translatesAutoresizingMaskIntoConstraints = false
        zoomBtn.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true

        keyBtn.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "Autofill saved login")
        keyBtn.isBordered = false
        keyBtn.contentTintColor = KestrelTheme.accent
        keyBtn.toolTip = "Autofill saved login from macOS Keychain"
        keyBtn.target = self
        keyBtn.action = #selector(autofillTapped)
        keyBtn.isHidden = true
        keyBtn.translatesAutoresizingMaskIntoConstraints = false
        keyBtn.widthAnchor.constraint(equalToConstant: 22).isActive = true
        keyBtn.heightAnchor.constraint(equalToConstant: 22).isActive = true

        starBtn.image = NSImage(systemSymbolName: "star", accessibilityDescription: "Bookmark page")
        starBtn.isBordered = false
        starBtn.contentTintColor = KestrelTheme.inkMuted
        starBtn.toolTip = "Bookmark this page (⌘⌥D)"
        starBtn.target = self
        starBtn.action = #selector(bookmarkTapped)
        starBtn.translatesAutoresizingMaskIntoConstraints = false
        starBtn.widthAnchor.constraint(equalToConstant: 22).isActive = true
        starBtn.heightAnchor.constraint(equalToConstant: 22).isActive = true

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

        let trailStack = NSStackView(views: [zoomBtn, keyBtn, starBtn, shieldBtn, exportBtn])
        trailStack.orientation = .horizontal
        trailStack.spacing = 6
        trailStack.alignment = .centerY
        trailStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(securityIcon)
        addSubview(textField)
        addSubview(trailStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),

            securityIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            securityIcon.centerYAnchor.constraint(equalTo: centerYAnchor),

            textField.leadingAnchor.constraint(equalTo: securityIcon.trailingAnchor, constant: 4),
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
        zoomBtn.contentTintColor = KestrelTheme.inkMuted
        zoomBtn.layer?.backgroundColor = KestrelTheme.ground.cgColor
        zoomBtn.layer?.borderColor = KestrelTheme.hairline.cgColor
        applyZoomButtonTitle(currentZoomLabel)
    }

    private func applyZoomButtonTitle(_ label: String?) {
        guard let label else {
            zoomBtn.attributedTitle = NSAttributedString(string: "")
            return
        }
        zoomBtn.attributedTitle = NSAttributedString(
            string: " \(label) ",
            attributes: [
                .font: KestrelTheme.monoFont(size: 10.5, weight: .medium),
                .foregroundColor: KestrelTheme.inkMuted
            ]
        )
    }

    func setZoomLevel(_ zoom: Double, isInternal: Bool) {
        guard !isInternal, let label = Self.formattedZoomLabel(zoom) else {
            currentZoomLabel = nil
            zoomBtn.isHidden = true
            applyZoomButtonTitle(nil)
            return
        }
        currentZoomLabel = label
        applyZoomButtonTitle(label)
        zoomBtn.setAccessibilityLabel("Zoom \(label), click to reset")
        zoomBtn.isHidden = false
    }

    func setURL(_ urlString: String, isInternal: Bool, isTLSError: Bool = false) {
        currentRawURL = urlString
        let lower = urlString.lowercased()
        if isInternal {
            securityIcon.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Internal page")
            securityIcon.contentTintColor = KestrelTheme.accent
            securityIcon.toolTip = "Internal Kestrel page"
        } else if isTLSError {
            securityIcon.image = NSImage(systemSymbolName: "exclamationmark.shield.fill", accessibilityDescription: "Certificate not trusted")
            securityIcon.contentTintColor = KestrelTheme.danger
            securityIcon.toolTip = "Certificate not trusted — click for details"
        } else if lower.hasPrefix("https://") {
            securityIcon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Secure HTTPS")
            securityIcon.contentTintColor = KestrelTheme.accent
            securityIcon.toolTip = "Connection is secure — click for site info"
        } else if lower.hasPrefix("http://") {
            securityIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Insecure HTTP")
            securityIcon.contentTintColor = KestrelTheme.warn
            securityIcon.toolTip = "Not secure (HTTP) — click for site info"
        } else {
            securityIcon.image = NSImage(systemSymbolName: "globe", accessibilityDescription: "Address")
            securityIcon.contentTintColor = KestrelTheme.inkMuted
            securityIcon.toolTip = "Site information"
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

    func setSavedLoginAvailable(_ available: Bool, origin: String?) {
        keyBtn.isHidden = !available
        keyBtn.isEnabled = available
        if available, let origin, !origin.isEmpty {
            keyBtn.toolTip = "Autofill saved login for \(origin)"
        }
    }

    var autofillAnchorView: NSView { keyBtn }

    func setBookmarked(_ bookmarked: Bool, isInternal: Bool) {
        starBtn.isHidden = isInternal
        starBtn.isEnabled = !isInternal
        guard !isInternal else { return }
        starBtn.image = NSImage(
            systemSymbolName: bookmarked ? "star.fill" : "star",
            accessibilityDescription: bookmarked ? "Edit bookmark" : "Bookmark page"
        )
        starBtn.contentTintColor = bookmarked ? KestrelTheme.accent : KestrelTheme.inkMuted
        starBtn.toolTip = bookmarked ? "Edit bookmark (⌘⌥D)" : "Bookmark this page (⌘⌥D)"
    }

    var bookmarkAnchorView: NSView { starBtn }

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

    func controlTextDidChange(_ obj: Notification) {
        onQueryChanged?(textField.stringValue)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        isEditing = false
        updateColors()
        applyFormattedURL(currentRawURL)
        onEndEditing?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            return onMoveSelection?(1) == true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            return onMoveSelection?(-1) == true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if onAcceptSelection?() == true {
                isEditing = false
                updateColors()
                return true
            }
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

    @objc private func securityIconTapped() { onSecurityIconClicked?(securityIcon) }
    @objc private func zoomResetTapped() { onZoomResetClicked?() }
    @objc private func autofillTapped() { onAutofillClicked?(keyBtn) }
    @objc private func bookmarkTapped() { onBookmarkClicked?(starBtn) }
    @objc private func shieldTapped() { onShieldClicked?() }
    @objc private func exportTapped() { onExportClicked?(exportBtn) }
}

/// Lightweight popover for editing or removing a bookmark directly from the omnibox star.
@MainActor
final class BookmarkPopoverController: NSViewController {
    private let popover = NSPopover()
    private let headingLabel = NSTextField(labelWithString: "Edit bookmark")
    private let titleField = NSTextField()
    private let folderCombo = NSComboBox()
    private var currentItemID: UUID?

    var onSave: ((UUID, String, String) -> Void)?
    var onDelete: ((UUID) -> Void)?

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 292, height: 158))
        container.wantsLayer = true
        container.layer?.backgroundColor = KestrelTheme.surface.cgColor

        headingLabel.font = KestrelTheme.uiFont(size: 13, weight: .semibold)
        headingLabel.textColor = KestrelTheme.ink

        let titleLabel = NSTextField(labelWithString: "Title")
        titleLabel.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        titleLabel.textColor = KestrelTheme.inkMuted

        titleField.font = KestrelTheme.uiFont(size: 12.5)
        titleField.placeholderString = "Bookmark title"
        titleField.focusRingType = .default

        let folderLabel = NSTextField(labelWithString: "Folder")
        folderLabel.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        folderLabel.textColor = KestrelTheme.inkMuted

        folderCombo.font = KestrelTheme.uiFont(size: 12.5)
        folderCombo.isEditable = true
        folderCombo.completes = true

        let deleteBtn = NSButton(title: "Delete", target: self, action: #selector(deleteTapped))
        deleteBtn.bezelStyle = .rounded
        deleteBtn.contentTintColor = KestrelTheme.danger

        let saveBtn = NSButton(title: "Save", target: self, action: #selector(saveTapped))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"

        let btnRow = NSStackView(views: [deleteBtn, NSView(), saveBtn])
        btnRow.orientation = .horizontal
        btnRow.alignment = .centerY

        let stack = NSStackView(views: [headingLabel, titleLabel, titleField, folderLabel, folderCombo, btnRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setCustomSpacing(10, after: folderCombo)

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            titleField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            folderCombo.widthAnchor.constraint(equalTo: stack.widthAnchor),
            btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        self.view = container
        popover.behavior = .transient
        popover.contentViewController = self
    }

    func show(item: BookmarkItem, folders: [String], isNewlyAdded: Bool, relativeTo anchor: NSView) {
        loadViewIfNeeded()
        currentItemID = item.id
        headingLabel.stringValue = isNewlyAdded ? "Bookmark added" : "Edit bookmark"
        titleField.stringValue = item.title
        folderCombo.removeAllItems()
        let allFolders = Array(Set(folders + ["Bookmarks", item.folder])).sorted()
        folderCombo.addItems(withObjectValues: allFolders)
        folderCombo.stringValue = item.folder
        view.layer?.backgroundColor = KestrelTheme.surface.cgColor
        headingLabel.textColor = KestrelTheme.ink
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        view.window?.makeFirstResponder(titleField)
        titleField.selectText(nil)
    }

    @objc private func saveTapped() {
        guard let id = currentItemID else { return }
        onSave?(id, titleField.stringValue, folderCombo.stringValue)
        popover.performClose(nil)
    }

    @objc private func deleteTapped() {
        guard let id = currentItemID else { return }
        onDelete?(id)
        popover.performClose(nil)
    }
}
