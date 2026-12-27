import AppKit

/// Pure selection & wraparound state for the lazy visual tab switcher (`⌃Tab`).
struct TabSwitcherState: Equatable, Sendable {
    var orderedTabIDs: [UUID]
    var selectedIndex: Int

    mutating func step(delta: Int) {
        guard !orderedTabIDs.isEmpty else {
            selectedIndex = 0
            return
        }
        let count = orderedTabIDs.count
        let raw = (selectedIndex + delta) % count
        selectedIndex = raw >= 0 ? raw : raw + count
    }

    var selectedTabID: UUID? {
        guard orderedTabIDs.indices.contains(selectedIndex) else { return nil }
        return orderedTabIDs[selectedIndex]
    }
}

/// Floating visual tab-switcher HUD shown only while `⌃Tab` is held.
/// Thumbnails are captured lazily on open and cleared immediately on dismiss (zero idle RSS).
@MainActor
final class TabSwitcherHUD: NSWindowController {
    struct Entry {
        let id: UUID
        let title: String
        let host: String
        let favicon: NSImage?
        var thumbnail: NSImage?
    }

    private var entries: [Entry] = []
    private var state = TabSwitcherState(orderedTabIDs: [], selectedIndex: 0)
    private let stack = NSStackView()
    private var cardViews: [TabSwitcherCardView] = []
    var onCommit: ((UUID) -> Void)?

    init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 152),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.transient, .moveToActiveSpace]
        super.init(window: panel)

        let root = NSView(frame: panel.contentView!.bounds)
        root.wantsLayer = true
        root.layer?.backgroundColor = KestrelTheme.surface.withAlphaComponent(0.96).cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderWidth = 1
        root.layer?.borderColor = KestrelTheme.hairline.cgColor
        root.autoresizingMask = [.width, .height]

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
        ])
        panel.contentView = root
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    var isVisible: Bool { window?.isVisible == true }

    func showOrStep(
        entries newEntries: [Entry],
        initialSelectedID: UUID?,
        delta: Int,
        over parent: NSWindow?,
        snapshotProvider: ((UUID, @escaping @MainActor (NSImage?) -> Void) -> Void)?
    ) {
        guard !newEntries.isEmpty else { return }
        if !isVisible {
            self.entries = Array(newEntries.prefix(8))
            let startIdx = initialSelectedID.flatMap { id in self.entries.firstIndex(where: { $0.id == id }) } ?? 0
            self.state = TabSwitcherState(orderedTabIDs: self.entries.map(\.id), selectedIndex: startIdx)
            self.state.step(delta: delta)
            rebuildCards()
            let totalWidth = CGFloat(self.entries.count) * 144 + CGFloat(max(0, self.entries.count - 1)) * 10 + 28
            let size = NSSize(width: min(1180, max(240, totalWidth)), height: 152)
            window?.setContentSize(size)
            if let parent {
                let pf = parent.frame
                window?.setFrameOrigin(NSPoint(x: pf.midX - size.width / 2, y: pf.midY - size.height / 2))
            } else {
                window?.center()
            }
            window?.orderFront(nil)
            if let snapshotProvider {
                for entry in self.entries {
                    let targetID = entry.id
                    snapshotProvider(targetID) { [weak self] img in
                        guard let self, self.isVisible, let img else { return }
                        guard let idx = self.entries.firstIndex(where: { $0.id == targetID }) else { return }
                        self.entries[idx].thumbnail = img
                        if self.cardViews.indices.contains(idx) {
                            self.cardViews[idx].setThumbnail(img)
                        }
                    }
                }
            }
        } else {
            self.state.step(delta: delta)
            updateSelection()
        }
    }

    func commitAndDismiss() {
        let picked = state.selectedTabID
        dismiss()
        if let picked {
            onCommit?(picked)
        }
    }

    func dismiss() {
        window?.orderOut(nil)
        // Drop all snapshot NSImages immediately so idle RSS returns to baseline.
        entries.removeAll(keepingCapacity: false)
        cardViews.removeAll(keepingCapacity: false)
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
    }

    private func rebuildCards() {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        cardViews.removeAll()
        for (idx, entry) in entries.enumerated() {
            let card = TabSwitcherCardView(entry: entry, isSelected: idx == state.selectedIndex)
            card.onSelect = { [weak self] in
                self?.state.selectedIndex = idx
                self?.commitAndDismiss()
            }
            cardViews.append(card)
            stack.addArrangedSubview(card)
        }
    }

    private func updateSelection() {
        for (idx, card) in cardViews.enumerated() {
            card.setSelected(idx == state.selectedIndex)
        }
    }
}

@MainActor
private final class TabSwitcherCardView: NSView {
    private let thumbView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let hostLabel = NSTextField(labelWithString: "")
    var onSelect: (() -> Void)?

    init(entry: TabSwitcherHUD.Entry, isSelected: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        translatesAutoresizingMaskIntoConstraints = false

        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 5
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.backgroundColor = KestrelTheme.ground.cgColor
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.image = entry.thumbnail ?? entry.favicon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: entry.title)
        thumbView.contentTintColor = KestrelTheme.inkMuted
        thumbView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = entry.title
        titleLabel.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        titleLabel.textColor = KestrelTheme.ink
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        hostLabel.stringValue = entry.host
        hostLabel.font = KestrelTheme.monoFont(size: 10)
        hostLabel.textColor = KestrelTheme.inkMuted
        hostLabel.lineBreakMode = .byTruncatingTail
        hostLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(thumbView)
        addSubview(titleLabel)
        addSubview(hostLabel)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 144),
            heightAnchor.constraint(equalToConstant: 124),
            thumbView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            thumbView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            thumbView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            thumbView.heightAnchor.constraint(equalToConstant: 74),
            titleLabel.topAnchor.constraint(equalTo: thumbView.bottomAnchor, constant: 6),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            hostLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            hostLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            hostLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
        ])
        setSelected(isSelected)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func setThumbnail(_ img: NSImage) {
        thumbView.image = img
    }

    func setSelected(_ selected: Bool) {
        layer?.borderWidth = selected ? 2 : 1
        layer?.borderColor = (selected ? KestrelTheme.accent : KestrelTheme.hairline).cgColor
        layer?.backgroundColor = (selected ? KestrelTheme.ground : NSColor.clear).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        onSelect?()
    }
}
