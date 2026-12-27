import AppKit

/// Native Agent Activity Drawer with Obscura-inspired Live Lane preview,
/// Activity / Network / Workers modes, token-savings bar, inline expandable replay inspector
/// (replacing modal NSAlert), SHA-256 verify, JSONL export, and Kill Switch (⌘⇧⎋).
@MainActor
final class AgentDrawerView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let store: BrowserStore
    private let contentContainer = NSView()
    private let livePreview = LiveLanePreviewView()
    private let handoffBanner = NSView()
    private let handoffReasonLabel = NSTextField(wrappingLabelWithString: "")
    private var handoffTopConstraint: NSLayoutConstraint!
    private var handoffHeightConstraint: NSLayoutConstraint!
    private let tableView = NSTableView()
    private let summaryLabel = NSTextField(labelWithString: "0 events · 0 tok saved")
    private let accessSummaryLabel = NSTextField(wrappingLabelWithString: "Access: 0 origins")
    private let tokenBar = NSProgressIndicator()
    private let emptyLabel = NSTextField(labelWithString: "No matching entries yet.")
    private let replayPanel = NSView()
    private let replayText = NSTextField(wrappingLabelWithString: "")
    private let cdpCard = NSView()
    private let cdpBadge = NSTextField(labelWithString: "Kestrel CDP · off")
    private let cdpDetailLabel = NSTextField(wrappingLabelWithString: "Connect Playwright or Puppeteer directly.")
    private let cdpPrimaryBtn = NSButton(title: "Start CDP", target: nil, action: nil)
    private let cdpCopyPWBtn = NSButton(title: "Playwright", target: nil, action: nil)
    private let cdpCopyPPBtn = NSButton(title: "Puppeteer", target: nil, action: nil)
    private var cdpTopConstraint: NSLayoutConstraint!
    private var cdpHeightConstraint: NSLayoutConstraint!
    private let policyButton = NSPopUpButton()
    private let modeControl = NSSegmentedControl(labels: ["Activity", "Network", "Workers"], trackingMode: .selectOne, target: nil, action: nil)
    private let filterControl = NSSegmentedControl(labels: ["All", "Blocked", "HITL"], trackingMode: .selectOne, target: nil, action: nil)
    private var displayedEvents: [AgentEventRecord] = []
    private var displayedNetwork: [NetworkLogEntry] = []
    private var displayedWorkers: [WorkerRunRecord] = []
    private var selectedReplayJSON: String = ""
    private var replayHeightConstraint: NSLayoutConstraint!

    var onKillAll: (() -> Void)?
    var onExportAudit: (() -> Void)?
    var onVerifyAudit: (() -> Void)?
    var onToggleCDP: (() -> Bool)?
    var isCDPRunning: (() -> Bool)?
    var cdpPortProvider: (() -> UInt16)?
    var accessSummaryText: String { accessSummaryLabel.stringValue }

    init(store: BrowserStore) {
        self.store = store
        super.init(frame: .zero)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        handoffBanner.layer?.backgroundColor = KestrelTheme.surface.cgColor
        handoffBanner.layer?.borderColor = KestrelTheme.warn.withAlphaComponent(0.55).cgColor
        replayPanel.layer?.backgroundColor = KestrelTheme.surface.cgColor
        replayPanel.layer?.borderColor = KestrelTheme.hairline.cgColor
        cdpCard.layer?.backgroundColor = KestrelTheme.surface.cgColor
        cdpCard.layer?.borderColor = KestrelTheme.hairline.cgColor
    }

    func updateLiveFrame(_ image: NSImage?, status: String, url: String?, active: Bool) {
        livePreview.updateFrame(image, status: status, url: url, active: active)
    }

    private func buildUI() {
        wantsLayer = true
        layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        clipsToBounds = true

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentContainer)
        NSLayoutConstraint.activate([
            contentContainer.topAnchor.constraint(equalTo: topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentContainer.widthAnchor.constraint(equalToConstant: 316),
        ])

        let border = NSBox()
        border.boxType = .separator

        let heading = NSTextField(labelWithString: "Agent runtime")
        heading.font = KestrelTheme.uiFont(size: 13.5, weight: .semibold)
        heading.textColor = KestrelTheme.ink

        for p in AgentPolicy.allCases { policyButton.addItem(withTitle: p.displayName) }
        policyButton.font = KestrelTheme.uiFont(size: 11.5)
        policyButton.target = self
        policyButton.action = #selector(policyChanged)

        let headerRow = NSStackView(views: [heading, policyButton])
        headerRow.orientation = .horizontal
        headerRow.distribution = .equalSpacing

        // Inline non-modal Human-in-the-Loop handoff banner (zero NSAlert)
        handoffBanner.wantsLayer = true
        handoffBanner.layer?.backgroundColor = KestrelTheme.surface.cgColor
        handoffBanner.layer?.cornerRadius = 6
        handoffBanner.layer?.borderWidth = 1
        handoffBanner.layer?.borderColor = KestrelTheme.warn.withAlphaComponent(0.55).cgColor
        handoffBanner.clipsToBounds = true
        handoffBanner.isHidden = true

        let handoffIcon = NSImageView()
        handoffIcon.image = NSImage(systemSymbolName: "hand.raised.fill", accessibilityDescription: "Human action required")
        handoffIcon.contentTintColor = KestrelTheme.warn
        handoffIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)

        let handoffTitle = NSTextField(labelWithString: "Human action required")
        handoffTitle.font = KestrelTheme.uiFont(size: 11.2, weight: .semibold)
        handoffTitle.textColor = KestrelTheme.warn

        let handoffBadge = NSTextField(labelWithString: "HITL")
        handoffBadge.font = KestrelTheme.monoFont(size: 9.2, weight: .semibold)
        handoffBadge.textColor = KestrelTheme.warn

        let handoffLeft = NSStackView(views: [handoffIcon, handoffTitle])
        handoffLeft.orientation = .horizontal
        handoffLeft.spacing = 5
        handoffLeft.alignment = .centerY

        let handoffHeader = NSStackView(views: [handoffLeft, handoffBadge])
        handoffHeader.orientation = .horizontal
        handoffHeader.distribution = .equalSpacing
        handoffHeader.translatesAutoresizingMaskIntoConstraints = false

        handoffReasonLabel.font = KestrelTheme.uiFont(size: 10.6)
        handoffReasonLabel.textColor = KestrelTheme.inkMuted
        handoffReasonLabel.maximumNumberOfLines = 2
        handoffReasonLabel.lineBreakMode = .byTruncatingTail
        handoffReasonLabel.translatesAutoresizingMaskIntoConstraints = false

        let resolveBtn = NSButton(title: "Mark Resolved", target: self, action: #selector(handoffResolveTapped))
        resolveBtn.bezelStyle = .rounded
        resolveBtn.controlSize = .small
        resolveBtn.font = KestrelTheme.uiFont(size: 10.5, weight: .medium)
        resolveBtn.contentTintColor = KestrelTheme.accent

        let cancelHandoffBtn = NSButton(title: "Cancel", target: self, action: #selector(handoffCancelTapped))
        cancelHandoffBtn.bezelStyle = .rounded
        cancelHandoffBtn.controlSize = .small
        cancelHandoffBtn.font = KestrelTheme.uiFont(size: 10.5)

        let handoffButtons = NSStackView(views: [resolveBtn, cancelHandoffBtn])
        handoffButtons.orientation = .horizontal
        handoffButtons.spacing = 6
        handoffButtons.translatesAutoresizingMaskIntoConstraints = false

        handoffBanner.addSubview(handoffHeader)
        handoffBanner.addSubview(handoffReasonLabel)
        handoffBanner.addSubview(handoffButtons)
        let handoffBottomConstraint = handoffButtons.bottomAnchor.constraint(lessThanOrEqualTo: handoffBanner.bottomAnchor, constant: -8)
        handoffBottomConstraint.priority = .defaultHigh
        NSLayoutConstraint.activate([
            handoffHeader.topAnchor.constraint(equalTo: handoffBanner.topAnchor, constant: 8),
            handoffHeader.leadingAnchor.constraint(equalTo: handoffBanner.leadingAnchor, constant: 8),
            handoffHeader.trailingAnchor.constraint(equalTo: handoffBanner.trailingAnchor, constant: -8),
            handoffReasonLabel.topAnchor.constraint(equalTo: handoffHeader.bottomAnchor, constant: 4),
            handoffReasonLabel.leadingAnchor.constraint(equalTo: handoffBanner.leadingAnchor, constant: 8),
            handoffReasonLabel.trailingAnchor.constraint(equalTo: handoffBanner.trailingAnchor, constant: -8),
            handoffButtons.topAnchor.constraint(equalTo: handoffReasonLabel.bottomAnchor, constant: 6),
            handoffButtons.leadingAnchor.constraint(equalTo: handoffBanner.leadingAnchor, constant: 8),
            handoffBottomConstraint,
        ])

        summaryLabel.font = KestrelTheme.monoFont(size: 10.5)
        summaryLabel.textColor = KestrelTheme.inkMuted

        accessSummaryLabel.font = KestrelTheme.monoFont(size: 10)
        accessSummaryLabel.textColor = KestrelTheme.inkMuted
        accessSummaryLabel.maximumNumberOfLines = 2
        accessSummaryLabel.lineBreakMode = .byTruncatingTail
        accessSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tokenBar.isIndeterminate = false
        tokenBar.minValue = 0
        tokenBar.maxValue = 100
        tokenBar.doubleValue = 92
        tokenBar.controlSize = .mini
        tokenBar.toolTip = "Modeled token savings vs screenshot loop (AXTree ~120 tok vs Vision ~1,500 tok)"

        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)

        filterControl.selectedSegment = 0
        filterControl.controlSize = .small
        filterControl.target = self
        filterControl.action = #selector(filterChanged)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("event"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = 52
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(selectEventRow)

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        emptyLabel.font = KestrelTheme.uiFont(size: 11.5)
        emptyLabel.textColor = KestrelTheme.inkMuted
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        // Inline collapsible Replay Inspector (replaces modal NSAlert)
        replayPanel.wantsLayer = true
        replayPanel.layer?.backgroundColor = KestrelTheme.surface.cgColor
        replayPanel.layer?.cornerRadius = 6
        replayPanel.layer?.borderWidth = 1
        replayPanel.layer?.borderColor = KestrelTheme.hairline.cgColor
        replayPanel.clipsToBounds = true

        let replayHead = NSTextField(labelWithString: "Event replay")
        replayHead.font = KestrelTheme.uiFont(size: 11, weight: .semibold)
        replayHead.textColor = KestrelTheme.ink

        let copyBtn = NSButton(title: "Copy", target: self, action: #selector(copyReplay))
        copyBtn.bezelStyle = .inline
        copyBtn.font = KestrelTheme.uiFont(size: 10.5)

        let closeReplayBtn = NSButton(title: "Hide", target: self, action: #selector(hideReplay))
        closeReplayBtn.bezelStyle = .inline
        closeReplayBtn.font = KestrelTheme.uiFont(size: 10.5)

        let replayActions = NSStackView(views: [copyBtn, closeReplayBtn])
        replayActions.spacing = 6

        let replayHeader = NSStackView(views: [replayHead, replayActions])
        replayHeader.orientation = .horizontal
        replayHeader.distribution = .equalSpacing
        replayHeader.translatesAutoresizingMaskIntoConstraints = false

        replayText.font = KestrelTheme.monoFont(size: 10)
        replayText.textColor = KestrelTheme.inkMuted
        replayText.maximumNumberOfLines = 6
        replayText.lineBreakMode = .byTruncatingTail
        replayText.translatesAutoresizingMaskIntoConstraints = false

        replayPanel.addSubview(replayHeader)
        replayPanel.addSubview(replayText)
        NSLayoutConstraint.activate([
            replayHeader.topAnchor.constraint(equalTo: replayPanel.topAnchor, constant: 6),
            replayHeader.leadingAnchor.constraint(equalTo: replayPanel.leadingAnchor, constant: 8),
            replayHeader.trailingAnchor.constraint(equalTo: replayPanel.trailingAnchor, constant: -8),
            replayText.topAnchor.constraint(equalTo: replayHeader.bottomAnchor, constant: 4),
            replayText.leadingAnchor.constraint(equalTo: replayPanel.leadingAnchor, constant: 8),
            replayText.trailingAnchor.constraint(equalTo: replayPanel.trailingAnchor, constant: -8),
            replayText.bottomAnchor.constraint(lessThanOrEqualTo: replayPanel.bottomAnchor, constant: -6),
        ])

        let verifyBtn = NSButton(title: "Verify", target: self, action: #selector(verifyTapped))
        verifyBtn.bezelStyle = .rounded
        verifyBtn.font = KestrelTheme.uiFont(size: 11.5)

        let exportBtn = NSButton(title: "Export", target: self, action: #selector(exportTapped))
        exportBtn.bezelStyle = .rounded
        exportBtn.font = KestrelTheme.uiFont(size: 11.5)

        let killBtn = NSButton(title: "Kill all", target: self, action: #selector(killTapped))
        killBtn.bezelStyle = .rounded
        killBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .semibold)
        killBtn.contentTintColor = KestrelTheme.danger

        let actionRow = NSStackView(views: [verifyBtn, exportBtn, killBtn])
        actionRow.orientation = .horizontal
        actionRow.spacing = 6

        handoffTopConstraint = handoffBanner.topAnchor.constraint(equalTo: livePreview.bottomAnchor, constant: 0)
        handoffHeightConstraint = handoffBanner.heightAnchor.constraint(equalToConstant: 0)
        replayHeightConstraint = replayPanel.heightAnchor.constraint(equalToConstant: 0)
        cdpTopConstraint = cdpCard.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 0)
        cdpHeightConstraint = cdpCard.heightAnchor.constraint(equalToConstant: 0)

        cdpCard.wantsLayer = true
        cdpCard.layer?.backgroundColor = KestrelTheme.surface.cgColor
        cdpCard.layer?.cornerRadius = 6
        cdpCard.layer?.borderWidth = 1
        cdpCard.layer?.borderColor = KestrelTheme.hairline.cgColor
        cdpCard.clipsToBounds = true
        cdpCard.isHidden = true

        cdpBadge.font = KestrelTheme.monoFont(size: 10.2, weight: .semibold)
        cdpBadge.textColor = KestrelTheme.ink

        cdpDetailLabel.font = KestrelTheme.monoFont(size: 9.6)
        cdpDetailLabel.textColor = KestrelTheme.inkMuted
        cdpDetailLabel.maximumNumberOfLines = 2
        cdpDetailLabel.lineBreakMode = .byTruncatingMiddle

        cdpPrimaryBtn.bezelStyle = .rounded
        cdpPrimaryBtn.controlSize = .small
        cdpPrimaryBtn.font = KestrelTheme.uiFont(size: 10.5, weight: .medium)
        cdpPrimaryBtn.target = self
        cdpPrimaryBtn.action = #selector(cdpPrimaryTapped)

        cdpCopyPWBtn.bezelStyle = .inline
        cdpCopyPWBtn.font = KestrelTheme.uiFont(size: 10)
        cdpCopyPWBtn.target = self
        cdpCopyPWBtn.action = #selector(copyPlaywrightSnippet)

        cdpCopyPPBtn.bezelStyle = .inline
        cdpCopyPPBtn.font = KestrelTheme.uiFont(size: 10)
        cdpCopyPPBtn.target = self
        cdpCopyPPBtn.action = #selector(copyPuppeteerSnippet)

        let cdpHeader = NSStackView(views: [cdpBadge, cdpPrimaryBtn])
        cdpHeader.orientation = .horizontal
        cdpHeader.distribution = .equalSpacing
        cdpHeader.translatesAutoresizingMaskIntoConstraints = false

        let cdpCopyRow = NSStackView(views: [cdpCopyPWBtn, cdpCopyPPBtn])
        cdpCopyRow.orientation = .horizontal
        cdpCopyRow.spacing = 8
        cdpCopyRow.translatesAutoresizingMaskIntoConstraints = false

        cdpDetailLabel.translatesAutoresizingMaskIntoConstraints = false
        cdpCard.addSubview(cdpHeader)
        cdpCard.addSubview(cdpDetailLabel)
        cdpCard.addSubview(cdpCopyRow)
        NSLayoutConstraint.activate([
            cdpHeader.topAnchor.constraint(equalTo: cdpCard.topAnchor, constant: 7),
            cdpHeader.leadingAnchor.constraint(equalTo: cdpCard.leadingAnchor, constant: 8),
            cdpHeader.trailingAnchor.constraint(equalTo: cdpCard.trailingAnchor, constant: -8),
            cdpDetailLabel.topAnchor.constraint(equalTo: cdpHeader.bottomAnchor, constant: 4),
            cdpDetailLabel.leadingAnchor.constraint(equalTo: cdpCard.leadingAnchor, constant: 8),
            cdpDetailLabel.trailingAnchor.constraint(equalTo: cdpCard.trailingAnchor, constant: -8),
            cdpCopyRow.topAnchor.constraint(equalTo: cdpDetailLabel.bottomAnchor, constant: 4),
            cdpCopyRow.leadingAnchor.constraint(equalTo: cdpCard.leadingAnchor, constant: 8),
            cdpCopyRow.bottomAnchor.constraint(lessThanOrEqualTo: cdpCard.bottomAnchor, constant: -6),
        ])

        [border, headerRow, livePreview, handoffBanner, summaryLabel, accessSummaryLabel, tokenBar, modeControl, filterControl, cdpCard, scroll, emptyLabel, replayPanel, actionRow].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview($0)
        }

        NSLayoutConstraint.activate([
            border.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            border.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            border.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            border.widthAnchor.constraint(equalToConstant: 1),

            headerRow.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: 46),
            headerRow.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 12),
            headerRow.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -12),

            livePreview.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 8),
            livePreview.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            livePreview.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            handoffTopConstraint,
            handoffBanner.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            handoffBanner.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            handoffHeightConstraint,

            summaryLabel.topAnchor.constraint(equalTo: handoffBanner.bottomAnchor, constant: 8),
            summaryLabel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            summaryLabel.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            accessSummaryLabel.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 2),
            accessSummaryLabel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            accessSummaryLabel.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            tokenBar.topAnchor.constraint(equalTo: accessSummaryLabel.bottomAnchor, constant: 4),
            tokenBar.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            tokenBar.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            modeControl.topAnchor.constraint(equalTo: tokenBar.bottomAnchor, constant: 8),
            modeControl.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            modeControl.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            filterControl.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 6),
            filterControl.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            filterControl.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            cdpTopConstraint,
            cdpCard.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            cdpCard.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            cdpHeightConstraint,

            scroll.topAnchor.constraint(equalTo: cdpCard.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: replayPanel.topAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -24),

            replayPanel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            replayPanel.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            replayPanel.bottomAnchor.constraint(equalTo: actionRow.topAnchor, constant: -8),
            replayHeightConstraint,

            actionRow.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            actionRow.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            actionRow.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -12),
        ])
    }

    func reload() {
        let events = store.agentEvents
        let tokenEvents = events.filter { $0.tokensUsed > 0 }
        let totalTokens = tokenEvents.reduce(0) { $0 + $1.tokensUsed }
        let visionEstimate = tokenEvents.count * 1500
        let savedTokens = max(0, visionEstimate - totalTokens)
        let blocked = events.reduce(0) { $0 + ($1.status == "blocked" ? 1 : 0) }
        let pct = visionEstimate > 0 ? Double(savedTokens) / Double(visionEstimate) * 100.0 : 92.0
        tokenBar.doubleValue = min(100, max(0, pct))
        summaryLabel.stringValue = "\(events.count) ev · \(blocked) blk · \(savedTokens) tok saved"
        accessSummaryLabel.stringValue = store.currentRunAccess.formattedSummary

        if let idx = AgentPolicy.allCases.firstIndex(of: store.activeSpace.policy) {
            policyButton.selectItem(at: idx)
        }
        if let h = store.activeHandoff, h.status == .waiting {
            handoffReasonLabel.stringValue = h.reason
            handoffBanner.isHidden = false
            handoffTopConstraint.constant = 8
            handoffHeightConstraint.constant = 92
        } else {
            handoffBanner.isHidden = true
            handoffTopConstraint.constant = 0
            handoffHeightConstraint.constant = 0
        }
        applyFilter(cachedEvents: events)
    }

    private func applyFilter(cachedEvents: [AgentEventRecord]? = nil) {
        let mode = modeControl.selectedSegment
        filterControl.isHidden = (mode != 0)
        if mode == 2 {
            cdpCard.isHidden = false
            cdpTopConstraint.constant = 6
            cdpHeightConstraint.constant = 84
            refreshCdpCard()
        } else {
            cdpCard.isHidden = true
            cdpTopConstraint.constant = mode == 0 ? 28 : 0
            cdpHeightConstraint.constant = 0
        }
        switch mode {
        case 1:
            displayedNetwork = store.networkLog
            emptyLabel.stringValue = "No intercepted network events yet."
            emptyLabel.isHidden = !displayedNetwork.isEmpty
        case 2:
            displayedWorkers = store.workerRuns
            emptyLabel.stringValue = "Run the 5-worker pool to inspect runs."
            emptyLabel.isHidden = !displayedWorkers.isEmpty
        default:
            let events = cachedEvents ?? store.agentEvents
            switch filterControl.selectedSegment {
            case 1: displayedEvents = events.filter { $0.status == "blocked" }
            case 2: displayedEvents = events.filter { $0.actor == "hitl" || $0.owaspID == "ASI09" }
            default: displayedEvents = events
            }
            emptyLabel.stringValue = filterControl.selectedSegment == 0 ? "No agent activity recorded yet." : "No matching events for this filter."
            emptyLabel.isHidden = !displayedEvents.isEmpty
        }
        tableView.reloadData()
    }

    private func refreshCdpCard() {
        let running = isCDPRunning?() ?? false
        let port = cdpPortProvider?() ?? 9222
        let endpoint = "ws://127.0.0.1:\(port)/devtools/browser"
        if running {
            cdpBadge.stringValue = "Kestrel CDP · live"
            cdpBadge.textColor = KestrelTheme.accent
            cdpDetailLabel.stringValue = endpoint
            cdpPrimaryBtn.title = "Stop"
            cdpCopyPWBtn.isHidden = false
            cdpCopyPPBtn.isHidden = false
        } else {
            cdpBadge.stringValue = "Kestrel CDP · ready"
            cdpBadge.textColor = KestrelTheme.ink
            cdpDetailLabel.stringValue = "Native WKWebView CDP (no external install)."
            cdpPrimaryBtn.title = "Start CDP"
            cdpCopyPWBtn.isHidden = true
            cdpCopyPPBtn.isHidden = true
        }
    }

    @objc private func cdpPrimaryTapped() {
        _ = onToggleCDP?()
        refreshCdpCard()
    }

    @objc private func copyPlaywrightSnippet() {
        let port = cdpPortProvider?() ?? 9222
        let snippet = """
        import { chromium } from 'playwright';
        const browser = await chromium.connectOverCDP('ws://127.0.0.1:\(port)/devtools/browser');
        const page = browser.contexts()[0]?.pages()[0] ?? await browser.newPage();
        await page.goto('https://example.com');
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snippet, forType: .string)
        store.recordEvent(actor: "cdp", action: "copy_snippet", target: "playwright", status: "ok", detail: "Copied Kestrel Playwright CDP snippet", tokens: 0, owasp: nil)
    }

    @objc private func copyPuppeteerSnippet() {
        let port = cdpPortProvider?() ?? 9222
        let snippet = """
        import puppeteer from 'puppeteer';
        const browser = await puppeteer.connect({ browserWSEndpoint: 'ws://127.0.0.1:\(port)/devtools/browser' });
        const page = (await browser.pages())[0] ?? await browser.newPage();
        await page.goto('https://example.com');
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snippet, forType: .string)
        store.recordEvent(actor: "cdp", action: "copy_snippet", target: "puppeteer", status: "ok", detail: "Copied Kestrel Puppeteer CDP snippet", tokens: 0, owasp: nil)
    }

    @objc private func modeChanged() { hideReplay(); applyFilter() }
    @objc private func filterChanged() { applyFilter() }
    @objc private func policyChanged() {
        let idx = policyButton.indexOfSelectedItem
        guard idx >= 0 && idx < AgentPolicy.allCases.count else { return }
        store.setActivePolicy(AgentPolicy.allCases[idx])
    }
    @objc private func verifyTapped() { onVerifyAudit?() }
    @objc private func exportTapped() { onExportAudit?() }
    @objc private func killTapped() { onKillAll?() }
    @objc private func handoffResolveTapped() {
        guard let id = store.activeHandoff?.id else { return }
        store.resolveHandoff(id: id, cancelled: false)
    }
    @objc private func handoffCancelTapped() {
        guard let id = store.activeHandoff?.id else { return }
        store.resolveHandoff(id: id, cancelled: true)
    }

    @objc private func hideReplay() {
        replayHeightConstraint.constant = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            contentContainer.layoutSubtreeIfNeeded()
        }
    }

    @objc private func copyReplay() {
        guard !selectedReplayJSON.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedReplayJSON, forType: .string)
    }

    nonisolated static func encodeReplayJSON(_ payload: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    @objc private func selectEventRow() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard row >= 0 else { return }
        if modeControl.selectedSegment == 0, row < displayedEvents.count {
            let ev = displayedEvents[row]
            replayText.stringValue = """
            \(KestrelCoreBridge.isoTimestamp(ev.timestamp)) · \(ev.status)\(ev.owaspID.map { " (\($0))" } ?? "")
            target: \(ev.target)
            detail: \(ev.detail)
            """
            selectedReplayJSON = Self.encodeReplayJSON([
                "actor": ev.actor,
                "action": ev.action,
                "target": ev.target,
                "status": ev.status,
                "detail": ev.detail,
            ])
            replayHeightConstraint.constant = 98
        } else if modeControl.selectedSegment == 1, row < displayedNetwork.count {
            let n = displayedNetwork[row]
            replayText.stringValue = """
            \(n.method) · \(n.status) · \(n.source)
            url: \(n.url)
            rule: \(n.detail)
            """
            selectedReplayJSON = Self.encodeReplayJSON([
                "url": n.url,
                "status": n.status,
                "source": n.source,
                "detail": n.detail,
            ])
            replayHeightConstraint.constant = 98
        } else if modeControl.selectedSegment == 2, row < displayedWorkers.count {
            let w = displayedWorkers[row]
            replayText.stringValue = """
            \(w.urlCount) URLs · \(w.wallTimeMs) ms
            ok: \(w.zeroPaintOk) · promoted: \(w.visualPromoted) · blocked: \(w.blockedCount)
            tokens est: \(w.totalTokens)
            """
            selectedReplayJSON = Self.encodeReplayJSON([
                "urls": w.urlCount,
                "ok": w.zeroPaintOk,
                "promoted": w.visualPromoted,
                "blocked": w.blockedCount,
                "ms": w.wallTimeMs,
            ])
            replayHeightConstraint.constant = 92
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            contentContainer.layoutSubtreeIfNeeded()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        switch modeControl.selectedSegment {
        case 1: return displayedNetwork.count
        case 2: return displayedWorkers.count
        default: return displayedEvents.count
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSView()
        let titleText: String
        let badgeText: String
        let detailText: String
        let isBad: Bool

        if modeControl.selectedSegment == 1 {
            let n = displayedNetwork[row]
            titleText = "\(n.method) · \(n.source)"
            badgeText = n.status
            detailText = n.url
            isBad = n.status == "blocked"
        } else if modeControl.selectedSegment == 2 {
            let w = displayedWorkers[row]
            titleText = "Pool run · \(w.urlCount) URLs"
            badgeText = "\(w.wallTimeMs) ms"
            detailText = "\(w.zeroPaintOk) ok · \(w.visualPromoted) promoted · \(w.blockedCount) blocked"
            isBad = w.blockedCount > 0 && w.zeroPaintOk == 0
        } else {
            let ev = displayedEvents[row]
            titleText = "\(ev.actor) · \(ev.action)"
            badgeText = ev.owaspID ?? ev.status
            detailText = ev.detail
            isBad = ev.status == "blocked"
        }

        let title = NSTextField(labelWithString: titleText)
        title.font = KestrelTheme.uiFont(size: 11.8, weight: .semibold)
        title.textColor = isBad ? KestrelTheme.danger : KestrelTheme.ink

        let badge = NSTextField(labelWithString: badgeText)
        badge.font = KestrelTheme.monoFont(size: 9.8, weight: .medium)
        badge.textColor = isBad ? KestrelTheme.danger : KestrelTheme.accent

        let detail = NSTextField(labelWithString: detailText)
        detail.font = KestrelTheme.uiFont(size: 10.8)
        detail.textColor = KestrelTheme.inkMuted
        detail.lineBreakMode = .byTruncatingMiddle

        [title, badge, detail].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview($0)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
            title.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -6),
            badge.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            badge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
        ])
        return cell
    }
}
