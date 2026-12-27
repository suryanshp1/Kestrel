import AppKit

/// Pure sizing & snap-to-collapse rules for the resizable tab/space sidebar.
enum SidebarResizePolicy {
    nonisolated static let persistenceKey = "kestrel.sidebarWidth"
    nonisolated static let defaultWidth: CGFloat = 232
    nonisolated static let minWidth: CGFloat = 176
    nonisolated static let maxWidth: CGFloat = 360
    nonisolated static let collapseThreshold: CGFloat = 112
    nonisolated static let minViewportWidth: CGFloat = 520

    enum DragResult: Equatable, Sendable {
        case expanded(CGFloat)
        case collapsed
    }

    nonisolated static func effectiveMaxWidth(windowWidth: CGFloat, reservedTrailingWidth: CGFloat = 0) -> CGFloat {
        let available = windowWidth - reservedTrailingWidth - minViewportWidth
        return max(minWidth, min(maxWidth, available))
    }

    nonisolated static func resolveDrag(
        proposedWidth: CGFloat,
        windowWidth: CGFloat,
        reservedTrailingWidth: CGFloat = 0
    ) -> DragResult {
        if proposedWidth < collapseThreshold {
            return .collapsed
        }
        let maxW = effectiveMaxWidth(windowWidth: windowWidth, reservedTrailingWidth: reservedTrailingWidth)
        let clamped = max(minWidth, min(maxW, proposedWidth.rounded()))
        return .expanded(clamped)
    }

    nonisolated static func clampPersistedWidth(_ stored: Double) -> CGFloat {
        guard stored.isFinite, stored > 0 else { return defaultWidth }
        return max(minWidth, min(maxWidth, CGFloat(stored).rounded()))
    }
}

/// Reusable borderless icon button with subtle hover pill and press-down feedback.
@MainActor
final class HoverPillButton: NSButton {
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    var hoverCornerRadius: CGFloat = 6
    var horizontalPadding: CGFloat = 0

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        guard horizontalPadding > 0, base.width != NSView.noIntrinsicMetric else { return base }
        return NSSize(width: base.width + horizontalPadding * 2, height: base.height)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isBordered = false
        layer?.cornerRadius = hoverCornerRadius
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingAreaRef = ta
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updatePill(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updatePill(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        updatePill(animated: false)
        super.mouseDown(with: event)
        isPressed = false
        updatePill(animated: true)
    }

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.36
            if !isEnabled { isHovered = false; isPressed = false }
            updatePill(animated: false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePill(animated: false)
    }

    private func updatePill(animated: Bool) {
        let color: NSColor
        if !isEnabled {
            color = .clear
        } else if isPressed {
            color = KestrelTheme.ink.withAlphaComponent(0.11)
        } else if isHovered {
            color = KestrelTheme.ink.withAlphaComponent(0.065)
        } else {
            color = .clear
        }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                self.layer?.backgroundColor = color.cgColor
            }
        } else {
            layer?.backgroundColor = color.cgColor
        }
    }
}

/// Interactive vertical divider handle between the tab/space sidebar and the browser viewport.
/// Reveals a subtle forest-slate accent rule on hover/drag; double-click resets to default width.
@MainActor
final class SidebarResizeHandleView: NSView {
    private let indicatorLine = NSView()
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isDragging = false
    private var hasPushedCursor = false

    var onDragWidth: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?
    var onDoubleClickReset: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Resize sidebar")

        indicatorLine.wantsLayer = true
        indicatorLine.layer?.cornerRadius = 1
        indicatorLine.layer?.backgroundColor = KestrelTheme.accent.cgColor
        indicatorLine.alphaValue = 0
        indicatorLine.translatesAutoresizingMaskIntoConstraints = false
        addSubview(indicatorLine)

        NSLayoutConstraint.activate([
            indicatorLine.centerXAnchor.constraint(equalTo: centerXAnchor),
            indicatorLine.topAnchor.constraint(equalTo: topAnchor),
            indicatorLine.bottomAnchor.constraint(equalTo: bottomAnchor),
            indicatorLine.widthAnchor.constraint(equalToConstant: 2),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingAreaRef = ta
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateIndicator()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateIndicator()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClickReset?()
            return
        }
        isDragging = true
        updateIndicator()
        if !hasPushedCursor {
            NSCursor.resizeLeftRight.push()
            hasPushedCursor = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        onDragWidth?(max(0, event.locationInWindow.x))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        if hasPushedCursor {
            NSCursor.pop()
            hasPushedCursor = false
        }
        updateIndicator()
        onDragEnded?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        indicatorLine.layer?.backgroundColor = KestrelTheme.accent.cgColor
    }

    func refreshTheme() {
        indicatorLine.layer?.backgroundColor = KestrelTheme.accent.cgColor
    }

    private func updateIndicator() {
        let target: CGFloat = isDragging ? 0.95 : (isHovered ? 0.55 : 0.0)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = isDragging ? 0.06 : 0.14
            indicatorLine.animator().alphaValue = target
        }
    }
}

/// Clean vertical sidebar designed for Chrome, Safari, Brave, and Edge switchers:
/// single Profile dropdown (zero truncated pills), collapsible Pinned row (hidden when empty),
/// SF Symbol status glyphs, hover-reveal close buttons, middle-click close, and calm two-item footer.
@MainActor
final class SidebarView: NSView {
    static let tabDragPasteboardType = NSPasteboard.PasteboardType("dev.kestrel.browser.tab-id")

    nonisolated static func resolvedDropDestination(dropSlot: Int, sourceIndex: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let clampedSlot = max(0, min(count, dropSlot))
        let adjusted = clampedSlot > sourceIndex ? clampedSlot - 1 : clampedSlot
        return max(0, min(count - 1, adjusted))
    }

    nonisolated static func dropSlot(y: CGFloat, rowFrames: [CGRect]) -> Int {
        guard !rowFrames.isEmpty else { return 0 }
        for (idx, frame) in rowFrames.enumerated() where y < frame.midY {
            return idx
        }
        return rowFrames.count
    }

    nonisolated static func dropIndicatorY(slot: Int, rowFrames: [CGRect]) -> CGFloat? {
        guard !rowFrames.isEmpty else { return nil }
        if slot <= 0 {
            return max(0, rowFrames[0].minY - 1)
        } else if slot >= rowFrames.count {
            return rowFrames[rowFrames.count - 1].maxY + 1
        } else {
            let prevMax = rowFrames[slot - 1].maxY
            let nextMin = rowFrames[slot].minY
            return ((prevMax + nextMin) * 0.5).rounded()
        }
    }

    nonisolated static let tabRowHeight: CGFloat = 30
    nonisolated static let tabRowSpacing: CGFloat = 2
    nonisolated static let newTabRowHeight: CGFloat = 30
    nonisolated static let newTabTopGap: CGFloat = 4
    nonisolated static let stickyChromeHeight: CGFloat = 1 + 6 + newTabRowHeight + 6

    nonisolated static let pinnedTileSpacing: CGFloat = 5
    nonisolated static let pinnedOverflowSlotWidth: CGFloat = 32

    /// Reserves a dedicated trailing gutter for macOS vertical scrollbars so overlay or legacy
    /// scrollers never cover a tab row's close (`×`) button.
    nonisolated static func tabListTrailingInset(
        compact: Bool,
        scrollerStyle: NSScroller.Style,
        isOverflowing: Bool
    ) -> CGFloat {
        guard isOverflowing else {
            return compact ? 5 : 8
        }
        switch scrollerStyle {
        case .overlay:
            return compact ? 15 : 17
        case .legacy:
            return compact ? 4 : 6
        @unknown default:
            return compact ? 15 : 17
        }
    }

    nonisolated static func shouldPinNewTabButton(tabCount: Int, availableHeight: CGFloat) -> Bool {
        guard tabCount > 0, availableHeight > 0 else { return false }
        let stackHeight = CGFloat(tabCount) * tabRowHeight + CGFloat(max(0, tabCount - 1)) * tabRowSpacing
        let requiredInlineHeight = 4 + stackHeight + newTabTopGap + newTabRowHeight + 6
        return requiredInlineHeight > availableHeight
    }

    nonisolated static func pinnedOverflowCount(tileWidths: [CGFloat], spacing: CGFloat = pinnedTileSpacing, availableWidth: CGFloat) -> Int {
        guard !tileWidths.isEmpty, availableWidth > 0 else { return 0 }
        var usedWidth: CGFloat = 0
        var visibleCount = 0
        for (idx, w) in tileWidths.enumerated() {
            let needed = (idx == 0 ? 0 : spacing) + max(0, w)
            if usedWidth + needed <= availableWidth + 0.5 {
                usedWidth += needed
                visibleCount += 1
            } else {
                break
            }
        }
        return max(0, tileWidths.count - visibleCount)
    }

    nonisolated static func validatedClipboardWebURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096 else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    private let store: BrowserStore
    private let tabCountLabel = NSTextField(labelWithString: "")
    private let profileContainer = ProfileSwitcherContainerView()
    private let profilePopup = NSPopUpButton()
    private let profileChevron = PassThroughImageView()
    private let privateBadge = NSView()
    private let pinnedRow = NSView()
    private let pinnedScroll = NSScrollView()
    private let pinnedStack = NSStackView()
    private let pinnedOverflowBtn = HoverPillButton()
    private let listDivider = NSBox()
    private var pinnedHeightConstraint: NSLayoutConstraint!
    private var pinnedTopConstraint: NSLayoutConstraint!
    private var pinnedOverflowWidthConstraint: NSLayoutConstraint!
    private var pinnedOverflowGapConstraint: NSLayoutConstraint!
    private var dividerTopConstraint: NSLayoutConstraint!
    private var isPinnedOverflowVisible = false
    private var pinnedTileWidths: [CGFloat] = []
    private var pinnedTabsSnapshot: [BrowserTabModel] = []
    private var topRowLeadingConstraint: NSLayoutConstraint!
    private var topRowTrailingConstraint: NSLayoutConstraint!
    private var tabsStackLeadingConstraint: NSLayoutConstraint!
    private var tabsStackTrailingConstraint: NSLayoutConstraint!
    private var inlineNewTabLeadingConstraint: NSLayoutConstraint!
    private var inlineNewTabTrailingConstraint: NSLayoutConstraint!
    private var inlineNewTabTopConstraint: NSLayoutConstraint!
    private var inlineNewTabHeightConstraint: NSLayoutConstraint!
    private var stickyHeightConstraint: NSLayoutConstraint!
    private var stickyLeadingConstraint: NSLayoutConstraint!
    private var stickyTrailingConstraint: NSLayoutConstraint!
    private let scroll = NSScrollView()
    private let tabsStack = NSStackView()
    private let tabsDropContainer = TabListDropContainerView()
    private let inlineNewTabRow = NewTabRowView()
    private let stickyNewTabContainer = NSView()
    private let stickyNewTabRow = NewTabRowView()
    private let shieldFooterBtn = HoverPillButton()
    private let settingsBtn = HoverPillButton()
    private var isStickyNewTabActive = false
    private var lastRenderSignature = ""
    private var profileSpaceIDs: [UUID] = []
    private var currentSidebarWidth: CGFloat = SidebarResizePolicy.defaultWidth

    var onSelectTab: ((UUID) -> Void)?
    var onCloseTab: ((UUID) -> Void)?
    var onMoveTab: ((UUID, Int) -> Void)?
    var onToggleMute: ((UUID) -> Void)?
    var onPauseAllMedia: ((UUID) -> Void)?
    var onNewTab: (() -> Void)?
    var onOpenURLInNewTab: ((String) -> Void)?
    var onReopenClosedTab: (() -> Void)?
    var onNewPrivateWindow: (() -> Void)?
    var onOpenCommandPalette: (() -> Void)?
    var onNewSpace: (() -> Void)?
    var onEditSpace: ((SpaceModel) -> Void)?
    var onSwitchSpace: ((UUID) -> Void)?
    var onOpenDashboard: ((String) -> Void)?

    init(store: BrowserStore) {
        self.store = store
        super.init(frame: .zero)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func refreshTheme() {
        layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        profileContainer.refreshTheme()
        profileChevron.contentTintColor = KestrelTheme.inkMuted
        privateBadge.layer?.backgroundColor = KestrelTheme.surface.cgColor
        privateBadge.layer?.borderColor = KestrelTheme.hairline.cgColor
        pinnedOverflowBtn.layer?.backgroundColor = KestrelTheme.surface.withAlphaComponent(0.7).cgColor
        pinnedOverflowBtn.layer?.borderColor = KestrelTheme.hairline.cgColor
        pinnedOverflowBtn.contentTintColor = KestrelTheme.inkMuted
        inlineNewTabRow.refreshTheme()
        stickyNewTabRow.refreshTheme()
        tabsDropContainer.refreshTheme()
        lastRenderSignature = ""
        reload()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTheme()
    }

    override func layout() {
        super.layout()
        updatePinnedOverflow()
        updateNewTabPlacement()
        updateTabListInsets()
    }

    private func buildUI() {
        wantsLayer = true
        layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        clipsToBounds = true

        let rightLine = NSBox()
        rightLine.boxType = .separator
        rightLine.translatesAutoresizingMaskIntoConstraints = false

        let brand = NSTextField(labelWithString: "Kestrel")
        brand.font = KestrelTheme.uiFont(size: 13.5, weight: .semibold)
        brand.textColor = KestrelTheme.ink

        tabCountLabel.font = KestrelTheme.monoFont(size: 10.5, weight: .medium)
        tabCountLabel.textColor = KestrelTheme.inkMuted
        tabCountLabel.alphaValue = 0.72
        tabCountLabel.setContentHuggingPriority(.required, for: .horizontal)
        tabCountLabel.isHidden = true

        let brandGroup = NSStackView(views: [brand, tabCountLabel])
        brandGroup.orientation = .horizontal
        brandGroup.alignment = .firstBaseline
        brandGroup.spacing = 6

        let searchBtn = HoverPillButton()
        searchBtn.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Quick Search & Commands")
        searchBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        searchBtn.contentTintColor = KestrelTheme.inkMuted
        searchBtn.toolTip = "Quick Search & Commands (⌘K)"
        searchBtn.target = self
        searchBtn.action = #selector(searchTapped)
        searchBtn.translatesAutoresizingMaskIntoConstraints = false
        searchBtn.widthAnchor.constraint(equalToConstant: 24).isActive = true
        searchBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let topRow = NSStackView(views: [brandGroup, searchBtn])
        topRow.orientation = .horizontal
        topRow.distribution = .equalSpacing
        topRow.alignment = .centerY
        topRow.translatesAutoresizingMaskIntoConstraints = false

        profileContainer.translatesAutoresizingMaskIntoConstraints = false
        profileContainer.isHidden = store.isPrivate

        profilePopup.isBordered = false
        profilePopup.font = KestrelTheme.uiFont(size: 12, weight: .medium)
        profilePopup.toolTip = "Switch profile or customize cookies, proxy, and safety rules"
        profilePopup.target = self
        profilePopup.action = #selector(profilePopupChanged)
        profilePopup.translatesAutoresizingMaskIntoConstraints = false

        profileChevron.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        profileChevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        profileChevron.contentTintColor = KestrelTheme.inkMuted
        profileChevron.translatesAutoresizingMaskIntoConstraints = false

        profileContainer.addSubview(profilePopup)
        profileContainer.addSubview(profileChevron)
        NSLayoutConstraint.activate([
            profilePopup.leadingAnchor.constraint(equalTo: profileContainer.leadingAnchor, constant: 4),
            profilePopup.trailingAnchor.constraint(equalTo: profileContainer.trailingAnchor, constant: -20),
            profilePopup.topAnchor.constraint(equalTo: profileContainer.topAnchor),
            profilePopup.bottomAnchor.constraint(equalTo: profileContainer.bottomAnchor),

            profileChevron.trailingAnchor.constraint(equalTo: profileContainer.trailingAnchor, constant: -8),
            profileChevron.centerYAnchor.constraint(equalTo: profileContainer.centerYAnchor),
            profileChevron.widthAnchor.constraint(equalToConstant: 11),
            profileChevron.heightAnchor.constraint(equalToConstant: 11),
        ])

        privateBadge.wantsLayer = true
        privateBadge.layer?.cornerRadius = 6
        privateBadge.layer?.backgroundColor = KestrelTheme.surface.cgColor
        privateBadge.layer?.borderWidth = 1
        privateBadge.layer?.borderColor = KestrelTheme.hairline.cgColor
        privateBadge.translatesAutoresizingMaskIntoConstraints = false
        privateBadge.isHidden = !store.isPrivate

        let privIcon = NSImageView(image: NSImage(systemSymbolName: "eye.slash.fill", accessibilityDescription: "Private Browsing")!)
        privIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        privIcon.contentTintColor = KestrelTheme.accent
        privIcon.translatesAutoresizingMaskIntoConstraints = false

        let privLabel = NSTextField(labelWithString: "Private Browsing")
        privLabel.font = KestrelTheme.uiFont(size: 11.5, weight: .semibold)
        privLabel.textColor = KestrelTheme.ink
        privLabel.translatesAutoresizingMaskIntoConstraints = false

        privateBadge.addSubview(privIcon)
        privateBadge.addSubview(privLabel)
        NSLayoutConstraint.activate([
            privIcon.leadingAnchor.constraint(equalTo: privateBadge.leadingAnchor, constant: 9),
            privIcon.centerYAnchor.constraint(equalTo: privateBadge.centerYAnchor),
            privLabel.leadingAnchor.constraint(equalTo: privIcon.trailingAnchor, constant: 6),
            privLabel.centerYAnchor.constraint(equalTo: privateBadge.centerYAnchor),
            privLabel.trailingAnchor.constraint(lessThanOrEqualTo: privateBadge.trailingAnchor, constant: -8),
        ])

        pinnedStack.orientation = .horizontal
        pinnedStack.spacing = Self.pinnedTileSpacing
        pinnedStack.alignment = .centerY
        pinnedStack.translatesAutoresizingMaskIntoConstraints = false

        pinnedScroll.documentView = pinnedStack
        pinnedScroll.hasHorizontalScroller = false
        pinnedScroll.hasVerticalScroller = false
        pinnedScroll.drawsBackground = false
        pinnedScroll.translatesAutoresizingMaskIntoConstraints = false
        pinnedStack.heightAnchor.constraint(equalTo: pinnedScroll.heightAnchor).isActive = true

        pinnedOverflowBtn.hoverCornerRadius = 6
        pinnedOverflowBtn.font = KestrelTheme.monoFont(size: 9.5, weight: .medium)
        pinnedOverflowBtn.contentTintColor = KestrelTheme.inkMuted
        pinnedOverflowBtn.layer?.backgroundColor = KestrelTheme.surface.withAlphaComponent(0.7).cgColor
        pinnedOverflowBtn.layer?.borderWidth = 1
        pinnedOverflowBtn.layer?.borderColor = KestrelTheme.hairline.cgColor
        pinnedOverflowBtn.target = self
        pinnedOverflowBtn.action = #selector(showPinnedOverflowMenu)
        pinnedOverflowBtn.isHidden = true
        pinnedOverflowBtn.translatesAutoresizingMaskIntoConstraints = false

        pinnedRow.translatesAutoresizingMaskIntoConstraints = false
        pinnedRow.isHidden = true
        pinnedRow.addSubview(pinnedScroll)
        pinnedRow.addSubview(pinnedOverflowBtn)
        pinnedOverflowWidthConstraint = pinnedOverflowBtn.widthAnchor.constraint(equalToConstant: 0)
        pinnedOverflowGapConstraint = pinnedOverflowBtn.leadingAnchor.constraint(equalTo: pinnedScroll.trailingAnchor, constant: 0)
        NSLayoutConstraint.activate([
            pinnedScroll.leadingAnchor.constraint(equalTo: pinnedRow.leadingAnchor),
            pinnedScroll.topAnchor.constraint(equalTo: pinnedRow.topAnchor),
            pinnedScroll.bottomAnchor.constraint(equalTo: pinnedRow.bottomAnchor),

            pinnedOverflowGapConstraint,
            pinnedOverflowBtn.trailingAnchor.constraint(equalTo: pinnedRow.trailingAnchor),
            pinnedOverflowBtn.centerYAnchor.constraint(equalTo: pinnedRow.centerYAnchor),
            pinnedOverflowBtn.heightAnchor.constraint(equalToConstant: 28),
            pinnedOverflowWidthConstraint,
        ])

        listDivider.boxType = .separator
        listDivider.translatesAutoresizingMaskIntoConstraints = false

        tabsStack.orientation = .vertical
        tabsStack.alignment = .leading
        tabsStack.spacing = Self.tabRowSpacing
        tabsStack.translatesAutoresizingMaskIntoConstraints = false

        configureNewTabRow(inlineNewTabRow)
        configureNewTabRow(stickyNewTabRow)

        tabsDropContainer.translatesAutoresizingMaskIntoConstraints = false
        tabsDropContainer.attach(tabsStack: tabsStack)
        tabsDropContainer.activeTabIDsProvider = { [weak self] in
            self?.store.tabsInActiveSpace.map(\.id) ?? []
        }
        tabsDropContainer.onMoveTab = { [weak self] id, destIdx in
            self?.onMoveTab?(id, destIdx)
        }
        tabsDropContainer.onEmptyAreaDoubleClick = { [weak self] in
            self?.onNewTab?()
        }
        tabsDropContainer.addSubview(tabsStack)
        tabsDropContainer.addSubview(inlineNewTabRow)
        tabsDropContainer.bringDropIndicatorToFront()

        inlineNewTabTopConstraint = inlineNewTabRow.topAnchor.constraint(equalTo: tabsStack.bottomAnchor, constant: Self.newTabTopGap)
        inlineNewTabHeightConstraint = inlineNewTabRow.heightAnchor.constraint(equalToConstant: Self.newTabRowHeight)
        tabsStackLeadingConstraint = tabsStack.leadingAnchor.constraint(equalTo: tabsDropContainer.leadingAnchor, constant: 8)
        tabsStackTrailingConstraint = tabsStack.trailingAnchor.constraint(equalTo: tabsDropContainer.trailingAnchor, constant: -8)
        inlineNewTabLeadingConstraint = inlineNewTabRow.leadingAnchor.constraint(equalTo: tabsDropContainer.leadingAnchor, constant: 8)
        inlineNewTabTrailingConstraint = inlineNewTabRow.trailingAnchor.constraint(equalTo: tabsDropContainer.trailingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            tabsStack.topAnchor.constraint(equalTo: tabsDropContainer.topAnchor, constant: 4),
            tabsStackLeadingConstraint,
            tabsStackTrailingConstraint,

            inlineNewTabTopConstraint,
            inlineNewTabLeadingConstraint,
            inlineNewTabTrailingConstraint,
            inlineNewTabHeightConstraint,
            inlineNewTabRow.bottomAnchor.constraint(lessThanOrEqualTo: tabsDropContainer.bottomAnchor, constant: -6),
        ])

        scroll.documentView = tabsDropContainer
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // Constrain to contentView (not scroll) so legacy/persistent scrollers never cover row close buttons.
        tabsDropContainer.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        tabsDropContainer.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor).isActive = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLiveScroll),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scroll
        )

        stickyNewTabContainer.translatesAutoresizingMaskIntoConstraints = false
        stickyNewTabContainer.isHidden = true
        let stickyDivider = NSBox()
        stickyDivider.boxType = .separator
        stickyDivider.translatesAutoresizingMaskIntoConstraints = false
        stickyNewTabContainer.addSubview(stickyDivider)
        stickyNewTabContainer.addSubview(stickyNewTabRow)

        stickyHeightConstraint = stickyNewTabContainer.heightAnchor.constraint(equalToConstant: 0)
        stickyLeadingConstraint = stickyNewTabRow.leadingAnchor.constraint(equalTo: stickyNewTabContainer.leadingAnchor, constant: 8)
        stickyTrailingConstraint = stickyNewTabRow.trailingAnchor.constraint(equalTo: stickyNewTabContainer.trailingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            stickyHeightConstraint,
            stickyDivider.topAnchor.constraint(equalTo: stickyNewTabContainer.topAnchor),
            stickyDivider.leadingAnchor.constraint(equalTo: stickyNewTabContainer.leadingAnchor, constant: 10),
            stickyDivider.trailingAnchor.constraint(equalTo: stickyNewTabContainer.trailingAnchor, constant: -10),
            stickyNewTabRow.topAnchor.constraint(equalTo: stickyDivider.bottomAnchor, constant: 6),
            stickyLeadingConstraint,
            stickyTrailingConstraint,
            stickyNewTabRow.heightAnchor.constraint(equalToConstant: Self.newTabRowHeight),
        ])

        let footerDivider = NSBox()
        footerDivider.boxType = .separator
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        shieldFooterBtn.image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Shields")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium))
        shieldFooterBtn.imagePosition = .imageLeading
        shieldFooterBtn.title = " Shields on"
        shieldFooterBtn.hoverCornerRadius = 5
        shieldFooterBtn.horizontalPadding = 5
        shieldFooterBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        shieldFooterBtn.contentTintColor = KestrelTheme.inkMuted
        shieldFooterBtn.toolTip = "Open privacy & ad blocking settings"
        shieldFooterBtn.target = self
        shieldFooterBtn.action = #selector(openShields)
        shieldFooterBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

        settingsBtn.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        settingsBtn.imagePosition = .imageLeading
        settingsBtn.title = " Settings"
        settingsBtn.hoverCornerRadius = 5
        settingsBtn.horizontalPadding = 5
        settingsBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        settingsBtn.contentTintColor = KestrelTheme.inkMuted
        settingsBtn.toolTip = "Open Settings (Profiles, Shields, Import)"
        settingsBtn.target = self
        settingsBtn.action = #selector(openSettings)
        settingsBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

        settingsBtn.isHidden = store.isPrivate
        let footerRow = NSStackView(views: [shieldFooterBtn, settingsBtn])
        footerRow.orientation = .horizontal
        footerRow.distribution = .equalSpacing
        footerRow.alignment = .centerY
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topRow)
        addSubview(profileContainer)
        addSubview(privateBadge)
        addSubview(pinnedRow)
        addSubview(listDivider)
        addSubview(scroll)
        addSubview(stickyNewTabContainer)
        addSubview(footerDivider)
        addSubview(footerRow)
        addSubview(rightLine)

        pinnedTopConstraint = pinnedRow.topAnchor.constraint(equalTo: profileContainer.bottomAnchor, constant: 0)
        pinnedHeightConstraint = pinnedRow.heightAnchor.constraint(equalToConstant: 0)
        dividerTopConstraint = listDivider.topAnchor.constraint(equalTo: pinnedRow.bottomAnchor, constant: 8)
        topRowLeadingConstraint = topRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        topRowTrailingConstraint = topRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)

        NSLayoutConstraint.activate([
            rightLine.topAnchor.constraint(equalTo: topAnchor),
            rightLine.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightLine.widthAnchor.constraint(equalToConstant: 1),

            topRow.topAnchor.constraint(equalTo: topAnchor, constant: 42),
            topRowLeadingConstraint,
            topRowTrailingConstraint,

            profileContainer.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 10),
            profileContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            profileContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            profileContainer.heightAnchor.constraint(equalToConstant: 28),

            privateBadge.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 10),
            privateBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            privateBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            privateBadge.heightAnchor.constraint(equalToConstant: 28),

            pinnedTopConstraint,
            pinnedRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            pinnedRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            pinnedHeightConstraint,

            dividerTopConstraint,
            listDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            listDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),

            scroll.topAnchor.constraint(equalTo: listDivider.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            scroll.bottomAnchor.constraint(equalTo: stickyNewTabContainer.topAnchor),

            stickyNewTabContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            stickyNewTabContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            stickyNewTabContainer.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footerRow.topAnchor, constant: -7),

            footerRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            footerRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            footerRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
        ])
    }

    private func configureNewTabRow(_ row: NewTabRowView) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.onNewTab = { [weak self] in self?.onNewTab?() }
        row.onOpenURLInNewTab = { [weak self] urlString in self?.onOpenURLInNewTab?(urlString) }
        row.onReopenClosedTab = { [weak self] in self?.onReopenClosedTab?() }
        row.onNewPrivateWindow = { [weak self] in self?.onNewPrivateWindow?() }
        row.onNewSpace = { [weak self] in self?.onNewSpace?() }
        row.canReopenClosedTabProvider = { [weak self] in
            !(self?.store.recentlyClosed.isEmpty ?? true)
        }
        row.isPrivateWindow = store.isPrivate
    }

    private func updatePinnedOverflow() {
        guard !pinnedTabsSnapshot.isEmpty else {
            if isPinnedOverflowVisible {
                isPinnedOverflowVisible = false
                pinnedOverflowBtn.isHidden = true
                pinnedOverflowWidthConstraint.constant = 0
                pinnedOverflowGapConstraint.constant = 0
            }
            return
        }
        let availableWidth = pinnedScroll.bounds.width + (isPinnedOverflowVisible ? Self.pinnedOverflowSlotWidth : 0)
        let overflowCount = Self.pinnedOverflowCount(
            tileWidths: pinnedTileWidths,
            spacing: Self.pinnedTileSpacing,
            availableWidth: availableWidth
        )
        let shouldShow = overflowCount > 0
        if shouldShow {
            let tip = "Pinned (\(pinnedTabsSnapshot.count)) · \(overflowCount) more off-screen — click to jump or scroll horizontally"
            pinnedOverflowBtn.title = "+\(overflowCount)"
            pinnedOverflowBtn.toolTip = tip
            pinnedOverflowBtn.setAccessibilityLabel("Show all \(pinnedTabsSnapshot.count) pinned tabs (\(overflowCount) hidden)")
            pinnedScroll.toolTip = tip
        } else {
            pinnedScroll.toolTip = "Pinned (\(pinnedTabsSnapshot.count))"
        }
        guard shouldShow != isPinnedOverflowVisible else { return }
        isPinnedOverflowVisible = shouldShow
        pinnedOverflowBtn.isHidden = !shouldShow
        pinnedOverflowWidthConstraint.constant = shouldShow ? 28 : 0
        pinnedOverflowGapConstraint.constant = shouldShow ? 4 : 0
    }

    private func updateNewTabPlacement() {
        let tabCount = tabsStack.arrangedSubviews.count
        let availableHeight = scroll.bounds.height + (isStickyNewTabActive ? Self.stickyChromeHeight : 0)
        let shouldPin = Self.shouldPinNewTabButton(tabCount: tabCount, availableHeight: availableHeight)
        guard shouldPin != isStickyNewTabActive else { return }
        isStickyNewTabActive = shouldPin

        inlineNewTabRow.isHidden = shouldPin
        inlineNewTabTopConstraint.constant = shouldPin ? 0 : Self.newTabTopGap
        inlineNewTabHeightConstraint.constant = shouldPin ? 0 : Self.newTabRowHeight

        stickyNewTabContainer.isHidden = !shouldPin
        stickyHeightConstraint.constant = shouldPin ? Self.stickyChromeHeight : 0
    }

    private func updateTabListInsets() {
        let compact = currentSidebarWidth < 200
        let leading: CGFloat = compact ? 5 : 8
        let tabCount = tabsStack.arrangedSubviews.count
        let isOverflowing: Bool = {
            if isStickyNewTabActive { return true }
            let available = scroll.bounds.height
            guard available > 0 else { return false }
            return Self.shouldPinNewTabButton(tabCount: tabCount, availableHeight: available)
        }()
        let trailing = Self.tabListTrailingInset(
            compact: compact,
            scrollerStyle: scroll.scrollerStyle,
            isOverflowing: isOverflowing
        )
        tabsStackLeadingConstraint.constant = leading
        tabsStackTrailingConstraint.constant = -trailing
        inlineNewTabLeadingConstraint.constant = leading
        inlineNewTabTrailingConstraint.constant = -trailing
        stickyLeadingConstraint.constant = leading
        stickyTrailingConstraint.constant = -(trailing + 1)
    }

    @objc private func handleLiveScroll() {
        clearStaleRowHovers()
    }

    private func clearStaleRowHovers() {
        for view in tabsStack.arrangedSubviews {
            (view as? TabRowView)?.clearHoverIfPointerOutside()
        }
    }

    func updateLayoutDensity(width: CGFloat) {
        currentSidebarWidth = width
        let compact = width < 200
        topRowLeadingConstraint.constant = compact ? 9 : 12
        topRowTrailingConstraint.constant = compact ? -9 : -12
        inlineNewTabRow.isCompactWidth = compact
        stickyNewTabRow.isCompactWidth = compact
        updateTabListInsets()
        refreshTabCountVisibility()
    }

    private func refreshTabCountVisibility() {
        let count = store.tabsInActiveSpace.count
        tabCountLabel.stringValue = "\(count)"
        tabCountLabel.isHidden = (count <= 1) || (currentSidebarWidth < 194)
    }

    func reload() {
        let stats = store.latestShieldStats
        if stats.blocked_requests > 0 {
            shieldFooterBtn.title = " \(stats.blocked_requests) blocked"
            shieldFooterBtn.contentTintColor = KestrelTheme.accent
        } else {
            shieldFooterBtn.title = " Shields on"
            shieldFooterBtn.contentTintColor = KestrelTheme.inkMuted
        }

        let activeTabs = store.tabsInActiveSpace
        var faviconByTabID: [UUID: NSImage] = [:]
        let spacesSig = store.spaces.map { "\($0.id):\($0.name):\($0.badgeEmoji ?? ""):\($0.policy.rawValue)" }.joined(separator: "|")
        let collapsedSig = store.collapsedParentTabIDs.map(\.uuidString).sorted().joined(separator: ",")
        let tabsSig = activeTabs.map { tab -> String in
            let host = tab.urlString.hasPrefix("kestrel://") ? "" : (URL(string: tab.urlString)?.host ?? "")
            let icon = host.isEmpty ? nil : store.faviconService.cachedIcon(forHost: host)
            if let icon { faviconByTabID[tab.id] = icon }
            return "\(tab.id):\(tab.title):\(tab.urlString):\(tab.isPinned):\(tab.isHibernated):\(tab.isLockdown):\(tab.isAgentOwned):\(tab.isLoading):\(tab.isPlayingAudio):\(tab.isMuted):\(icon != nil):\(tab.parentTabID?.uuidString ?? "")"
        }.joined(separator: "|")
        let sig = "\(store.activeSpaceID)|\(store.activeTabID?.uuidString ?? "")|\(collapsedSig)|\(spacesSig)|\(tabsSig)"
        guard sig != lastRenderSignature else { return }
        lastRenderSignature = sig
        refreshTabCountVisibility()

        // Rebuild crisp Profile dropdown menu (high-contrast active label + policy dot)
        profileSpaceIDs = store.spaces.map(\.id)
        let menu = NSMenu()
        for sp in store.spaces {
            let title = (sp.badgeEmoji.flatMap { $0.isEmpty ? nil : "\($0) " } ?? "") + sp.name
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: KestrelTheme.uiFont(size: 12, weight: .medium),
                    .foregroundColor: KestrelTheme.ink,
                ]
            )
            let dotColor: NSColor = sp.policy == .lockdown ? KestrelTheme.danger : (sp.policy == .trusted ? KestrelTheme.accent : KestrelTheme.inkMuted)
            item.image = Self.dotImage(color: dotColor)
            item.tag = 0
            item.representedObject = sp.id
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let customizeItem = NSMenuItem(title: "Customize Profile…", action: nil, keyEquivalent: "")
        customizeItem.tag = 1001
        menu.addItem(customizeItem)
        let newProfileItem = NSMenuItem(title: "New Profile…", action: nil, keyEquivalent: "")
        newProfileItem.tag = 1002
        menu.addItem(newProfileItem)
        profilePopup.menu = menu
        if let activeIdx = profileSpaceIDs.firstIndex(of: store.activeSpaceID) {
            profilePopup.selectItem(at: activeIdx)
        }

        // Collapse empty Pinned row completely so tabs start higher with zero dead space
        pinnedStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let essentials = store.pinnedEssentials
        pinnedTabsSnapshot = essentials
        pinnedTileWidths = []
        if essentials.isEmpty {
            pinnedRow.isHidden = true
            pinnedTopConstraint.constant = 0
            pinnedHeightConstraint.constant = 0
            dividerTopConstraint.constant = 8
        } else {
            pinnedRow.isHidden = false
            pinnedTopConstraint.constant = 8
            pinnedHeightConstraint.constant = 32
            dividerTopConstraint.constant = 8
            for pin in essentials {
                let tile = PinTileButton(
                    tab: pin,
                    isActive: pin.id == store.activeTabID,
                    isPrivate: store.isPrivate,
                    favicon: faviconByTabID[pin.id]
                )
                tile.onClick = { [weak self] in self?.onSelectTab?(pin.id) }
                pinnedStack.addArrangedSubview(tile)
                pinnedTileWidths.append(max(48, tile.fittingSize.width))
            }
        }
        updatePinnedOverflow()

        tabsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let treeRows = TreeTabOrganizer.visibleRows(from: activeTabs, collapsedIDs: store.collapsedParentTabIDs)
        let otherSpaces = store.spaces.filter { $0.id != store.activeSpaceID }
        for (idx, treeRow) in treeRows.enumerated() {
            let tab = treeRow.tab
            let canCloseOthers = activeTabs.contains { $0.id != tab.id && !$0.isPinned }
            let canCloseBelow = idx + 1 < treeRows.count && treeRows[(idx + 1)...].contains { !$0.tab.isPinned }
            let row = TabRowView(
                tab: tab,
                isActive: tab.id == store.activeTabID,
                isPrivate: store.isPrivate,
                favicon: faviconByTabID[tab.id],
                canCloseOthers: canCloseOthers,
                canCloseBelow: canCloseBelow,
                treeDepth: treeRow.depth,
                hasChildren: treeRow.hasChildren,
                isCollapsed: treeRow.isCollapsed,
                hiddenDescendantCount: treeRow.hiddenDescendantCount,
                otherSpaces: otherSpaces.map { ($0.id, $0.name) }
            )
            row.onSelect = { [weak self] in self?.onSelectTab?(tab.id) }
            row.onClose = { [weak self] in self?.onCloseTab?(tab.id) }
            row.onDuplicate = { [weak self] in self?.store.duplicateTab(id: tab.id) }
            row.onToggleMute = { [weak self] in self?.onToggleMute?(tab.id) }
            row.onPauseAllMedia = { [weak self] in self?.onPauseAllMedia?(tab.id) }
            row.onTogglePin = { [weak self] in self?.store.togglePin(tabID: tab.id) }
            row.onHibernate = { [weak self] in self?.store.hibernateTab(id: tab.id) }
            row.onToggleCollapse = { [weak self] in self?.store.toggleCollapseTabTree(id: tab.id) }
            row.onMoveToSpace = { [weak self] spaceID in self?.store.moveTab(id: tab.id, toSpace: spaceID) }
            row.onCloseChildren = { [weak self] in self?.store.closeChildTabs(of: tab.id) }
            row.onCloseOthers = { [weak self] in self?.store.closeOtherTabs(keeping: tab.id) }
            row.onCloseBelow = { [weak self] in self?.store.closeTabsBelow(id: tab.id) }
            tabsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: tabsStack.widthAnchor).isActive = true
        }
        updateNewTabPlacement()
        updateTabListInsets()
    }

    private static func dotImage(color: NSColor) -> NSImage {
        let size = NSSize(width: 8, height: 8)
        let img = NSImage(size: size)
        img.lockFocus()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(origin: .zero, size: size)).fill()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    @objc private func profilePopupChanged() {
        guard let item = profilePopup.selectedItem else { return }
        if item.tag == 1001 {
            onEditSpace?(store.activeSpace)
            if let idx = profileSpaceIDs.firstIndex(of: store.activeSpaceID) {
                profilePopup.selectItem(at: idx)
            }
        } else if item.tag == 1002 {
            onNewSpace?()
            if let idx = profileSpaceIDs.firstIndex(of: store.activeSpaceID) {
                profilePopup.selectItem(at: idx)
            }
        } else if let sid = item.representedObject as? UUID {
            onSwitchSpace?(sid)
        }
    }

    @objc private func searchTapped() { onOpenCommandPalette?() }
    @objc private func openShields() { onOpenDashboard?("kestrel://start#shields") }
    @objc private func openSettings() { onOpenDashboard?("kestrel://start#profiles") }

    @objc private func showPinnedOverflowMenu() {
        guard !pinnedTabsSnapshot.isEmpty else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem(title: "Pinned (\(pinnedTabsSnapshot.count))", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        for pin in pinnedTabsSnapshot {
            let item = NSMenuItem(title: pin.title, action: #selector(selectPinnedFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pin.id
            item.state = (pin.id == store.activeTabID) ? .on : .off
            let host = pin.urlString.hasPrefix("kestrel://") ? "" : (URL(string: pin.urlString)?.host ?? "")
            if let favicon = host.isEmpty ? nil : store.faviconService.cachedIcon(forHost: host) {
                let copy = favicon.copy() as? NSImage ?? favicon
                copy.size = NSSize(width: 14, height: 14)
                item.image = copy
            } else {
                let sym = pin.urlString.hasPrefix("kestrel://") ? "sparkles" : "globe"
                item.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            }
            menu.addItem(item)
        }
        let anchor = NSPoint(x: 0, y: -4)
        menu.popUp(positioning: nil, at: anchor, in: pinnedOverflowBtn)
    }

    @objc private func selectPinnedFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            onSelectTab?(id)
        }
    }
}

private final class PassThroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private final class ProfileSwitcherContainerView: NSView {
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        updateColors(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func refreshTheme() {
        updateColors(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingAreaRef = ta
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateColors(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateColors(animated: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors(animated: false)
    }

    private func updateColors(animated: Bool) {
        let bg = isHovered ? KestrelTheme.surface.cgColor : KestrelTheme.surface.withAlphaComponent(0.55).cgColor
        let border = isHovered ? KestrelTheme.ink.withAlphaComponent(0.20).cgColor : KestrelTheme.hairline.cgColor
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                self.layer?.backgroundColor = bg
                self.layer?.borderColor = border
            }
        } else {
            layer?.backgroundColor = bg
            layer?.borderColor = border
        }
    }
}

/// Calm full-width "+ New Tab" row aligned vertically with tab rows, with hover pill,
/// trailing ⌘T shortcut hint on hover (hidden in compact width), middle-click paste & go
/// for HTTP/HTTPS clipboard URLs, and right-click menu for power-user tab actions.
@MainActor
private final class NewTabRowView: NSView, NSMenuDelegate {
    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "New Tab")
    private let shortcutLabel = NSTextField(labelWithString: "⌘T")
    private var titleTrailingToShortcutConstraint: NSLayoutConstraint!
    private var titleTrailingToEdgeConstraint: NSLayoutConstraint!
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    var isCompactWidth = false {
        didSet {
            guard oldValue != isCompactWidth else { return }
            shortcutLabel.isHidden = isCompactWidth
            titleTrailingToShortcutConstraint.isActive = !isCompactWidth
            titleTrailingToEdgeConstraint.isActive = isCompactWidth
            updateColors(animated: false)
        }
    }
    var isPrivateWindow = false
    var canReopenClosedTabProvider: (() -> Bool)?
    var onNewTab: (() -> Void)?
    var onOpenURLInNewTab: ((String) -> Void)?
    var onReopenClosedTab: (() -> Void)?
    var onNewPrivateWindow: (() -> Void)?
    var onNewSpace: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        toolTip = "New Tab (⌘T) · Middle-click to paste & go · Right-click for more"
        setAccessibilityRole(.button)
        setAccessibilityLabel("New Tab")

        icon.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        icon.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = KestrelTheme.uiFont(size: 12.5, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        shortcutLabel.font = KestrelTheme.monoFont(size: 10, weight: .medium)
        shortcutLabel.alphaValue = 0.0
        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(icon)
        addSubview(titleLabel)
        addSubview(shortcutLabel)

        titleTrailingToShortcutConstraint = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -6)
        titleTrailingToEdgeConstraint = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            titleTrailingToShortcutConstraint,
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            shortcutLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        let ctx = NSMenu()
        ctx.autoenablesItems = false
        ctx.delegate = self
        self.menu = ctx
        updateColors(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func refreshTheme() {
        updateColors(animated: false)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let newTabItem = NSMenuItem(title: "New Tab", action: #selector(newTabAction), keyEquivalent: "t")
        newTabItem.target = self
        menu.addItem(newTabItem)

        let reopenItem = NSMenuItem(title: "Reopen Closed Tab", action: #selector(reopenAction), keyEquivalent: "T")
        reopenItem.keyEquivalentModifierMask = [.command, .shift]
        reopenItem.target = self
        reopenItem.isEnabled = (canReopenClosedTabProvider?() ?? false) && onReopenClosedTab != nil
        menu.addItem(reopenItem)

        if let _ = onNewPrivateWindow {
            let privateItem = NSMenuItem(title: "New Private Window", action: #selector(newPrivateAction), keyEquivalent: "N")
            privateItem.keyEquivalentModifierMask = [.command, .shift]
            privateItem.target = self
            menu.addItem(privateItem)
        }

        if !isPrivateWindow, onNewSpace != nil {
            menu.addItem(.separator())
            let newSpaceItem = NSMenuItem(title: "New Profile…", action: #selector(newSpaceAction), keyEquivalent: "")
            newSpaceItem.target = self
            menu.addItem(newSpaceItem)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingAreaRef = ta
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateColors(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateColors(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateColors(animated: false)
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateColors(animated: true)
        if inside { onNewTab?() }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2, bounds.contains(convert(event.locationInWindow, from: nil)) else {
            super.otherMouseUp(with: event)
            return
        }
        let raw = NSPasteboard.general.string(forType: .string)
        if let url = SidebarView.validatedClipboardWebURL(raw) {
            onOpenURLInNewTab?(url.absoluteString)
        } else {
            onNewTab?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onNewTab?()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors(animated: false)
    }

    private func updateColors(animated: Bool) {
        let bg: CGColor
        let fg: NSColor
        let shortcutAlpha: CGFloat
        if isPressed {
            bg = KestrelTheme.ink.withAlphaComponent(0.11).cgColor
            fg = KestrelTheme.ink
            shortcutAlpha = isCompactWidth ? 0.0 : 0.72
        } else if isHovered {
            bg = KestrelTheme.ink.withAlphaComponent(0.065).cgColor
            fg = KestrelTheme.ink
            shortcutAlpha = isCompactWidth ? 0.0 : 0.62
        } else {
            bg = NSColor.clear.cgColor
            fg = KestrelTheme.inkMuted
            shortcutAlpha = 0.0
        }
        icon.contentTintColor = fg
        titleLabel.textColor = fg
        shortcutLabel.textColor = KestrelTheme.inkMuted
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                self.layer?.backgroundColor = bg
                self.shortcutLabel.animator().alphaValue = shortcutAlpha
            }
        } else {
            layer?.backgroundColor = bg
            shortcutLabel.alphaValue = shortcutAlpha
        }
    }

    @objc private func newTabAction() { onNewTab?() }
    @objc private func reopenAction() { onReopenClosedTab?() }
    @objc private func newPrivateAction() { onNewPrivateWindow?() }
    @objc private func newSpaceAction() { onNewSpace?() }
}

final class TabListDropContainerView: NSView {
    override var isFlipped: Bool { true }

    private weak var tabsStack: NSStackView?
    let dropIndicator = NSView()
    var activeTabIDsProvider: (() -> [UUID])?
    var onMoveTab: ((UUID, Int) -> Void)?
    var onEmptyAreaDoubleClick: (() -> Void)?

    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 2 {
            onEmptyAreaDoubleClick?()
        } else {
            super.mouseUp(with: event)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dropIndicator.wantsLayer = true
        dropIndicator.layer?.backgroundColor = KestrelTheme.accent.cgColor
        dropIndicator.layer?.cornerRadius = 1
        dropIndicator.isHidden = true
        addSubview(dropIndicator)
        registerForDraggedTypes([SidebarView.tabDragPasteboardType])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func attach(tabsStack: NSStackView) {
        self.tabsStack = tabsStack
    }

    func bringDropIndicatorToFront() {
        if subviews.last !== dropIndicator {
            addSubview(dropIndicator, positioned: .above, relativeTo: nil)
        }
    }

    func refreshTheme() {
        dropIndicator.layer?.backgroundColor = KestrelTheme.accent.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTheme()
    }

    func rowFramesInSelf() -> [CGRect] {
        guard let tabsStack else { return [] }
        return tabsStack.arrangedSubviews.map { tabsStack.convert($0.frame, to: self) }
    }

    func computeDropSlot(pointInSelf: NSPoint) -> Int {
        SidebarView.dropSlot(y: pointInSelf.y, rowFrames: rowFramesInSelf())
    }

    func showIndicator(atDropSlot slot: Int) {
        guard let centerY = SidebarView.dropIndicatorY(slot: slot, rowFrames: rowFramesInSelf()) else {
            hideIndicator()
            return
        }
        let yInSelf = centerY - 1
        let horizontalInset: CGFloat = 4
        let trackMinX = tabsStack?.frame.minX ?? 0
        let trackWidth = tabsStack?.frame.width ?? bounds.width
        dropIndicator.frame = NSRect(
            x: trackMinX + horizontalInset,
            y: max(0, min(bounds.height - 2, yInSelf)),
            width: max(0, trackWidth - horizontalInset * 2),
            height: 2
        )
        bringDropIndicatorToFront()
        dropIndicator.isHidden = false
    }

    private func draggedActiveTabID(from sender: NSDraggingInfo) -> UUID? {
        guard let raw = sender.draggingPasteboard.string(forType: SidebarView.tabDragPasteboardType),
              let uuid = UUID(uuidString: raw),
              let activeIDs = activeTabIDsProvider?(),
              activeIDs.contains(uuid) else {
            return nil
        }
        return uuid
    }

    private func computeDropSlot(for sender: NSDraggingInfo) -> Int {
        computeDropSlot(pointInSelf: convert(sender.draggingLocation, from: nil))
    }

    private func hideIndicator() {
        dropIndicator.isHidden = true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard draggedActiveTabID(from: sender) != nil else {
            hideIndicator()
            return []
        }
        showIndicator(atDropSlot: computeDropSlot(for: sender))
        return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard draggedActiveTabID(from: sender) != nil else {
            hideIndicator()
            return []
        }
        showIndicator(atDropSlot: computeDropSlot(for: sender))
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        hideIndicator()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        hideIndicator()
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        hideIndicator()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { hideIndicator() }
        guard let uuid = draggedActiveTabID(from: sender),
              let activeIDs = activeTabIDsProvider?(),
              let sourceIdx = activeIDs.firstIndex(of: uuid) else {
            return false
        }
        let dropSlot = computeDropSlot(for: sender)
        let destinationIdx = SidebarView.resolvedDropDestination(
            dropSlot: dropSlot,
            sourceIndex: sourceIdx,
            count: activeIDs.count
        )
        if destinationIdx != sourceIdx {
            onMoveTab?(uuid, destinationIdx)
        }
        return true
    }
}

private final class PinTileButton: NSView {
    private let isActiveState: Bool
    var onClick: (() -> Void)?

    init(tab: BrowserTabModel, isActive: Bool, isPrivate: Bool = false, favicon: NSImage? = nil) {
        self.isActiveState = isActive
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        toolTip = "\(tab.title)\n\(tab.urlString)"
        translatesAutoresizingMaskIntoConstraints = false

        let icon: NSImageView
        if !tab.urlString.hasPrefix("kestrel://"), let favicon {
            icon = NSImageView(image: favicon)
            icon.imageScaling = .scaleProportionallyUpOrDown
        } else {
            let glyphName = tab.urlString.hasPrefix("kestrel://") ? "sparkles" : "globe"
            icon = NSImageView(image: NSImage(systemSymbolName: glyphName, accessibilityDescription: tab.title)!)
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
            icon.contentTintColor = isActive ? KestrelTheme.accent : KestrelTheme.inkMuted
        }
        icon.translatesAutoresizingMaskIntoConstraints = false

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        if tab.isLoading {
            icon.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.isHidden = true
            spinner.stopAnimation(nil)
        }

        let code = String(tab.title.prefix(6))
        let lbl = NSTextField(labelWithString: code)
        lbl.font = KestrelTheme.uiFont(size: 10.5, weight: isActive ? .semibold : .regular)
        lbl.textColor = isActive ? KestrelTheme.ink : KestrelTheme.inkMuted
        lbl.lineBreakMode = .byTruncatingTail
        lbl.translatesAutoresizingMaskIntoConstraints = false

        addSubview(icon)
        addSubview(spinner)
        addSubview(lbl)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 48),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 12),
            icon.heightAnchor.constraint(equalToConstant: 12),
            spinner.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 12),
            spinner.heightAnchor.constraint(equalToConstant: 12),
            lbl.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            lbl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            lbl.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        layer?.backgroundColor = isActiveState ? KestrelTheme.surface.cgColor : KestrelTheme.ground.withAlphaComponent(0.6).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = (isActiveState ? KestrelTheme.accent.withAlphaComponent(0.55) : KestrelTheme.hairline).cgColor
    }
}

private final class TabRowView: NSView, NSDraggingSource {
    private static let dragThreshold: CGFloat = 4.0

    private let tabID: UUID
    private let isActiveState: Bool
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private var mouseDownPoint: NSPoint?
    private var didStartDrag = false
    private let muteBtn = HoverPillButton()
    private let closeBtn = HoverPillButton()
    private let activeStripe = NSView()
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onDuplicate: (() -> Void)?
    var onToggleMute: (() -> Void)?
    var onPauseAllMedia: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var onHibernate: (() -> Void)?
    var onToggleCollapse: (() -> Void)?
    var onMoveToSpace: ((UUID) -> Void)?
    var onCloseChildren: (() -> Void)?
    var onCloseOthers: (() -> Void)?
    var onCloseBelow: (() -> Void)?
    private let disclosureBtn = NSButton()
    private let hiddenBadge = NSTextField(labelWithString: "")

    init(
        tab: BrowserTabModel,
        isActive: Bool,
        isPrivate: Bool = false,
        favicon: NSImage? = nil,
        canCloseOthers: Bool = true,
        canCloseBelow: Bool = true,
        treeDepth: Int = 0,
        hasChildren: Bool = false,
        isCollapsed: Bool = false,
        hiddenDescendantCount: Int = 0,
        otherSpaces: [(UUID, String)] = []
    ) {
        self.tabID = tab.id
        self.isActiveState = isActive
        super.init(frame: .zero)
        let ctx = NSMenu()
        ctx.autoenablesItems = false
        ctx.addItem(NSMenuItem(title: tab.isPinned ? "Unpin Tab" : "Pin Tab", action: #selector(pinTapped), keyEquivalent: ""))
        ctx.addItem(NSMenuItem(title: "Duplicate Tab", action: #selector(duplicateTapped), keyEquivalent: ""))
        ctx.addItem(NSMenuItem(title: tab.isMuted ? "Unmute Tab" : "Mute Tab", action: #selector(muteTapped), keyEquivalent: ""))
        ctx.addItem(NSMenuItem(title: "Pause All Media", action: #selector(pauseMediaTapped), keyEquivalent: ""))
        ctx.addItem(NSMenuItem(title: "Pause Tab to Save Memory", action: #selector(hibernateTapped), keyEquivalent: ""))
        if !otherSpaces.isEmpty {
            let moveItem = NSMenuItem(title: "Move to Space", action: nil, keyEquivalent: "")
            let moveMenu = NSMenu()
            for (sid, sname) in otherSpaces {
                let spItem = NSMenuItem(title: sname, action: #selector(moveToSpaceTapped(_:)), keyEquivalent: "")
                spItem.representedObject = sid
                spItem.target = self
                moveMenu.addItem(spItem)
            }
            moveItem.submenu = moveMenu
            ctx.addItem(moveItem)
        }
        ctx.addItem(NSMenuItem.separator())
        let closeChildItem = NSMenuItem(title: "Close Tab Subtree", action: #selector(closeChildrenTapped), keyEquivalent: "")
        closeChildItem.isEnabled = hasChildren
        ctx.addItem(closeChildItem)
        let closeOthersItem = NSMenuItem(title: "Close Other Tabs", action: #selector(closeOthersTapped), keyEquivalent: "")
        closeOthersItem.isEnabled = canCloseOthers
        ctx.addItem(closeOthersItem)
        let closeBelowItem = NSMenuItem(title: "Close Tabs Below", action: #selector(closeBelowTapped), keyEquivalent: "")
        closeBelowItem.isEnabled = canCloseBelow
        ctx.addItem(closeBelowItem)
        ctx.addItem(NSMenuItem.separator())
        ctx.addItem(NSMenuItem(title: "Close Tab", action: #selector(closeTapped), keyEquivalent: ""))
        ctx.items.forEach { $0.target = self }
        self.menu = ctx
        self.toolTip = tab.urlString.isEmpty ? tab.title : "\(tab.title)\n\(tab.urlString)"
        wantsLayer = true
        layer?.cornerRadius = 6

        activeStripe.wantsLayer = true
        activeStripe.layer?.backgroundColor = KestrelTheme.accent.cgColor
        activeStripe.layer?.cornerRadius = 1
        activeStripe.isHidden = !isActive
        activeStripe.translatesAutoresizingMaskIntoConstraints = false

        let (sym, tint): (String, NSColor) = {
            if tab.isLockdown { return ("lock.fill", KestrelTheme.danger) }
            if tab.isAgentOwned { return ("cpu", KestrelTheme.accent) }
            if tab.isHibernated { return ("moon.zzz", KestrelTheme.inkMuted) }
            if tab.isPinned { return ("pin.fill", KestrelTheme.inkMuted) }
            if tab.urlString.hasPrefix("kestrel://start#shields") { return ("shield.lefthalf.filled", KestrelTheme.inkMuted) }
            if tab.urlString.hasPrefix("kestrel://start#profiles") || tab.urlString.hasPrefix("kestrel://start#spaces") { return ("person.crop.circle", KestrelTheme.inkMuted) }
            if tab.urlString.hasPrefix("kestrel://start#extensions") { return ("puzzlepiece.extension", KestrelTheme.inkMuted) }
            if tab.urlString.hasPrefix("kestrel://start#import") { return ("tray.and.arrow.down", KestrelTheme.inkMuted) }
            if tab.urlString.hasPrefix("kestrel://start#automation") || tab.urlString.hasPrefix("kestrel://start#agents") { return ("slider.horizontal.3", KestrelTheme.inkMuted) }
            if tab.urlString.hasPrefix("kestrel://") {
                return (isPrivate ? "eye.slash" : "square.grid.2x2", KestrelTheme.inkMuted)
            }
            return ("globe", KestrelTheme.inkMuted)
        }()

        let icon: NSImageView
        if sym == "globe", let favicon {
            icon = NSImageView(image: favicon)
            icon.imageScaling = .scaleProportionallyUpOrDown
        } else {
            icon = NSImageView(image: NSImage(systemSymbolName: sym, accessibilityDescription: tab.title)!)
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .regular)
            icon.contentTintColor = isActive && !tab.isLockdown ? KestrelTheme.accent : tint
        }
        icon.translatesAutoresizingMaskIntoConstraints = false

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        if tab.isLoading {
            icon.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.isHidden = true
            spinner.stopAnimation(nil)
        }

        let label = NSTextField(labelWithString: tab.title)
        label.font = KestrelTheme.uiFont(size: 12.5, weight: isActive ? .medium : .regular)
        label.textColor = tab.isHibernated ? KestrelTheme.inkMuted : KestrelTheme.ink
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        let showMediaButton = tab.isPlayingAudio || tab.isMuted
        let muteSymbol = tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        let muteLabel = tab.isMuted ? "Unmute \(tab.title)" : "Mute \(tab.title)"
        muteBtn.image = NSImage(systemSymbolName: muteSymbol, accessibilityDescription: muteLabel)
        muteBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        muteBtn.hoverCornerRadius = 8
        muteBtn.contentTintColor = tab.isMuted ? KestrelTheme.inkMuted : KestrelTheme.accent
        muteBtn.toolTip = tab.isMuted ? "Unmute tab" : "Mute tab"
        muteBtn.target = self
        muteBtn.action = #selector(muteTapped)
        muteBtn.isHidden = !showMediaButton
        muteBtn.translatesAutoresizingMaskIntoConstraints = false

        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close \(tab.title)")
        closeBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        closeBtn.hoverCornerRadius = 8
        closeBtn.contentTintColor = KestrelTheme.inkMuted
        closeBtn.toolTip = "Close tab (middle-click anywhere on row)"
        closeBtn.target = self
        closeBtn.action = #selector(closeTapped)
        closeBtn.alphaValue = isActive ? 0.72 : 0.0
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        addSubview(activeStripe)
        addSubview(disclosureBtn)
        addSubview(icon)
        addSubview(spinner)
        addSubview(label)
        addSubview(hiddenBadge)
        addSubview(muteBtn)
        addSubview(closeBtn)

        let baseIndent: CGFloat = 9 + CGFloat(treeDepth) * 12
        let iconLeading: CGFloat = hasChildren ? (baseIndent + 14) : baseIndent

        disclosureBtn.isBordered = false
        disclosureBtn.isHidden = !hasChildren
        disclosureBtn.image = NSImage(
            systemSymbolName: isCollapsed ? "chevron.right" : "chevron.down",
            accessibilityDescription: isCollapsed ? "Expand child tabs" : "Collapse child tabs"
        )
        disclosureBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        disclosureBtn.contentTintColor = KestrelTheme.inkMuted
        disclosureBtn.target = self
        disclosureBtn.action = #selector(collapseTapped)
        disclosureBtn.translatesAutoresizingMaskIntoConstraints = false

        hiddenBadge.stringValue = hiddenDescendantCount > 0 ? "+\(hiddenDescendantCount)" : ""
        hiddenBadge.isHidden = hiddenDescendantCount == 0
        hiddenBadge.font = KestrelTheme.monoFont(size: 9.5, weight: .medium)
        hiddenBadge.textColor = KestrelTheme.inkMuted
        hiddenBadge.translatesAutoresizingMaskIntoConstraints = false

        let trailingAnchorBeforeButtons = hiddenDescendantCount > 0 ? hiddenBadge.leadingAnchor : (showMediaButton ? muteBtn.leadingAnchor : closeBtn.leadingAnchor)
        let badgeTrailingAnchor = showMediaButton ? muteBtn.leadingAnchor : closeBtn.leadingAnchor
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            activeStripe.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            activeStripe.centerYAnchor.constraint(equalTo: centerYAnchor),
            activeStripe.widthAnchor.constraint(equalToConstant: 2.5),
            activeStripe.heightAnchor.constraint(equalToConstant: 14),

            disclosureBtn.leadingAnchor.constraint(equalTo: leadingAnchor, constant: baseIndent - 1),
            disclosureBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            disclosureBtn.widthAnchor.constraint(equalToConstant: 13),
            disclosureBtn.heightAnchor.constraint(equalToConstant: 16),

            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: iconLeading),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),

            spinner.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 12),
            spinner.heightAnchor.constraint(equalToConstant: 12),

            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchorBeforeButtons, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),

            hiddenBadge.trailingAnchor.constraint(equalTo: badgeTrailingAnchor, constant: -4),
            hiddenBadge.centerYAnchor.constraint(equalTo: centerYAnchor),

            muteBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -2),
            muteBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            muteBtn.widthAnchor.constraint(equalToConstant: 18),
            muteBtn.heightAnchor.constraint(equalToConstant: 18),

            closeBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 16),
            closeBtn.heightAnchor.constraint(equalToConstant: 16),
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let ta = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(ta)
        trackingAreaRef = ta
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; updateColors(animated: true) }
    override func mouseExited(with event: NSEvent) { isHovered = false; updateColors(animated: true) }
    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if (!closeBtn.isHidden && closeBtn.alphaValue > 0 && closeBtn.frame.contains(local))
            || (!muteBtn.isHidden && muteBtn.frame.contains(local))
            || (!disclosureBtn.isHidden && disclosureBtn.frame.contains(local)) {
            super.mouseDown(with: event)
            return
        }
        mouseDownPoint = local
        didStartDrag = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !didStartDrag else { return }
        let current = convert(event.locationInWindow, from: nil)
        let distance = hypot(current.x - start.x, current.y - start.y)
        guard distance >= Self.dragThreshold else { return }

        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(tabID.uuidString, forType: SidebarView.tabDragPasteboardType)
        let dragItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            let snapshot = NSImage(size: bounds.size)
            snapshot.addRepresentation(rep)
            dragItem.setDraggingFrame(bounds, contents: snapshot)
        } else {
            dragItem.setDraggingFrame(bounds, contents: nil)
        }

        didStartDrag = true
        isHovered = false
        updateColors(animated: false)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }
    override func mouseUp(with event: NSEvent) {
        let shouldSelect = mouseDownPoint != nil && !didStartDrag
        mouseDownPoint = nil
        didStartDrag = false
        if shouldSelect, bounds.contains(convert(event.locationInWindow, from: nil)) {
            onSelect?()
        }
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        mouseDownPoint = nil
        didStartDrag = false
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClose?()
        } else {
            super.otherMouseUp(with: event)
        }
    }

    func clearHoverIfPointerOutside() {
        guard isHovered else { return }
        guard let window else {
            isHovered = false
            updateColors(animated: false)
            return
        }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !bounds.contains(local) {
            isHovered = false
            updateColors(animated: true)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors(animated: false)
    }

    private func updateColors(animated: Bool = false) {
        let bg: CGColor
        let borderW: CGFloat
        let borderC: CGColor?
        let closeAlpha: CGFloat
        if isActiveState {
            bg = KestrelTheme.surface.cgColor
            borderW = 1
            borderC = KestrelTheme.hairline.cgColor
            closeAlpha = isHovered ? 1.0 : 0.72
        } else if isHovered {
            bg = KestrelTheme.surface.withAlphaComponent(0.58).cgColor
            borderW = 0
            borderC = nil
            closeAlpha = 0.85
        } else {
            bg = NSColor.clear.cgColor
            borderW = 0
            borderC = nil
            closeAlpha = 0.0
        }
        layer?.borderWidth = borderW
        layer?.borderColor = borderC
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                self.layer?.backgroundColor = bg
                self.closeBtn.animator().alphaValue = closeAlpha
            }
        } else {
            layer?.backgroundColor = bg
            closeBtn.alphaValue = closeAlpha
        }
    }

    @objc private func closeTapped() { onClose?() }
    @objc private func duplicateTapped() { onDuplicate?() }
    @objc private func muteTapped() { onToggleMute?() }
    @objc private func pauseMediaTapped() { onPauseAllMedia?() }
    @objc private func pinTapped() { onTogglePin?() }
    @objc private func hibernateTapped() { onHibernate?() }
    @objc private func collapseTapped() { onToggleCollapse?() }
    @objc private func moveToSpaceTapped(_ sender: NSMenuItem) {
        if let sid = sender.representedObject as? UUID {
            onMoveToSpace?(sid)
        }
    }
    @objc private func closeChildrenTapped() { onCloseChildren?() }
    @objc private func closeOthersTapped() { onCloseOthers?() }
    @objc private func closeBelowTapped() { onCloseBelow?() }
}
