import AppKit

struct OmniboxSuggestion: Identifiable, Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case tab
        case bookmark
        case history
        case search

        var badgeTitle: String {
            switch self {
            case .tab: return "Switch to tab"
            case .bookmark: return "Bookmark"
            case .history: return "History"
            case .search: return "Search"
            }
        }

        var symbolName: String {
            switch self {
            case .tab: return "macwindow"
            case .bookmark: return "star.fill"
            case .history: return "clock"
            case .search: return "magnifyingglass"
            }
        }
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String
    let url: String
    let targetTabID: UUID?
    let host: String?
}

enum OmniboxSuggestionRanker {
    nonisolated static func defaultSearchURL(
        for query: String,
        searchEngine: SearchEngineConfig = SearchEngineConfig()
    ) -> String {
        searchEngine.searchURL(for: query)
    }

    nonisolated private static func dedupKey(_ raw: String) -> String {
        var s = BookmarksStore.normalizeURL(raw).lowercased()
        if s.hasSuffix("/"), let comps = URLComponents(string: s), comps.query == nil, comps.fragment == nil, !comps.path.isEmpty {
            s.removeLast()
        }
        return s
    }

    nonisolated static func build(
        query rawQuery: String,
        tabs: [BrowserTabModel],
        activeTabID: UUID?,
        bookmarks: [BookmarkItem],
        history: [HistoryEntry],
        maxTotal: Int = 8,
        now: Date = Date(),
        searchEngine: SearchEngineConfig = SearchEngineConfig()
    ) -> [OmniboxSuggestion] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, maxTotal > 0 else { return [] }
        let q = query.lowercased()
        let isExplicitScheme = q.hasPrefix("http://") || q.hasPrefix("https://") || q.hasPrefix("kestrel://")
        let reserveSearchSlot = !isExplicitScheme
        let contentCap = max(0, reserveSearchSlot ? maxTotal - 1 : maxTotal)

        var seenURLs = Set<String>()
        var results: [OmniboxSuggestion] = []
        results.reserveCapacity(maxTotal)

        // 1. Open Tabs (excluding active tab and generic Start pages unless query matches)
        var tabCount = 0
        for tab in tabs where tab.id != activeTabID && tabCount < 3 && results.count < contentCap {
            if tab.urlString.hasPrefix("kestrel://") && !q.contains("kestrel") && !tab.title.lowercased().contains(q) {
                continue
            }
            let titleMatch = tab.title.lowercased().contains(q)
            let urlMatch = tab.urlString.lowercased().contains(q)
            guard titleMatch || urlMatch else { continue }
            let key = dedupKey(tab.urlString)
            guard seenURLs.insert(key).inserted else { continue }
            let normalized = BookmarksStore.normalizeURL(tab.urlString)
            results.append(OmniboxSuggestion(
                id: "tab:\(tab.id.uuidString)",
                kind: .tab,
                title: tab.title.isEmpty ? normalized : tab.title,
                subtitle: normalized,
                url: normalized,
                targetTabID: tab.id,
                host: URL(string: normalized)?.host
            ))
            tabCount += 1
        }

        // 2. Bookmarks
        var bmCount = 0
        for bm in bookmarks where bmCount < 3 && results.count < contentCap {
            let match = bm.title.lowercased().contains(q)
                || bm.url.lowercased().contains(q)
                || bm.folder.lowercased().contains(q)
            guard match else { continue }
            let key = dedupKey(bm.url)
            guard seenURLs.insert(key).inserted else { continue }
            let normalized = BookmarksStore.normalizeURL(bm.url)
            results.append(OmniboxSuggestion(
                id: "bookmark:\(bm.id.uuidString)",
                kind: .bookmark,
                title: bm.title.isEmpty ? normalized : bm.title,
                subtitle: bm.folder.isEmpty ? normalized : "\(bm.folder) · \(normalized)",
                url: normalized,
                targetTabID: nil,
                host: URL(string: normalized)?.host
            ))
            bmCount += 1
        }

        // 3. History (frecency-ranked via Schwartzian transform — compute score once per entry)
        if results.count < contentCap {
            let matchedHistory = history
                .compactMap { entry -> (entry: HistoryEntry, score: Double)? in
                    guard entry.title.lowercased().contains(q) || entry.url.lowercased().contains(q) else {
                        return nil
                    }
                    return (entry, HistoryStore.frecencyScore(entry: entry, now: now))
                }
                .sorted { a, b in
                    if a.score != b.score { return a.score > b.score }
                    return a.entry.lastVisitedAt > b.entry.lastVisitedAt
                }
            for item in matchedHistory where results.count < contentCap {
                let entry = item.entry
                let key = dedupKey(entry.url)
                guard seenURLs.insert(key).inserted else { continue }
                let normalized = BookmarksStore.normalizeURL(entry.url)
                results.append(OmniboxSuggestion(
                    id: "history:\(entry.id.uuidString)",
                    kind: .history,
                    title: entry.title.isEmpty ? normalized : entry.title,
                    subtitle: normalized,
                    url: normalized,
                    targetTabID: nil,
                    host: URL(string: normalized)?.host
                ))
            }
        }

        // 4. Default Search Query
        if reserveSearchSlot {
            let searchURL = defaultSearchURL(for: query, searchEngine: searchEngine)
            results.append(OmniboxSuggestion(
                id: "search:\(q)",
                kind: .search,
                title: query,
                subtitle: "Search \(searchEngine.activeDisplayName)",
                url: searchURL,
                targetTabID: nil,
                host: nil
            ))
        }

        return Array(results.prefix(maxTotal))
    }
}

/// Borderless non-activating dropdown anchored beneath `OmniboxView`.
@MainActor
final class OmniboxSuggestionsController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let panel: NSPanel
    private let container = NSView()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private weak var parentWindow: NSWindow?

    private(set) var suggestions: [OmniboxSuggestion] = []
    private(set) var selectedIndex: Int = -1
    var isVisible: Bool { panel.isVisible }
    var onAccept: ((OmniboxSuggestion) -> Void)?
    var faviconProvider: ((String) -> NSImage?)?

    private let rowHeight: CGFloat = 40
    private let maxVisibleRows = 8

    override init() {
        self.panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        super.init()
        configurePanel()
    }

    private func configurePanel() {
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = false

        container.wantsLayer = true
        container.layer?.cornerRadius = 8
        container.layer?.borderWidth = 1
        container.layer?.masksToBounds = true

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("suggestion"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.backgroundColor = .clear
        tableView.focusRingType = .none
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(scrollView)
        panel.contentView = container

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        refreshTheme()
    }

    func refreshTheme() {
        container.layer?.backgroundColor = KestrelTheme.surface.cgColor
        container.layer?.borderColor = KestrelTheme.hairline.cgColor
        tableView.reloadData()
    }

    func update(suggestions next: [OmniboxSuggestion], anchorView: NSView) {
        self.suggestions = next
        guard !next.isEmpty, let win = anchorView.window else {
            dismiss()
            return
        }
        selectedIndex = -1
        tableView.reloadData()
        tableView.deselectAll(nil)

        let visibleRows = min(next.count, maxVisibleRows)
        let panelHeight = CGFloat(visibleRows) * rowHeight + 8
        let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let rectOnScreen = win.convertToScreen(rectInWindow)
        let panelFrame = NSRect(
            x: rectOnScreen.minX,
            y: rectOnScreen.minY - panelHeight - 4,
            width: max(320, rectOnScreen.width),
            height: panelHeight
        )
        panel.setFrame(panelFrame, display: true)
        container.layer?.backgroundColor = KestrelTheme.surface.cgColor
        container.layer?.borderColor = KestrelTheme.hairline.cgColor

        if parentWindow !== win {
            if let prev = parentWindow { prev.removeChildWindow(panel) }
            parentWindow = win
        }
        if panel.parent !== win {
            win.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    @discardableResult
    func moveSelection(_ delta: Int) -> Bool {
        guard !suggestions.isEmpty, isVisible else { return false }
        let count = suggestions.count
        let next: Int
        if selectedIndex < 0 {
            next = delta >= 0 ? 0 : count - 1
        } else {
            let candidate = selectedIndex + delta
            if candidate < 0 || candidate >= count {
                next = -1
            } else {
                next = candidate
            }
        }
        selectedIndex = next
        if next >= 0 {
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
        } else {
            tableView.deselectAll(nil)
        }
        return true
    }

    func acceptSelection() -> OmniboxSuggestion? {
        guard isVisible, selectedIndex >= 0, selectedIndex < suggestions.count else { return nil }
        let item = suggestions[selectedIndex]
        dismiss()
        return item
    }

    func dismiss() {
        selectedIndex = -1
        suggestions = []
        if panel.isVisible {
            panel.orderOut(nil)
        }
        if let parent = panel.parent {
            parent.removeChildWindow(panel)
        }
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < suggestions.count else { return }
        let item = suggestions[row]
        dismiss()
        onAccept?(item)
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        suggestions.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < suggestions.count else { return nil }
        let item = suggestions[row]
        let cellID = NSUserInterfaceItemIdentifier("OmniboxSuggestionCell")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: self) as? OmniboxSuggestionRowView)
            ?? OmniboxSuggestionRowView(identifier: cellID)

        let favicon: NSImage? = {
            guard item.kind != .search, let host = item.host, !host.isEmpty else { return nil }
            return faviconProvider?(host)
        }()
        cell.configure(with: item, favicon: favicon)
        return cell
    }
}

@MainActor
private final class OmniboxSuggestionRowView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 16).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 16).isActive = true

        titleLabel.font = KestrelTheme.uiFont(size: 12.5, weight: .medium)
        titleLabel.textColor = KestrelTheme.ink
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = KestrelTheme.uiFont(size: 11)
        subtitleLabel.textColor = KestrelTheme.inkMuted
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        badgeLabel.font = KestrelTheme.uiFont(size: 10.5, weight: .medium)
        badgeLabel.textColor = KestrelTheme.inkMuted
        badgeLabel.alignment = .right
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textStack)
        addSubview(badgeLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func configure(with item: OmniboxSuggestion, favicon: NSImage?) {
        if let favicon {
            iconView.image = favicon
            iconView.contentTintColor = nil
        } else {
            let sym = NSImage(systemSymbolName: item.kind.symbolName, accessibilityDescription: item.kind.badgeTitle)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
            iconView.image = sym
            iconView.contentTintColor = (item.kind == .bookmark || item.kind == .tab) ? KestrelTheme.accent : KestrelTheme.inkMuted
        }
        titleLabel.stringValue = item.title
        titleLabel.textColor = KestrelTheme.ink
        subtitleLabel.stringValue = item.subtitle
        subtitleLabel.textColor = KestrelTheme.inkMuted
        badgeLabel.stringValue = item.kind.badgeTitle
        badgeLabel.textColor = (item.kind == .tab) ? KestrelTheme.accent : KestrelTheme.inkMuted
    }
}
