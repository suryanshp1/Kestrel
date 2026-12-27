import AppKit

/// Compact native AppKit popover displaying active & recent downloads directly from the toolbar.
@MainActor
final class DownloadsPopoverController: NSViewController {
    private let store: BrowserStore
    private let headerCountLabel = NSTextField(labelWithString: "")
    private let clearBtn = NSButton(title: "Clear", target: nil, action: nil)
    private let stack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No downloads yet.")
    private let footerBtn = NSButton(title: "Show all downloads", target: nil, action: nil)
    private let popover = NSPopover()

    var onRetry: ((UUID) -> Void)?
    var onShowAll: (() -> Void)?

    init(store: BrowserStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        popover.behavior = .transient
        popover.contentViewController = self
        popover.contentSize = NSSize(width: 348, height: 320)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    var isShown: Bool { popover.isShown }

    func show(relativeTo view: NSView) {
        reload()
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    func close() {
        popover.performClose(nil)
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 348, height: 320))
        root.wantsLayer = true
        root.layer?.backgroundColor = KestrelTheme.surface.cgColor

        let title = NSTextField(labelWithString: "Downloads")
        title.font = KestrelTheme.uiFont(size: 13.5, weight: .semibold)
        title.textColor = KestrelTheme.ink

        headerCountLabel.font = KestrelTheme.monoFont(size: 11)
        headerCountLabel.textColor = KestrelTheme.inkMuted

        let folderBtn = NSButton()
        folderBtn.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Open Downloads folder")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
        folderBtn.isBordered = false
        folderBtn.contentTintColor = KestrelTheme.inkMuted
        folderBtn.toolTip = "Open Downloads folder"
        folderBtn.target = self
        folderBtn.action = #selector(openFolderTapped)

        clearBtn.isBordered = false
        clearBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        clearBtn.contentTintColor = KestrelTheme.inkMuted
        clearBtn.toolTip = "Clear finished downloads"
        clearBtn.target = self
        clearBtn.action = #selector(clearTapped)

        let leftHead = NSStackView(views: [title, headerCountLabel])
        leftHead.orientation = .horizontal
        leftHead.spacing = 6
        leftHead.alignment = .centerY

        let rightHead = NSStackView(views: [clearBtn, folderBtn])
        rightHead.orientation = .horizontal
        rightHead.spacing = 8
        rightHead.alignment = .centerY

        let header = NSStackView(views: [leftHead, rightHead])
        header.orientation = .horizontal
        header.distribution = .equalSpacing
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false

        let topRule = NSBox()
        topRule.boxType = .separator
        topRule.translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedDownloadsView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: docView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: docView.bottomAnchor),
        ])

        let scroll = NSScrollView()
        scroll.documentView = docView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        docView.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true

        emptyLabel.font = KestrelTheme.uiFont(size: 12.5)
        emptyLabel.textColor = KestrelTheme.inkMuted
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        let bottomRule = NSBox()
        bottomRule.boxType = .separator
        bottomRule.translatesAutoresizingMaskIntoConstraints = false

        footerBtn.isBordered = false
        footerBtn.font = KestrelTheme.uiFont(size: 12, weight: .medium)
        footerBtn.contentTintColor = KestrelTheme.accent
        footerBtn.target = self
        footerBtn.action = #selector(showAllTapped)
        footerBtn.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(header)
        root.addSubview(topRule)
        root.addSubview(scroll)
        root.addSubview(emptyLabel)
        root.addSubview(bottomRule)
        root.addSubview(footerBtn)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            header.heightAnchor.constraint(equalToConstant: 24),

            topRule.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            topRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomRule.topAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            bottomRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomRule.bottomAnchor.constraint(equalTo: footerBtn.topAnchor, constant: -8),

            footerBtn.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            footerBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
        ])

        self.view = root
        reload()
    }

    func refreshTheme() {
        viewIfLoaded?.layer?.backgroundColor = KestrelTheme.surface.cgColor
        footerBtn.contentTintColor = KestrelTheme.accent
        if popover.isShown { reload() }
    }

    func reload() {
        guard isViewLoaded else { return }
        let dm = store.downloadManager
        let active = dm.activeCount
        headerCountLabel.stringValue = active > 0 ? "\(active) active" : (dm.items.isEmpty ? "" : "\(dm.items.count)")
        clearBtn.isHidden = !dm.hasFinishedItems
        emptyLabel.isHidden = !dm.items.isEmpty

        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let displayed = Array(dm.items.prefix(15))
        for (idx, item) in displayed.enumerated() {
            let row = DownloadPopoverRowView(item: item)
            row.onOpen = { [weak self] in self?.store.downloadManager.openFile(id: item.id) }
            row.onReveal = { [weak self] in self?.store.downloadManager.revealInFinder(id: item.id) }
            row.onCancel = { [weak self] in self?.store.downloadManager.cancel(id: item.id) }
            row.onRetry = { [weak self] in self?.onRetry?(item.id) }
            row.onRemove = { [weak self] in self?.store.downloadManager.remove(id: item.id) }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            if idx < displayed.count - 1 {
                let sep = NSBox()
                sep.boxType = .separator
                stack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        footerBtn.contentTintColor = KestrelTheme.accent
    }

    @objc private func openFolderTapped() {
        store.downloadManager.openDownloadsFolder()
    }

    @objc private func clearTapped() {
        store.downloadManager.clearFinished()
        reload()
    }

    @objc private func showAllTapped() {
        popover.performClose(nil)
        onShowAll?()
    }
}

private final class FlippedDownloadsView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class DownloadPopoverRowView: NSView {
    var onOpen: (() -> Void)?
    var onReveal: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRetry: (() -> Void)?
    var onRemove: (() -> Void)?

    init(item: DownloadItem) {
        super.init(frame: .zero)
        wantsLayer = true

        let symbol: String
        let iconTint: NSColor
        switch item.status {
        case .inProgress:
            symbol = "arrow.down.circle.fill"
            iconTint = KestrelTheme.accent
        case .completed:
            symbol = item.fileExists ? "doc.fill" : "exclamationmark.triangle"
            iconTint = item.fileExists ? KestrelTheme.accent : KestrelTheme.inkMuted
        case .failed:
            symbol = "xmark.octagon.fill"
            iconTint = KestrelTheme.danger
        case .cancelled:
            symbol = "minus.circle"
            iconTint = KestrelTheme.inkMuted
        }

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.statusLabel)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        icon.contentTintColor = iconTint
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 20).isActive = true

        let nameLabel = NSTextField(labelWithString: item.filename)
        nameLabel.font = KestrelTheme.uiFont(size: 12.5, weight: .medium)
        nameLabel.textColor = KestrelTheme.ink
        nameLabel.lineBreakMode = .byTruncatingMiddle

        let subtitleText: String = {
            switch item.status {
            case .inProgress:
                return "\(item.formattedSize) · \(item.statusLabel)"
            case .completed:
                return item.fileExists ? "\(item.formattedSize) · Done" : "Moved or deleted"
            case .failed:
                return item.errorMessage ?? "Download failed"
            case .cancelled:
                return "Cancelled"
            }
        }()

        let subLabel = NSTextField(labelWithString: subtitleText)
        subLabel.font = KestrelTheme.monoFont(size: 10.5)
        subLabel.textColor = item.status == .failed ? KestrelTheme.danger : KestrelTheme.inkMuted
        subLabel.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [nameLabel, subLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        if item.status == .inProgress {
            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.controlSize = .small
            if let frac = item.progressFraction {
                bar.isIndeterminate = false
                bar.minValue = 0
                bar.maxValue = 1
                bar.doubleValue = frac
            } else {
                bar.isIndeterminate = true
                bar.startAnimation(nil)
            }
            bar.translatesAutoresizingMaskIntoConstraints = false
            textStack.addArrangedSubview(bar)
            bar.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 4
        actions.alignment = .centerY
        actions.translatesAutoresizingMaskIntoConstraints = false

        switch item.status {
        case .inProgress:
            actions.addArrangedSubview(makeActionButton("xmark.circle", tip: "Cancel download", action: #selector(cancelTapped)))
        case .completed:
            if item.fileExists {
                actions.addArrangedSubview(makeActionButton("arrow.up.forward.square", tip: "Open file", action: #selector(openTapped)))
                actions.addArrangedSubview(makeActionButton("folder", tip: "Show in Finder", action: #selector(revealTapped)))
            }
            actions.addArrangedSubview(makeActionButton("xmark", tip: "Remove from list", action: #selector(removeTapped)))
        case .failed, .cancelled:
            actions.addArrangedSubview(makeActionButton("arrow.clockwise", tip: "Retry download", action: #selector(retryTapped)))
            actions.addArrangedSubview(makeActionButton("xmark", tip: "Remove from list", action: #selector(removeTapped)))
        }

        addSubview(icon)
        addSubview(textStack)
        addSubview(actions)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: item.status == .inProgress ? 60 : 48),

            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func makeActionButton(_ symbol: String, tip: String, action: Selector) -> NSButton {
        let btn = NSButton()
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11.5, weight: .regular))
        btn.isBordered = false
        btn.contentTintColor = KestrelTheme.inkMuted
        btn.toolTip = tip
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.widthAnchor.constraint(equalToConstant: 22).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return btn
    }

    @objc private func openTapped() { onOpen?() }
    @objc private func revealTapped() { onReveal?() }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func retryTapped() { onRetry?() }
    @objc private func removeTapped() { onRemove?() }
}
