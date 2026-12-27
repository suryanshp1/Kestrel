import AppKit

/// Fuzzy keyboard-first Command Palette (⌘K) with subsequence scoring, SF Symbol icons,
/// category badges, and direct URL/search fallback.
@MainActor
final class CommandPaletteController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct ActionItem {
        let title: String
        let subtitle: String
        let shortcut: String
        var category: String = "Command"
        var symbolName: String = "terminal"
        let run: () -> Void
    }

    private let allItems: [ActionItem]
    private var filtered: [ActionItem]
    private let searchField = NSTextField()
    private let tableView = NSTableView()
    var onOpenQuery: ((String) -> Void)?

    init(items: [ActionItem], onOpenQuery: ((String) -> Void)? = nil) {
        self.allItems = items
        self.filtered = items
        self.onOpenQuery = onOpenQuery

        let panel = EscapePanel(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 360),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = false
        panel.backgroundColor = KestrelTheme.surface
        panel.level = .floating
        super.init(window: panel)
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.close() }
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = KestrelTheme.surface.cgColor

        let glyph = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")!)
        glyph.contentTintColor = KestrelTheme.inkMuted
        glyph.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "Jump to tab, Space, command, or type URL…"
        searchField.font = KestrelTheme.uiFont(size: 16, weight: .regular)
        searchField.textColor = KestrelTheme.ink
        searchField.isBordered = false
        searchField.isEditable = true
        searchField.isSelectable = true
        searchField.focusRingType = .none
        searchField.drawsBackground = false
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("cmd"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = 44
        tableView.dataSource = self
        tableView.delegate = self
        tableView.action = #selector(executeSelected)
        tableView.doubleAction = #selector(executeSelected)
        tableView.target = self

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(glyph)
        content.addSubview(searchField)
        content.addSubview(rule)
        content.addSubview(scroll)

        NSLayoutConstraint.activate([
            glyph.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            glyph.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            glyph.widthAnchor.constraint(equalToConstant: 18),
            glyph.heightAnchor.constraint(equalToConstant: 18),

            searchField.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            searchField.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            searchField.heightAnchor.constraint(equalToConstant: 30),

            rule.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            rule.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])
    }

    func showCentered(over parent: NSWindow?) {
        window?.contentView?.layer?.backgroundColor = KestrelTheme.surface.cgColor
        window?.backgroundColor = KestrelTheme.surface
        if let parent {
            let pf = parent.frame
            window?.setFrameOrigin(NSPoint(x: pf.midX - 290, y: pf.midY - 140))
        } else {
            window?.center()
        }
        filtered = allItems
        searchField.stringValue = ""
        tableView.reloadData()
        if !filtered.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(searchField)
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    func controlTextDidChange(_ obj: Notification) {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            filtered = allItems
        } else {
            var ranked: [(Int, ActionItem)] = []
            for item in allItems {
                let ts = FuzzyMatcher.score(query: q, target: item.title) ?? -1000
                let ss = FuzzyMatcher.score(query: q, target: item.subtitle) ?? -1000
                let best = max(ts * 2, ss)
                if best > -1000 {
                    ranked.append((best, item))
                }
            }
            ranked.sort { $0.0 > $1.0 }
            filtered = ranked.map(\.1)
            if let onOpenQuery {
                let looksLikeURL = q.contains(".") && !q.contains(" ")
                filtered.append(ActionItem(
                    title: looksLikeURL ? "Open \(q)" : "Search for \"\(q)\"",
                    subtitle: looksLikeURL ? "Navigate in new tab" : "Search with privacy-first default",
                    shortcut: "↩",
                    category: "Web",
                    symbolName: looksLikeURL ? "globe" : "magnifyingglass",
                    run: { onOpenQuery(q) }
                ))
            }
        }
        tableView.reloadData()
        if !filtered.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) { executeSelected(); return true }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            let next = min(filtered.count - 1, tableView.selectedRow + 1)
            if next >= 0 {
                tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                tableView.scrollRowToVisible(next)
            }
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            let prev = max(0, tableView.selectedRow - 1)
            if !filtered.isEmpty {
                tableView.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
                tableView.scrollRowToVisible(prev)
            }
            return true
        }
        return false
    }

    @objc private func executeSelected() {
        let row = tableView.selectedRow
        guard row >= 0 && row < filtered.count else { return }
        let action = filtered[row].run
        close()
        action()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = filtered[row]
        let cell = NSView()

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: item.symbolName, accessibilityDescription: item.category)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
        icon.contentTintColor = KestrelTheme.accent

        let title = NSTextField(labelWithString: item.title)
        title.font = KestrelTheme.uiFont(size: 13.5, weight: .medium)
        title.textColor = KestrelTheme.ink
        title.lineBreakMode = .byTruncatingTail

        let sub = NSTextField(labelWithString: "\(item.category) · \(item.subtitle)")
        sub.font = KestrelTheme.uiFont(size: 11.2)
        sub.textColor = KestrelTheme.inkMuted
        sub.lineBreakMode = .byTruncatingTail

        let key = NSTextField(labelWithString: item.shortcut)
        key.font = KestrelTheme.monoFont(size: 11)
        key.textColor = KestrelTheme.inkMuted

        [icon, title, sub, key].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview($0)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),

            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
            title.trailingAnchor.constraint(lessThanOrEqualTo: key.leadingAnchor, constant: -8),
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),

            sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: key.leadingAnchor, constant: -8),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),

            key.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            key.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

private final class EscapePanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?(); return }
        super.keyDown(with: event)
    }
}
