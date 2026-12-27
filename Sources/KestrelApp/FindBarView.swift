import AppKit

/// Non-blocking inline Find-in-Page bar anchored top-right inside the web viewport (⌘F).
/// Replaces blocking modal NSAlert.
@MainActor
final class FindBarView: NSView, NSSearchFieldDelegate {
    private let searchField = NSSearchField()
    private let statusLabel = NSTextField(labelWithString: "")
    private let caseBtn = NSButton(title: "Aa", target: nil, action: nil)
    private var caseSensitive = false

    var onQueryChanged: ((_ query: String, _ forward: Bool, _ caseSensitive: Bool) -> Void)?
    var onDismiss: (() -> Void)?

    nonisolated static func formatMatchStatus(found: Bool, current: Int, total: Int) -> String {
        guard found else { return "No match" }
        guard total > 0 else { return "Match" }
        if total > 999 {
            return "\(max(1, min(current, 999))) of 999+"
        }
        return "\(max(1, min(current, total))) of \(total)"
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func buildUI() {
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.14
        layer?.shadowRadius = 10
        layer?.shadowOffset = NSSize(width: 0, height: -2)
        updateColors()

        searchField.placeholderString = "Find in page…"
        searchField.font = KestrelTheme.uiFont(size: 12.5)
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.widthAnchor.constraint(equalToConstant: 196).isActive = true

        statusLabel.font = KestrelTheme.monoFont(size: 10.5)
        statusLabel.textColor = KestrelTheme.inkMuted
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        caseBtn.setButtonType(.toggle)
        caseBtn.bezelStyle = .recessed
        caseBtn.font = KestrelTheme.monoFont(size: 11, weight: .medium)
        caseBtn.toolTip = "Case sensitive"
        caseBtn.target = self
        caseBtn.action = #selector(toggleCase)

        let prevBtn = makeIconBtn("chevron.up", tip: "Previous match (⇧↩)", action: #selector(findPrev))
        let nextBtn = makeIconBtn("chevron.down", tip: "Next match (↩)", action: #selector(findNext))
        let closeBtn = makeIconBtn("xmark", tip: "Close find bar (Esc)", action: #selector(dismissTapped))

        let row = NSStackView(views: [searchField, statusLabel, caseBtn, prevBtn, nextBtn, closeBtn])
        row.orientation = .horizontal
        row.spacing = 4
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    private func makeIconBtn(_ symbol: String, tip: String, action: Selector) -> NSButton {
        let b = NSButton()
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.isBordered = false
        b.contentTintColor = KestrelTheme.inkMuted
        b.toolTip = tip
        b.target = self
        b.action = action
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    func refreshTheme() {
        updateColors()
    }

    private func updateColors() {
        layer?.backgroundColor = KestrelTheme.surface.cgColor
        layer?.borderColor = KestrelTheme.hairline.cgColor
        caseBtn.contentTintColor = caseSensitive ? KestrelTheme.accent : KestrelTheme.inkMuted
    }

    func focusInput() {
        window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    func updateStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    var currentQuery: String { searchField.stringValue }

    func controlTextDidChange(_ obj: Notification) {
        let q = searchField.stringValue
        statusLabel.stringValue = ""
        onQueryChanged?(q, true, caseSensitive)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onDismiss?()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            onQueryChanged?(searchField.stringValue, !shift, caseSensitive)
            return true
        }
        return false
    }

    @objc private func toggleCase() {
        caseSensitive = (caseBtn.state == .on)
        updateColors()
        if !searchField.stringValue.isEmpty {
            onQueryChanged?(searchField.stringValue, true, caseSensitive)
        }
    }

    @objc private func findPrev() {
        if !searchField.stringValue.isEmpty {
            onQueryChanged?(searchField.stringValue, false, caseSensitive)
        }
    }

    @objc private func findNext() {
        if !searchField.stringValue.isEmpty {
            onQueryChanged?(searchField.stringValue, true, caseSensitive)
        }
    }

    @objc private func dismissTapped() {
        onDismiss?()
    }
}
