import AppKit

/// Lightweight, lazily instantiated native AppKit DevTools panel.
/// Zero cost when closed; runs DOM inspection inside isolated `kestrel-devtools` content world.
@MainActor
final class DevToolsView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let resizeHandle = DevToolsResizeHandleView()
    private let topRule = NSBox()
    private let headerBar = NSView()
    private let pickerBtn = NSButton()
    private let tabControl = NSSegmentedControl(
        labels: DevToolsTab.allCases.map(\.title),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let refreshBtn = NSButton()
    private let closeBtn = NSButton()
    private let contentHost = NSView()

    // Elements pane
    private let elementsPane = NSView()
    private let breadcrumbLabel = NSTextField(labelWithString: "Click picker or right-click → Inspect Element")
    private let treeTable = NSTableView()
    private let boxModel = BoxModelView()
    private let metaLabel = NSTextField(wrappingLabelWithString: "")
    private let styleSearch = NSSearchField()
    private let allStylesToggle = NSButton(checkboxWithTitle: "All", target: nil, action: nil)
    private let stylesTextView = NSTextView()
    private var currentElement: DevToolsInspectedElement?

    // Console pane
    private let consolePane = NSView()
    private let consoleFilter = NSSegmentedControl(labels: ["All", "Errors", "Warnings", "Logs"], trackingMode: .selectOne, target: nil, action: nil)
    private let consoleSearch = NSSearchField()
    private let consoleStatusLabel = NSTextField(labelWithString: "")
    private let consoleTable = NSTableView()
    private let replInput = NSTextField()
    private var replEntries: [ConsoleDisplayRow] = []
    private var filteredConsole: [ConsoleDisplayRow] = []
    private var replHistory: [String] = []
    private var replHistoryIndex: Int?
    private var cachedStoreConsole: [ConsoleLogEntry] = []

    // Network pane
    private let networkPane = NSView()
    private let networkFilter = NSSegmentedControl(labels: DevToolsNetworkFilter.allCases.map(\.label), trackingMode: .selectOne, target: nil, action: nil)
    private let networkSummary = NSTextField(labelWithString: "0 requests")
    private let networkTable = NSTableView()
    private var allNetworkEntries: [DevToolsResourceEntry] = []
    private var filteredNetwork: [DevToolsResourceEntry] = []
    private var maxNetworkDurationMs: Double = 1

    // Page & Storage pane
    private let pagePane = NSView()
    private let pageSectionControl = NSSegmentedControl(
        labels: DevToolsPageSection.allCases.map(\.title),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let revealSecretsToggle = NSButton(checkboxWithTitle: "Show values", target: nil, action: nil)
    private let pageScroll = NSScrollView()
    private let pageTextView = NSTextView()
    private let headersScroll = NSScrollView()
    private let headersTable = NSTableView()
    private let cookiesScroll = NSScrollView()
    private let cookiesTable = NSTableView()
    private let viewSourceBtn = NSButton(title: "View Source", target: nil, action: nil)
    private var lastPageSnapshot: DevToolsPageSnapshot?
    private var lastResponseHeaders: DevToolsResponseHeaders?
    private var lastCookies: [DevToolsCookieEntry] = []
    private var lastWebMCPTools: [WebMCPTool] = []
    private var lastShieldDisabled = false
    private var lastBlockedCount: UInt64 = 0
    private var isLockdown = false

    private(set) var activeTab: DevToolsTab = .elements
    private(set) var isPicking = false

    // Callbacks wired by MainWindowController
    var onClose: (() -> Void)?
    var onResizeDelta: ((CGFloat) -> Void)?
    var onTabChanged: ((DevToolsTab) -> Void)?
    var onTogglePicker: (() -> Void)?
    var onSelectNodeID: ((Int, Bool) -> Void)?
    var onScrollNodeIntoView: ((Int) -> Void)?
    var onHideNode: ((Int) -> Void)?
    var onEvalConsole: ((String) -> Void)?
    var onClearConsole: (() -> Void)?
    var onRefreshNetwork: (() -> Void)?
    var onRefreshPage: (() -> Void)?
    var onDeleteCookie: ((DevToolsCookieEntry) -> Void)?
    var onViewSource: (() -> Void)?
    var onCopyText: ((String) -> Void)?

    var wantsAllComputedStyles: Bool { allStylesToggle.state == .on }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildUI()
        selectTab(.elements)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = KestrelTheme.ground.cgColor
        headerBar.layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        stylesTextView.backgroundColor = KestrelTheme.surface
        stylesTextView.textColor = KestrelTheme.ink
        pageTextView.backgroundColor = KestrelTheme.surface
        pageTextView.textColor = KestrelTheme.ink
    }

    private func buildUI() {
        wantsLayer = true
        layer?.backgroundColor = KestrelTheme.ground.cgColor

        topRule.boxType = .separator
        topRule.translatesAutoresizingMaskIntoConstraints = false

        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        resizeHandle.onDragDelta = { [weak self] dy in self?.onResizeDelta?(dy) }

        headerBar.wantsLayer = true
        headerBar.layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        headerBar.translatesAutoresizingMaskIntoConstraints = false

        pickerBtn.image = NSImage(systemSymbolName: "scope", accessibilityDescription: "Pick element")
        pickerBtn.isBordered = false
        pickerBtn.contentTintColor = KestrelTheme.inkMuted
        pickerBtn.toolTip = "Pick element on page (⌘⌥C)"
        pickerBtn.target = self
        pickerBtn.action = #selector(pickerTapped)
        pickerBtn.translatesAutoresizingMaskIntoConstraints = false
        pickerBtn.widthAnchor.constraint(equalToConstant: 26).isActive = true
        pickerBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

        tabControl.controlSize = .small
        tabControl.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        tabControl.selectedSegment = 0
        tabControl.target = self
        tabControl.action = #selector(tabSegmentChanged)
        tabControl.translatesAutoresizingMaskIntoConstraints = false

        refreshBtn.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")
        refreshBtn.isBordered = false
        refreshBtn.contentTintColor = KestrelTheme.inkMuted
        refreshBtn.toolTip = "Refresh active panel"
        refreshBtn.target = self
        refreshBtn.action = #selector(refreshTapped)
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false
        refreshBtn.widthAnchor.constraint(equalToConstant: 24).isActive = true
        refreshBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close DevTools")
        closeBtn.isBordered = false
        closeBtn.contentTintColor = KestrelTheme.inkMuted
        closeBtn.toolTip = "Close DevTools (⌘⌥I)"
        closeBtn.target = self
        closeBtn.action = #selector(closeTapped)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.widthAnchor.constraint(equalToConstant: 24).isActive = true
        closeBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let leftGroup = NSStackView(views: [pickerBtn, tabControl])
        leftGroup.spacing = 8
        leftGroup.alignment = .centerY
        leftGroup.translatesAutoresizingMaskIntoConstraints = false

        let rightGroup = NSStackView(views: [refreshBtn, closeBtn])
        rightGroup.spacing = 6
        rightGroup.alignment = .centerY
        rightGroup.translatesAutoresizingMaskIntoConstraints = false

        headerBar.addSubview(leftGroup)
        headerBar.addSubview(rightGroup)

        let headerRule = NSBox()
        headerRule.boxType = .separator
        headerRule.translatesAutoresizingMaskIntoConstraints = false

        contentHost.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topRule)
        addSubview(headerBar)
        addSubview(headerRule)
        addSubview(contentHost)
        addSubview(resizeHandle)

        NSLayoutConstraint.activate([
            topRule.topAnchor.constraint(equalTo: topAnchor),
            topRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            topRule.heightAnchor.constraint(equalToConstant: 1),

            resizeHandle.topAnchor.constraint(equalTo: topAnchor, constant: -2),
            resizeHandle.leadingAnchor.constraint(equalTo: leadingAnchor),
            resizeHandle.trailingAnchor.constraint(equalTo: trailingAnchor),
            resizeHandle.heightAnchor.constraint(equalToConstant: 7),

            headerBar.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 32),

            leftGroup.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 10),
            leftGroup.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            rightGroup.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -10),
            rightGroup.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            headerRule.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1),

            contentHost.topAnchor.constraint(equalTo: headerRule.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        buildElementsPane()
        buildConsolePane()
        buildNetworkPane()
        buildPagePane()

        for pane in [elementsPane, consolePane, networkPane, pagePane] {
            pane.translatesAutoresizingMaskIntoConstraints = false
            contentHost.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: contentHost.topAnchor),
                pane.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
                pane.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            ])
        }
    }

    private func buildElementsPane() {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        breadcrumbLabel.font = KestrelTheme.monoFont(size: 10.5)
        breadcrumbLabel.textColor = KestrelTheme.inkMuted
        breadcrumbLabel.lineBreakMode = .byTruncatingHead
        breadcrumbLabel.translatesAutoresizingMaskIntoConstraints = false

        let copySelBtn = makeCompactButton("Copy Selector", action: #selector(copySelectorTapped))
        let copyHTMLBtn = makeCompactButton("Copy HTML", action: #selector(copyHTMLTapped))
        let scrollBtn = makeCompactButton("Scroll", action: #selector(scrollNodeTapped))
        let hideBtn = makeCompactButton("Hide", action: #selector(hideNodeTapped))
        let btnRow = NSStackView(views: [copySelBtn, copyHTMLBtn, scrollBtn, hideBtn])
        btnRow.spacing = 4
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(breadcrumbLabel)
        bar.addSubview(btnRow)

        let barRule = NSBox()
        barRule.boxType = .separator
        barRule.translatesAutoresizingMaskIntoConstraints = false

        let treeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tree"))
        treeCol.resizingMask = .autoresizingMask
        treeTable.addTableColumn(treeCol)
        treeTable.headerView = nil
        treeTable.backgroundColor = .clear
        treeTable.rowHeight = 22
        treeTable.dataSource = self
        treeTable.delegate = self
        treeTable.target = self
        treeTable.action = #selector(treeRowClicked)

        let treeScroll = NSScrollView()
        treeScroll.documentView = treeTable
        treeScroll.hasVerticalScroller = true
        treeScroll.drawsBackground = false
        treeScroll.translatesAutoresizingMaskIntoConstraints = false

        let midRule = NSBox()
        midRule.boxType = .separator
        midRule.translatesAutoresizingMaskIntoConstraints = false

        let inspector = NSView()
        inspector.translatesAutoresizingMaskIntoConstraints = false

        boxModel.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = KestrelTheme.monoFont(size: 10.2)
        metaLabel.textColor = KestrelTheme.inkMuted
        metaLabel.maximumNumberOfLines = 3
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        styleSearch.placeholderString = "Filter styles…"
        styleSearch.controlSize = .small
        styleSearch.font = KestrelTheme.monoFont(size: 10.5)
        styleSearch.delegate = self
        styleSearch.translatesAutoresizingMaskIntoConstraints = false

        allStylesToggle.controlSize = .small
        allStylesToggle.font = KestrelTheme.uiFont(size: 10.5)
        allStylesToggle.target = self
        allStylesToggle.action = #selector(allStylesToggled)
        allStylesToggle.translatesAutoresizingMaskIntoConstraints = false

        let filterRow = NSStackView(views: [styleSearch, allStylesToggle])
        filterRow.spacing = 6
        filterRow.alignment = .centerY
        filterRow.translatesAutoresizingMaskIntoConstraints = false

        configureReadOnlyTextView(stylesTextView)
        let styleScroll = NSScrollView()
        styleScroll.documentView = stylesTextView
        styleScroll.hasVerticalScroller = true
        styleScroll.borderType = .lineBorder
        styleScroll.translatesAutoresizingMaskIntoConstraints = false

        inspector.addSubview(boxModel)
        inspector.addSubview(metaLabel)
        inspector.addSubview(filterRow)
        inspector.addSubview(styleScroll)

        elementsPane.addSubview(bar)
        elementsPane.addSubview(barRule)
        elementsPane.addSubview(treeScroll)
        elementsPane.addSubview(midRule)
        elementsPane.addSubview(inspector)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: elementsPane.topAnchor),
            bar.leadingAnchor.constraint(equalTo: elementsPane.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: elementsPane.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 26),

            breadcrumbLabel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            breadcrumbLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            breadcrumbLabel.trailingAnchor.constraint(lessThanOrEqualTo: btnRow.leadingAnchor, constant: -10),

            btnRow.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            btnRow.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            barRule.topAnchor.constraint(equalTo: bar.bottomAnchor),
            barRule.leadingAnchor.constraint(equalTo: elementsPane.leadingAnchor),
            barRule.trailingAnchor.constraint(equalTo: elementsPane.trailingAnchor),
            barRule.heightAnchor.constraint(equalToConstant: 1),

            treeScroll.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            treeScroll.leadingAnchor.constraint(equalTo: elementsPane.leadingAnchor),
            treeScroll.bottomAnchor.constraint(equalTo: elementsPane.bottomAnchor),
            treeScroll.widthAnchor.constraint(equalTo: elementsPane.widthAnchor, multiplier: 0.48),

            midRule.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            midRule.leadingAnchor.constraint(equalTo: treeScroll.trailingAnchor),
            midRule.bottomAnchor.constraint(equalTo: elementsPane.bottomAnchor),
            midRule.widthAnchor.constraint(equalToConstant: 1),

            inspector.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            inspector.leadingAnchor.constraint(equalTo: midRule.trailingAnchor),
            inspector.trailingAnchor.constraint(equalTo: elementsPane.trailingAnchor),
            inspector.bottomAnchor.constraint(equalTo: elementsPane.bottomAnchor),

            boxModel.topAnchor.constraint(equalTo: inspector.topAnchor, constant: 6),
            boxModel.leadingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: 8),
            boxModel.widthAnchor.constraint(equalToConstant: 236),
            boxModel.heightAnchor.constraint(equalToConstant: 108),

            metaLabel.topAnchor.constraint(equalTo: inspector.topAnchor, constant: 10),
            metaLabel.leadingAnchor.constraint(equalTo: boxModel.trailingAnchor, constant: 8),
            metaLabel.trailingAnchor.constraint(equalTo: inspector.trailingAnchor, constant: -8),

            filterRow.topAnchor.constraint(equalTo: boxModel.bottomAnchor, constant: 6),
            filterRow.leadingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: 8),
            filterRow.trailingAnchor.constraint(equalTo: inspector.trailingAnchor, constant: -8),

            styleScroll.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: 5),
            styleScroll.leadingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: 8),
            styleScroll.trailingAnchor.constraint(equalTo: inspector.trailingAnchor, constant: -8),
            styleScroll.bottomAnchor.constraint(equalTo: inspector.bottomAnchor, constant: -6),
        ])
    }

    private func buildConsolePane() {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        consoleFilter.controlSize = .small
        consoleFilter.selectedSegment = 0
        consoleFilter.target = self
        consoleFilter.action = #selector(consoleFilterChanged)
        consoleFilter.translatesAutoresizingMaskIntoConstraints = false

        consoleSearch.placeholderString = "Filter output…"
        consoleSearch.controlSize = .small
        consoleSearch.font = KestrelTheme.monoFont(size: 10.5)
        consoleSearch.delegate = self
        consoleSearch.translatesAutoresizingMaskIntoConstraints = false
        consoleSearch.widthAnchor.constraint(equalToConstant: 170).isActive = true

        consoleStatusLabel.font = KestrelTheme.monoFont(size: 10)
        consoleStatusLabel.textColor = KestrelTheme.warn
        consoleStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        let clearBtn = makeCompactButton("Clear", action: #selector(clearConsoleTapped))
        clearBtn.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(consoleFilter)
        bar.addSubview(consoleSearch)
        bar.addSubview(consoleStatusLabel)
        bar.addSubview(clearBtn)

        let barRule = NSBox()
        barRule.boxType = .separator
        barRule.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("console"))
        col.resizingMask = .autoresizingMask
        consoleTable.addTableColumn(col)
        consoleTable.headerView = nil
        consoleTable.backgroundColor = .clear
        consoleTable.rowHeight = 22
        consoleTable.dataSource = self
        consoleTable.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = consoleTable
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let replRule = NSBox()
        replRule.boxType = .separator
        replRule.translatesAutoresizingMaskIntoConstraints = false

        let prompt = NSTextField(labelWithString: "›")
        prompt.font = KestrelTheme.monoFont(size: 13, weight: .semibold)
        prompt.textColor = KestrelTheme.accent
        prompt.translatesAutoresizingMaskIntoConstraints = false

        replInput.placeholderString = "Evaluate JavaScript in page context…"
        replInput.font = KestrelTheme.monoFont(size: 11.5)
        replInput.isBordered = false
        replInput.drawsBackground = false
        replInput.focusRingType = .none
        replInput.delegate = self
        replInput.translatesAutoresizingMaskIntoConstraints = false

        consolePane.addSubview(bar)
        consolePane.addSubview(barRule)
        consolePane.addSubview(scroll)
        consolePane.addSubview(replRule)
        consolePane.addSubview(prompt)
        consolePane.addSubview(replInput)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: consolePane.topAnchor),
            bar.leadingAnchor.constraint(equalTo: consolePane.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: consolePane.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 28),

            consoleFilter.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            consoleFilter.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            consoleSearch.leadingAnchor.constraint(equalTo: consoleFilter.trailingAnchor, constant: 8),
            consoleSearch.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            consoleStatusLabel.leadingAnchor.constraint(equalTo: consoleSearch.trailingAnchor, constant: 10),
            consoleStatusLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            clearBtn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            clearBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            barRule.topAnchor.constraint(equalTo: bar.bottomAnchor),
            barRule.leadingAnchor.constraint(equalTo: consolePane.leadingAnchor),
            barRule.trailingAnchor.constraint(equalTo: consolePane.trailingAnchor),
            barRule.heightAnchor.constraint(equalToConstant: 1),

            scroll.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: consolePane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: consolePane.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: replRule.topAnchor),

            replRule.leadingAnchor.constraint(equalTo: consolePane.leadingAnchor),
            replRule.trailingAnchor.constraint(equalTo: consolePane.trailingAnchor),
            replRule.bottomAnchor.constraint(equalTo: consolePane.bottomAnchor, constant: -30),
            replRule.heightAnchor.constraint(equalToConstant: 1),

            prompt.leadingAnchor.constraint(equalTo: consolePane.leadingAnchor, constant: 10),
            prompt.bottomAnchor.constraint(equalTo: consolePane.bottomAnchor, constant: -7),

            replInput.leadingAnchor.constraint(equalTo: prompt.trailingAnchor, constant: 6),
            replInput.trailingAnchor.constraint(equalTo: consolePane.trailingAnchor, constant: -10),
            replInput.centerYAnchor.constraint(equalTo: prompt.centerYAnchor),
        ])
    }

    private func buildNetworkPane() {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        networkFilter.controlSize = .small
        networkFilter.selectedSegment = 0
        networkFilter.target = self
        networkFilter.action = #selector(networkFilterChanged)
        networkFilter.translatesAutoresizingMaskIntoConstraints = false

        networkSummary.font = KestrelTheme.monoFont(size: 10.5)
        networkSummary.textColor = KestrelTheme.inkMuted
        networkSummary.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(labelWithString: "Status-only (no cookies/auth headers)")
        hint.font = KestrelTheme.uiFont(size: 10.2)
        hint.textColor = KestrelTheme.inkMuted
        hint.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(networkFilter)
        bar.addSubview(networkSummary)
        bar.addSubview(hint)

        let barRule = NSBox()
        barRule.boxType = .separator
        barRule.translatesAutoresizingMaskIntoConstraints = false

        let statusCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("netStatus"))
        statusCol.title = "Status"; statusCol.width = 66
        let typeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("netType"))
        typeCol.title = "Type"; typeCol.width = 86
        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("netName"))
        nameCol.title = "Name"; nameCol.width = 340; nameCol.resizingMask = .autoresizingMask
        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("netSize"))
        sizeCol.title = "Size"; sizeCol.width = 74
        let timeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("netTime"))
        timeCol.title = "Time"; timeCol.width = 130

        [statusCol, typeCol, nameCol, sizeCol, timeCol].forEach { networkTable.addTableColumn($0) }
        networkTable.backgroundColor = .clear
        networkTable.rowHeight = 22
        networkTable.usesAlternatingRowBackgroundColors = false
        networkTable.dataSource = self
        networkTable.delegate = self

        let menu = NSMenu()
        let copyURL = NSMenuItem(title: "Copy URL", action: #selector(copySelectedNetworkURL), keyEquivalent: "")
        copyURL.target = self
        let copyCurl = NSMenuItem(title: "Copy Safe cURL", action: #selector(copySelectedNetworkCurl), keyEquivalent: "")
        copyCurl.target = self
        menu.addItem(copyURL)
        menu.addItem(copyCurl)
        networkTable.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = networkTable
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        networkPane.addSubview(bar)
        networkPane.addSubview(barRule)
        networkPane.addSubview(scroll)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: networkPane.topAnchor),
            bar.leadingAnchor.constraint(equalTo: networkPane.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: networkPane.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 28),

            networkFilter.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            networkFilter.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            networkSummary.leadingAnchor.constraint(equalTo: networkFilter.trailingAnchor, constant: 10),
            networkSummary.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            hint.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            hint.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            barRule.topAnchor.constraint(equalTo: bar.bottomAnchor),
            barRule.leadingAnchor.constraint(equalTo: networkPane.leadingAnchor),
            barRule.trailingAnchor.constraint(equalTo: networkPane.trailingAnchor),
            barRule.heightAnchor.constraint(equalToConstant: 1),

            scroll.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: networkPane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: networkPane.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: networkPane.bottomAnchor),
        ])
    }

    private func buildPagePane() {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        pageSectionControl.controlSize = .small
        pageSectionControl.selectedSegment = DevToolsPageSection.overview.rawValue
        pageSectionControl.target = self
        pageSectionControl.action = #selector(pageSectionChanged)
        pageSectionControl.translatesAutoresizingMaskIntoConstraints = false

        revealSecretsToggle.controlSize = .small
        revealSecretsToggle.font = KestrelTheme.uiFont(size: 10.5)
        revealSecretsToggle.state = .off
        revealSecretsToggle.isHidden = true
        revealSecretsToggle.target = self
        revealSecretsToggle.action = #selector(revealSecretsToggled)
        revealSecretsToggle.translatesAutoresizingMaskIntoConstraints = false

        viewSourceBtn.bezelStyle = .inline
        viewSourceBtn.font = KestrelTheme.uiFont(size: 11)
        viewSourceBtn.target = self
        viewSourceBtn.action = #selector(viewSourceTapped)
        viewSourceBtn.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(pageSectionControl)
        bar.addSubview(revealSecretsToggle)
        bar.addSubview(viewSourceBtn)

        let barRule = NSBox()
        barRule.boxType = .separator
        barRule.translatesAutoresizingMaskIntoConstraints = false

        configureReadOnlyTextView(pageTextView)
        pageScroll.documentView = pageTextView
        pageScroll.hasVerticalScroller = true
        pageScroll.drawsBackground = false
        pageScroll.translatesAutoresizingMaskIntoConstraints = false

        // Response headers table
        let hdrNameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("hdrName"))
        hdrNameCol.title = "Header"; hdrNameCol.width = 210
        let hdrValCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("hdrValue"))
        hdrValCol.title = "Value"; hdrValCol.width = 480; hdrValCol.resizingMask = .autoresizingMask
        [hdrNameCol, hdrValCol].forEach { headersTable.addTableColumn($0) }
        headersTable.backgroundColor = .clear
        headersTable.rowHeight = 20
        headersTable.dataSource = self
        headersTable.delegate = self
        let hdrMenu = NSMenu()
        let copyHdr = NSMenuItem(title: "Copy Header Value", action: #selector(copySelectedHeaderValue), keyEquivalent: "")
        copyHdr.target = self
        hdrMenu.addItem(copyHdr)
        headersTable.menu = hdrMenu
        headersScroll.documentView = headersTable
        headersScroll.hasVerticalScroller = true
        headersScroll.drawsBackground = false
        headersScroll.isHidden = true
        headersScroll.translatesAutoresizingMaskIntoConstraints = false

        // Cookies table
        let ckNameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ckName"))
        ckNameCol.title = "Name"; ckNameCol.width = 160
        let ckValCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ckValue"))
        ckValCol.title = "Value"; ckValCol.width = 180
        let ckDomCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ckDomain"))
        ckDomCol.title = "Domain"; ckDomCol.width = 150
        let ckPathCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ckPath"))
        ckPathCol.title = "Path"; ckPathCol.width = 68
        let ckFlagsCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ckFlags"))
        ckFlagsCol.title = "Flags"; ckFlagsCol.width = 180; ckFlagsCol.resizingMask = .autoresizingMask
        [ckNameCol, ckValCol, ckDomCol, ckPathCol, ckFlagsCol].forEach { cookiesTable.addTableColumn($0) }
        cookiesTable.backgroundColor = .clear
        cookiesTable.rowHeight = 20
        cookiesTable.dataSource = self
        cookiesTable.delegate = self
        let ckMenu = NSMenu()
        let copyCk = NSMenuItem(title: "Copy Cookie Value", action: #selector(copySelectedCookieValue), keyEquivalent: "")
        copyCk.target = self
        let delCk = NSMenuItem(title: "Delete Cookie", action: #selector(deleteSelectedCookie), keyEquivalent: "")
        delCk.target = self
        ckMenu.addItem(copyCk)
        ckMenu.addItem(.separator())
        ckMenu.addItem(delCk)
        cookiesTable.menu = ckMenu
        cookiesScroll.documentView = cookiesTable
        cookiesScroll.hasVerticalScroller = true
        cookiesScroll.drawsBackground = false
        cookiesScroll.isHidden = true
        cookiesScroll.translatesAutoresizingMaskIntoConstraints = false

        pagePane.addSubview(bar)
        pagePane.addSubview(barRule)
        pagePane.addSubview(pageScroll)
        pagePane.addSubview(headersScroll)
        pagePane.addSubview(cookiesScroll)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: pagePane.topAnchor),
            bar.leadingAnchor.constraint(equalTo: pagePane.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: pagePane.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 30),

            pageSectionControl.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            pageSectionControl.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            revealSecretsToggle.leadingAnchor.constraint(equalTo: pageSectionControl.trailingAnchor, constant: 12),
            revealSecretsToggle.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            viewSourceBtn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            viewSourceBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            barRule.topAnchor.constraint(equalTo: bar.bottomAnchor),
            barRule.leadingAnchor.constraint(equalTo: pagePane.leadingAnchor),
            barRule.trailingAnchor.constraint(equalTo: pagePane.trailingAnchor),
            barRule.heightAnchor.constraint(equalToConstant: 1),

            pageScroll.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            pageScroll.leadingAnchor.constraint(equalTo: pagePane.leadingAnchor),
            pageScroll.trailingAnchor.constraint(equalTo: pagePane.trailingAnchor),
            pageScroll.bottomAnchor.constraint(equalTo: pagePane.bottomAnchor),

            headersScroll.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            headersScroll.leadingAnchor.constraint(equalTo: pagePane.leadingAnchor),
            headersScroll.trailingAnchor.constraint(equalTo: pagePane.trailingAnchor),
            headersScroll.bottomAnchor.constraint(equalTo: pagePane.bottomAnchor),

            cookiesScroll.topAnchor.constraint(equalTo: barRule.bottomAnchor),
            cookiesScroll.leadingAnchor.constraint(equalTo: pagePane.leadingAnchor),
            cookiesScroll.trailingAnchor.constraint(equalTo: pagePane.trailingAnchor),
            cookiesScroll.bottomAnchor.constraint(equalTo: pagePane.bottomAnchor),
        ])
    }

    private func configureReadOnlyTextView(_ tv: NSTextView) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.font = KestrelTheme.monoFont(size: 10.8)
        tv.backgroundColor = KestrelTheme.surface
        tv.textColor = KestrelTheme.ink
        tv.textContainerInset = NSSize(width: 8, height: 6)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
    }

    private func makeCompactButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .inline
        b.font = KestrelTheme.uiFont(size: 10.5, weight: .medium)
        b.contentTintColor = KestrelTheme.inkMuted
        return b
    }

    // MARK: - Public state updates

    func selectTab(_ tab: DevToolsTab) {
        activeTab = tab
        tabControl.selectedSegment = tab.rawValue
        elementsPane.isHidden = (tab != .elements)
        consolePane.isHidden = (tab != .console)
        networkPane.isHidden = (tab != .network)
        pagePane.isHidden = (tab != .page)
        if tab == .console {
            window?.makeFirstResponder(replInput)
        }
        onTabChanged?(tab)
    }

    func focusConsoleInput() {
        selectTab(.console)
        window?.makeFirstResponder(replInput)
    }

    func setPickerActive(_ active: Bool) {
        isPicking = active
        pickerBtn.contentTintColor = active ? KestrelTheme.accent : KestrelTheme.inkMuted
    }

    func updateLockdownState(_ lockdown: Bool) {
        isLockdown = lockdown
        replInput.isEnabled = !lockdown
        replInput.placeholderString = lockdown
            ? "Page JavaScript paused (Lockdown Mode) — DOM inspection still active"
            : "Evaluate JavaScript in page context…"
        consoleStatusLabel.stringValue = lockdown ? "JS paused (Lockdown)" : ""
    }

    func updateInspectedElement(_ el: DevToolsInspectedElement) {
        currentElement = el
        if !el.found {
            breadcrumbLabel.stringValue = "No element selected"
            metaLabel.stringValue = ""
            stylesTextView.string = ""
            boxModel.update(.zero)
            treeTable.reloadData()
            return
        }
        breadcrumbLabel.stringValue = el.breadcrumbs.joined(separator: " › ")
        boxModel.update(el.box)

        var lines: [String] = []
        lines.append("role: \(el.role)")
        if !el.accessibleName.isEmpty { lines.append("name: \"\(el.accessibleName)\"") }
        if !el.kestrelRef.isEmpty { lines.append("ref: \(el.kestrelRef)") }
        lines.append("attrs: \(el.attributes.count)")
        metaLabel.stringValue = lines.joined(separator: "\n")

        renderStylesText()
        treeTable.reloadData()
        if let selIdx = el.tree.firstIndex(where: \.isSelected) {
            treeTable.selectRowIndexes(IndexSet(integer: selIdx), byExtendingSelection: false)
            treeTable.scrollRowToVisible(selIdx)
        }
    }

    private func renderStylesText() {
        guard let el = currentElement else {
            stylesTextView.string = ""
            return
        }
        let q = styleSearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        let matchingStyles = el.styles.filter { q.isEmpty || $0.property.lowercased().contains(q) || $0.value.lowercased().contains(q) }
        if !matchingStyles.isEmpty {
            for s in matchingStyles {
                out += "\(s.property): \(s.value);\n"
            }
        } else {
            out += "(no matching computed styles)\n"
        }
        if !el.attributes.isEmpty && q.isEmpty {
            out += "\n— attributes —\n"
            for a in el.attributes {
                out += "\(a.name)=\"\(a.value)\"\n"
            }
        }
        stylesTextView.string = out
    }

    func updateConsoleLogs(_ entries: [ConsoleLogEntry]) {
        cachedStoreConsole = entries
        applyConsoleFilter()
    }

    func appendReplEntry(level: String, message: String, source: String) {
        replEntries.append(ConsoleDisplayRow(level: level, message: message, source: source, timestamp: Date()))
        if replEntries.count > 200 { replEntries.removeFirst(replEntries.count - 200) }
        applyConsoleFilter()
        if !filteredConsole.isEmpty {
            consoleTable.scrollRowToVisible(filteredConsole.count - 1)
        }
    }

    func clearRepl() {
        replEntries.removeAll()
        cachedStoreConsole.removeAll()
        applyConsoleFilter()
    }

    private func applyConsoleFilter() {
        let storeRows = cachedStoreConsole.reversed().map {
            ConsoleDisplayRow(level: $0.level, message: $0.message, source: $0.source, timestamp: $0.timestamp)
        }
        let combined = (storeRows + replEntries).sorted { $0.timestamp < $1.timestamp }
        let q = consoleSearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        filteredConsole = combined.filter { row in
            switch consoleFilter.selectedSegment {
            case 1: if row.level != "error" { return false }
            case 2: if row.level != "warn" { return false }
            case 3: if !["log", "info", "debug", "input", "result"].contains(row.level) { return false }
            default: break
            }
            if !q.isEmpty {
                return row.message.lowercased().contains(q) || row.source.lowercased().contains(q)
            }
            return true
        }
        consoleTable.reloadData()
    }

    func updateNetworkEntries(_ entries: [DevToolsResourceEntry]) {
        allNetworkEntries = entries
        applyNetworkFilter()
    }

    private func applyNetworkFilter() {
        let filter = DevToolsNetworkFilter(rawValue: networkFilter.selectedSegment) ?? .all
        filteredNetwork = allNetworkEntries.filter { filter.matches($0) }
        maxNetworkDurationMs = max(1, filteredNetwork.map(\.durationMs).max() ?? 1)
        let blocked = allNetworkEntries.filter(\.blocked).count
        let totalBytes = allNetworkEntries.reduce(Int64(0)) { $0 + $1.transferBytes }
        networkSummary.stringValue = "\(filteredNetwork.count) reqs · \(blocked) blocked · \(DevToolsFormat.bytes(totalBytes))"
        networkTable.reloadData()
    }

    func updatePageSnapshot(
        _ snap: DevToolsPageSnapshot?,
        webMCPTools: [WebMCPTool],
        shieldDisabled: Bool,
        blockedCount: UInt64
    ) {
        lastPageSnapshot = snap
        lastWebMCPTools = webMCPTools
        lastShieldDisabled = shieldDisabled
        lastBlockedCount = blockedCount
        renderPageSnapshot()
    }

    private func renderPageSnapshot() {
        var out = ""
        if let s = lastPageSnapshot {
            out += "DOCUMENT\n"
            out += "  url:        \(s.url)\n"
            out += "  title:      \(s.title)\n"
            out += "  viewport:   \(s.viewportWidth)×\(s.viewportHeight) @ \(s.devicePixelRatio)x\n"
            out += "  readyState: \(s.readyState) · load: \(DevToolsFormat.duration(s.loadTimeMs))\n"
            out += "  dom:        \(s.domNodes) nodes · \(s.scriptCount) scripts · \(s.styleCount) styles · \(s.imageCount) images\n"
            out += "  shield:     \(lastShieldDisabled ? "paused on this site" : "active") · \(lastBlockedCount) total blocked\n\n"

            out += "WEBMCP TOOLS (\(lastWebMCPTools.count))\n"
            if lastWebMCPTools.isEmpty {
                out += "  (none registered on this tab)\n\n"
            } else {
                for t in lastWebMCPTools {
                    out += "  • \(t.name) — \(t.description)\n"
                }
                out += "\n"
            }

            out += "STORAGE (metadata only; cookie values hidden)\n"
            out += "  cookies (\(s.cookieNames.count)): \(s.cookieNames.isEmpty ? "none" : s.cookieNames.joined(separator: ", "))\n"
            out += "  localStorage (\(s.localStorage.count)):\n"
            if s.localStorage.isEmpty {
                out += "    (empty)\n"
            } else {
                for item in s.localStorage {
                    out += "    \(item.key) (\(item.length) chars)\n"
                }
            }
            out += "  sessionStorage (\(s.sessionStorage.count)):\n"
            if s.sessionStorage.isEmpty {
                out += "    (empty)\n"
            } else {
                for item in s.sessionStorage {
                    out += "    \(item.key) (\(item.length) chars)\n"
                }
            }
        } else {
            out = "Loading page metadata…"
        }
        pageTextView.string = out
    }

    // MARK: - Actions

    @objc private func tabSegmentChanged() {
        guard let tab = DevToolsTab(rawValue: tabControl.selectedSegment) else { return }
        selectTab(tab)
    }

    @objc private func pickerTapped() { onTogglePicker?() }
    @objc private func closeTapped() { onClose?() }
    @objc private func refreshTapped() {
        switch activeTab {
        case .elements:
            if let id = currentElement?.nodeId { onSelectNodeID?(id, wantsAllComputedStyles) }
            else { onTabChanged?(.elements) }
        case .console: applyConsoleFilter()
        case .network: onRefreshNetwork?()
        case .page: onRefreshPage?()
        }
    }
    @objc private func viewSourceTapped() { onViewSource?() }
    @objc private func consoleFilterChanged() { applyConsoleFilter() }
    @objc private func networkFilterChanged() { applyNetworkFilter() }
    @objc private func allStylesToggled() {
        if let id = currentElement?.nodeId {
            onSelectNodeID?(id, wantsAllComputedStyles)
        }
    }
    @objc private func clearConsoleTapped() {
        clearRepl()
        onClearConsole?()
    }
    @objc private func copySelectorTapped() {
        guard let sel = currentElement?.selector, !sel.isEmpty else { return }
        onCopyText?(sel)
    }
    @objc private func copyHTMLTapped() {
        guard let html = currentElement?.outerHTMLPreview, !html.isEmpty else { return }
        onCopyText?(html)
    }
    @objc private func scrollNodeTapped() {
        if let id = currentElement?.nodeId { onScrollNodeIntoView?(id) }
    }
    @objc private func hideNodeTapped() {
        if let id = currentElement?.nodeId { onHideNode?(id) }
    }
    @objc private func treeRowClicked() {
        let row = treeTable.clickedRow >= 0 ? treeTable.clickedRow : treeTable.selectedRow
        guard let nodes = currentElement?.tree, row >= 0, row < nodes.count else { return }
        onSelectNodeID?(nodes[row].nodeId, wantsAllComputedStyles)
    }
    @objc private func copySelectedNetworkURL() {
        let row = networkTable.clickedRow >= 0 ? networkTable.clickedRow : networkTable.selectedRow
        guard row >= 0, row < filteredNetwork.count else { return }
        onCopyText?(filteredNetwork[row].url)
    }
    @objc private func copySelectedNetworkCurl() {
        let row = networkTable.clickedRow >= 0 ? networkTable.clickedRow : networkTable.selectedRow
        guard row >= 0, row < filteredNetwork.count else { return }
        let e = filteredNetwork[row]
        onCopyText?(DevToolsFormat.safeCurlStub(url: e.url, method: e.method))
    }

    // MARK: - NSTextFieldDelegate / NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSSearchField {
            if field === styleSearch { renderStylesText() }
            else if field === consoleSearch { applyConsoleFilter() }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === replInput else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let expr = replInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expr.isEmpty else { return true }
            replHistory.append(expr)
            if replHistory.count > 100 { replHistory.removeFirst() }
            replHistoryIndex = nil
            replInput.stringValue = ""
            appendReplEntry(level: "input", message: "› \(expr)", source: "repl")
            onEvalConsole?(expr)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            guard !replHistory.isEmpty else { return true }
            let next = (replHistoryIndex ?? replHistory.count) - 1
            replHistoryIndex = max(0, next)
            replInput.stringValue = replHistory[replHistoryIndex!]
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            guard let cur = replHistoryIndex else { return true }
            let next = cur + 1
            if next >= replHistory.count {
                replHistoryIndex = nil
                replInput.stringValue = ""
            } else {
                replHistoryIndex = next
                replInput.stringValue = replHistory[next]
            }
            return true
        }
        return false
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func updatePageInspectorData(
        headers: DevToolsResponseHeaders?,
        cookies: [DevToolsCookieEntry]
    ) {
        self.lastResponseHeaders = headers
        self.lastCookies = cookies
        headersTable.reloadData()
        cookiesTable.reloadData()
        let section = DevToolsPageSection(rawValue: pageSectionControl.selectedSegment) ?? .overview
        if section == .overview {
            renderPageSnapshot()
        }
    }

    @objc private func pageSectionChanged() {
        let section = DevToolsPageSection(rawValue: pageSectionControl.selectedSegment) ?? .overview
        pageScroll.isHidden = section != .overview
        headersScroll.isHidden = section != .headers
        cookiesScroll.isHidden = section != .cookies
        revealSecretsToggle.isHidden = section == .overview
        if section == .headers { headersTable.reloadData() }
        if section == .cookies { cookiesTable.reloadData() }
    }

    @objc private func revealSecretsToggled() {
        headersTable.reloadData()
        cookiesTable.reloadData()
    }

    @objc private func copySelectedHeaderValue() {
        let row = headersTable.clickedRow >= 0 ? headersTable.clickedRow : headersTable.selectedRow
        guard let headers = lastResponseHeaders?.headers, row >= 0, row < headers.count else { return }
        onCopyText?(headers[row].value)
    }

    @objc private func copySelectedCookieValue() {
        let row = cookiesTable.clickedRow >= 0 ? cookiesTable.clickedRow : cookiesTable.selectedRow
        guard row >= 0, row < lastCookies.count else { return }
        onCopyText?(lastCookies[row].value)
    }

    @objc private func deleteSelectedCookie() {
        let row = cookiesTable.clickedRow >= 0 ? cookiesTable.clickedRow : cookiesTable.selectedRow
        guard row >= 0, row < lastCookies.count else { return }
        onDeleteCookie?(lastCookies[row])
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === treeTable { return currentElement?.tree.count ?? 0 }
        if tableView === consoleTable { return filteredConsole.count }
        if tableView === networkTable { return filteredNetwork.count }
        if tableView === headersTable { return lastResponseHeaders?.headers.count ?? 0 }
        if tableView === cookiesTable { return lastCookies.count }
        return 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === treeTable {
            guard let node = currentElement?.tree[row] else { return nil }
            let indent = String(repeating: "  ", count: min(node.depth, 10))
            let idPart = node.id.isEmpty ? "" : "#\(node.id)"
            let clsPart = node.classes.isEmpty ? "" : ".\(node.classes.joined(separator: "."))"
            let preview = node.textPreview.isEmpty ? "" : "  \"\(node.textPreview)\""
            let label = NSTextField(labelWithString: "\(indent)<\(node.tag)\(idPart)\(clsPart)>\(preview)")
            label.font = KestrelTheme.monoFont(size: 10.8, weight: node.isSelected ? .semibold : .regular)
            label.textColor = node.isSelected ? KestrelTheme.accent : KestrelTheme.ink
            label.lineBreakMode = .byTruncatingTail
            return label
        }

        if tableView === consoleTable {
            let entry = filteredConsole[row]
            let color: NSColor
            let prefix: String
            switch entry.level {
            case "error": color = KestrelTheme.danger; prefix = "✕ "
            case "warn": color = KestrelTheme.warn; prefix = "⚠ "
            case "input": color = KestrelTheme.accent; prefix = ""
            case "result": color = KestrelTheme.ink; prefix = "← "
            default: color = KestrelTheme.inkMuted; prefix = "· "
            }
            let cell = NSView()
            let msg = NSTextField(labelWithString: "\(prefix)\(entry.message)")
            msg.font = KestrelTheme.monoFont(size: 10.8)
            msg.textColor = color
            msg.lineBreakMode = .byTruncatingTail
            let src = NSTextField(labelWithString: entry.source)
            src.font = KestrelTheme.monoFont(size: 9.8)
            src.textColor = KestrelTheme.inkMuted
            src.setContentHuggingPriority(.required, for: .horizontal)
            [msg, src].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview($0) }
            NSLayoutConstraint.activate([
                msg.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                msg.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                msg.trailingAnchor.constraint(lessThanOrEqualTo: src.leadingAnchor, constant: -8),
                src.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                src.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        if tableView === networkTable {
            let e = filteredNetwork[row]
            let id = tableColumn?.identifier.rawValue ?? ""
            if id == "netTime" {
                let wrap = NSView()
                let barBG = NSView()
                barBG.wantsLayer = true
                barBG.layer?.backgroundColor = KestrelTheme.hairline.withAlphaComponent(0.35).cgColor
                barBG.layer?.cornerRadius = 2
                let bar = NSView()
                bar.wantsLayer = true
                bar.layer?.backgroundColor = (e.blocked ? KestrelTheme.danger : KestrelTheme.accent).withAlphaComponent(0.75).cgColor
                bar.layer?.cornerRadius = 2
                let lbl = NSTextField(labelWithString: DevToolsFormat.duration(e.durationMs))
                lbl.font = KestrelTheme.monoFont(size: 10)
                lbl.textColor = KestrelTheme.inkMuted
                lbl.alignment = .right
                let frac = max(0.04, min(1.0, e.durationMs / maxNetworkDurationMs))
                [barBG, bar, lbl].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; wrap.addSubview($0) }
                NSLayoutConstraint.activate([
                    lbl.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -4),
                    lbl.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
                    lbl.widthAnchor.constraint(equalToConstant: 48),
                    barBG.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 4),
                    barBG.trailingAnchor.constraint(equalTo: lbl.leadingAnchor, constant: -6),
                    barBG.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
                    barBG.heightAnchor.constraint(equalToConstant: 5),
                    bar.leadingAnchor.constraint(equalTo: barBG.leadingAnchor),
                    bar.topAnchor.constraint(equalTo: barBG.topAnchor),
                    bar.bottomAnchor.constraint(equalTo: barBG.bottomAnchor),
                    bar.widthAnchor.constraint(equalTo: barBG.widthAnchor, multiplier: CGFloat(frac)),
                ])
                return wrap
            }
            let text: String
            var color = KestrelTheme.ink
            switch id {
            case "netStatus":
                text = e.status
                if e.blocked || e.status.hasPrefix("4") || e.status.hasPrefix("5") { color = KestrelTheme.danger }
                else if e.status.hasPrefix("3") { color = KestrelTheme.warn }
                else if e.status.hasPrefix("2") { color = KestrelTheme.accent }
                else { color = KestrelTheme.inkMuted }
            case "netType":
                text = e.type; color = KestrelTheme.inkMuted
            case "netSize":
                text = DevToolsFormat.bytes(e.transferBytes); color = KestrelTheme.inkMuted
            default:
                text = e.blocked && !e.rule.isEmpty ? "\(e.name)  [\(e.rule)]" : e.name
            }
            let lbl = NSTextField(labelWithString: text)
            lbl.font = KestrelTheme.monoFont(size: 10.5)
            lbl.textColor = color
            lbl.lineBreakMode = .byTruncatingMiddle
            lbl.toolTip = e.url
            return lbl
        }

        if tableView === headersTable {
            guard let item = lastResponseHeaders?.headers[row] else { return nil }
            let id = tableColumn?.identifier.rawValue ?? ""
            let revealed = revealSecretsToggle.state == .on
            let sensitive = DevToolsFormat.isSensitiveHeader(item.name)
            let text = id == "hdrName"
                ? item.name
                : (sensitive ? DevToolsFormat.maskSecret(item.value, revealed: revealed) : item.value)
            let lbl = NSTextField(labelWithString: text)
            lbl.font = KestrelTheme.monoFont(size: 10.4, weight: id == "hdrName" ? .medium : .regular)
            lbl.textColor = id == "hdrName" ? KestrelTheme.accent : (sensitive && !revealed ? KestrelTheme.inkMuted : KestrelTheme.ink)
            lbl.lineBreakMode = .byTruncatingMiddle
            lbl.toolTip = (sensitive && !revealed) ? "Toggle 'Show values' to inspect" : text
            return lbl
        }

        if tableView === cookiesTable {
            let ck = lastCookies[row]
            let id = tableColumn?.identifier.rawValue ?? ""
            let revealed = revealSecretsToggle.state == .on
            let text: String
            var color = KestrelTheme.ink
            switch id {
            case "ckName": text = ck.name; color = KestrelTheme.accent
            case "ckValue": text = DevToolsFormat.maskSecret(ck.value, revealed: revealed); color = revealed ? KestrelTheme.ink : KestrelTheme.inkMuted
            case "ckDomain": text = ck.domain; color = KestrelTheme.inkMuted
            case "ckPath": text = ck.path; color = KestrelTheme.inkMuted
            default: text = ck.flagsSummary; color = KestrelTheme.inkMuted
            }
            let lbl = NSTextField(labelWithString: text)
            lbl.font = KestrelTheme.monoFont(size: 10.2)
            lbl.textColor = color
            lbl.lineBreakMode = .byTruncatingMiddle
            return lbl
        }

        return nil
    }
}
