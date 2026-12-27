import AppKit

/// Simple, calm first-launch guided tour sheet matching KestrelTheme.
/// Presents 4 concise steps with keyboard support (Return = Next/Finish, Esc = Skip)
/// and guarantees the caller can leave the user on a ready-to-use empty tab.
@MainActor
final class GuidedTourSheetPresenter {
    struct Step: Equatable {
        let symbolName: String
        let title: String
        let body: String
        let keyHints: [(key: String, label: String)]

        static func == (lhs: Step, rhs: Step) -> Bool {
            lhs.symbolName == rhs.symbolName
                && lhs.title == rhs.title
                && lhs.body == rhs.body
                && lhs.keyHints.count == rhs.keyHints.count
                && zip(lhs.keyHints, rhs.keyHints).allSatisfy { $0.key == $1.key && $0.label == $1.label }
        }
    }

    static let steps: [Step] = [
        Step(
            symbolName: "shield.lefthalf.filled",
            title: "Browse quietly",
            body: "Built-in ad and tracker blocking runs locally on this Mac with zero telemetry. Click the shield icon in the address bar anytime to pause it for a site.",
            keyHints: []
        ),
        Step(
            symbolName: "person.crop.circle",
            title: "Separate your logins",
            body: "Use Profiles in the sidebar to keep Personal, Work, and temporary sessions completely isolated with their own cookies and site data.",
            keyHints: []
        ),
        Step(
            symbolName: "command",
            title: "Move fast with shortcuts",
            body: "Open tabs, jump to the address bar, search commands, or split panes without reaching for the mouse.",
            keyHints: [
                ("⌘T", "New tab"),
                ("⌘L", "Address bar"),
                ("⌘K", "Commands"),
                ("⌘D", "Split view"),
            ]
        ),
        Step(
            symbolName: "lock.shield",
            title: "Ready when you are",
            body: "Optional AI and developer tools stay off until you connect them, and sensitive actions always require your approval. An empty tab is waiting right below.",
            keyHints: []
        ),
    ]

    private static var activePanel: NSPanel?

    static var isPresented: Bool { activePanel != nil }

    static func present(over window: NSWindow?, completion: @escaping @MainActor (Bool) -> Void) {
        guard activePanel == nil else { return }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.title = "Welcome to Kestrel"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = KestrelTheme.ground
        activePanel = panel

        let root = NSView(frame: panel.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        root.wantsLayer = true
        root.layer?.backgroundColor = KestrelTheme.ground.cgColor
        panel.contentView = root

        let stripe = NSView()
        stripe.wantsLayer = true
        stripe.layer?.backgroundColor = KestrelTheme.accent.cgColor

        let stepCounter = NSTextField(labelWithString: "")
        stepCounter.font = KestrelTheme.monoFont(size: 11, weight: .medium)
        stepCounter.textColor = KestrelTheme.inkMuted

        let progressStack = NSStackView()
        progressStack.orientation = .horizontal
        progressStack.spacing = 6
        var segments: [NSView] = []
        for _ in steps {
            let seg = NSView()
            seg.wantsLayer = true
            seg.layer?.cornerRadius = 2
            seg.translatesAutoresizingMaskIntoConstraints = false
            seg.widthAnchor.constraint(equalToConstant: 24).isActive = true
            seg.heightAnchor.constraint(equalToConstant: 4).isActive = true
            progressStack.addArrangedSubview(seg)
            segments.append(seg)
        }

        let headerRow = NSStackView(views: [stepCounter, NSView(), progressStack])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY

        let iconBox = NSView()
        iconBox.wantsLayer = true
        iconBox.layer?.cornerRadius = 11
        iconBox.layer?.backgroundColor = KestrelTheme.surface.cgColor
        iconBox.layer?.borderWidth = 1
        iconBox.layer?.borderColor = KestrelTheme.hairline.cgColor

        let iconView = NSImageView()
        iconView.contentTintColor = KestrelTheme.accent
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(iconView)
        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 46),
            iconBox.heightAnchor.constraint(equalToConstant: 46),
            iconView.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 22),
            iconView.heightAnchor.constraint(equalToConstant: 22),
        ])

        let heading = NSTextField(labelWithString: "")
        heading.font = KestrelTheme.uiFont(size: 20, weight: .semibold)
        heading.textColor = KestrelTheme.ink

        let bodyLabel = NSTextField(wrappingLabelWithString: "")
        bodyLabel.font = KestrelTheme.uiFont(size: 13.5, weight: .regular)
        bodyLabel.textColor = KestrelTheme.inkMuted
        bodyLabel.maximumNumberOfLines = 4
        bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hintsStack = NSStackView()
        hintsStack.orientation = .horizontal
        hintsStack.spacing = 8
        hintsStack.alignment = .centerY
        hintsStack.isHidden = true

        let divider = NSBox()
        divider.boxType = .separator

        let skipBtn = NSButton(title: "Skip", target: nil, action: nil)
        skipBtn.isBordered = false
        skipBtn.font = KestrelTheme.uiFont(size: 12.5, weight: .medium)
        skipBtn.contentTintColor = KestrelTheme.inkMuted
        skipBtn.keyEquivalent = "\u{1b}"

        let backBtn = NSButton(title: "Back", target: nil, action: nil)
        backBtn.bezelStyle = .rounded

        let nextBtn = NSButton(title: "Next", target: nil, action: nil)
        nextBtn.bezelStyle = .rounded
        nextBtn.keyEquivalent = "\r"
        nextBtn.contentTintColor = KestrelTheme.accent

        let rightBtns = NSStackView(views: [backBtn, nextBtn])
        rightBtns.orientation = .horizontal
        rightBtns.spacing = 8

        let footerRow = NSStackView(views: [skipBtn, NSView(), rightBtns])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY

        [stripe, headerRow, iconBox, heading, bodyLabel, hintsStack, divider, footerRow].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            stripe.topAnchor.constraint(equalTo: root.topAnchor),
            stripe.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stripe.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stripe.heightAnchor.constraint(equalToConstant: 3),

            headerRow.topAnchor.constraint(equalTo: stripe.bottomAnchor, constant: 20),
            headerRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 26),
            headerRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -26),

            iconBox.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 22),
            iconBox.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),

            heading.topAnchor.constraint(equalTo: iconBox.bottomAnchor, constant: 16),
            heading.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            heading.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            bodyLabel.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            bodyLabel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            bodyLabel.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            hintsStack.topAnchor.constraint(equalTo: bodyLabel.bottomAnchor, constant: 16),
            hintsStack.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            hintsStack.trailingAnchor.constraint(lessThanOrEqualTo: headerRow.trailingAnchor),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: footerRow.topAnchor, constant: -14),

            footerRow.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            footerRow.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            footerRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        @MainActor
        final class Controller: NSObject {
            var index = 0
            let render: (Int) -> Void
            let finish: (Bool) -> Void

            init(render: @escaping (Int) -> Void, finish: @escaping (Bool) -> Void) {
                self.render = render
                self.finish = finish
            }

            @objc func backTapped() {
                guard index > 0 else { return }
                index -= 1
                render(index)
            }

            @objc func nextTapped() {
                if index + 1 < GuidedTourSheetPresenter.steps.count {
                    index += 1
                    render(index)
                } else {
                    finish(true)
                }
            }

            @objc func skipTapped() {
                finish(false)
            }
        }

        let renderStep: (Int) -> Void = { idx in
            let step = steps[idx]
            let total = steps.count
            stepCounter.stringValue = "Step \(idx + 1) of \(total)"
            for (i, seg) in segments.enumerated() {
                seg.layer?.backgroundColor = (i <= idx ? KestrelTheme.accent : KestrelTheme.hairline).cgColor
            }
            let symCfg = NSImage.SymbolConfiguration(pointSize: 20, weight: .medium)
            iconView.image = NSImage(systemSymbolName: step.symbolName, accessibilityDescription: step.title)?
                .withSymbolConfiguration(symCfg)
            heading.stringValue = step.title
            bodyLabel.stringValue = step.body

            hintsStack.arrangedSubviews.forEach { view in
                hintsStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            if step.keyHints.isEmpty {
                hintsStack.isHidden = true
            } else {
                for hint in step.keyHints {
                    hintsStack.addArrangedSubview(makeKeyHintChip(key: hint.key, label: hint.label))
                }
                hintsStack.isHidden = false
            }

            backBtn.isHidden = idx == 0
            nextBtn.title = (idx + 1 == total) ? "Open New Tab" : "Next"
        }

        var retained: Controller?
        let finish: (Bool) -> Void = { completed in
            let r = retained
            retained = nil
            _ = r
            activePanel = nil
            if let window {
                window.endSheet(panel)
            } else {
                panel.close()
                NSApp.stopModal()
            }
            Task { @MainActor in
                completion(completed)
            }
        }

        let controller = Controller(render: renderStep, finish: finish)
        retained = controller
        skipBtn.target = controller
        skipBtn.action = #selector(Controller.skipTapped)
        backBtn.target = controller
        backBtn.action = #selector(Controller.backTapped)
        nextBtn.target = controller
        nextBtn.action = #selector(Controller.nextTapped)

        renderStep(0)

        if let window {
            window.beginSheet(panel)
        } else {
            panel.center()
            NSApp.runModal(for: panel)
        }
    }

    private static func makeKeyHintChip(key: String, label: String) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.backgroundColor = KestrelTheme.surface.cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = KestrelTheme.hairline.cgColor
        box.translatesAutoresizingMaskIntoConstraints = false

        let keyLbl = NSTextField(labelWithString: key)
        keyLbl.font = KestrelTheme.monoFont(size: 11, weight: .semibold)
        keyLbl.textColor = KestrelTheme.accent

        let textLbl = NSTextField(labelWithString: label)
        textLbl.font = KestrelTheme.uiFont(size: 11, weight: .medium)
        textLbl.textColor = KestrelTheme.inkMuted

        let stack = NSStackView(views: [keyLbl, textLbl])
        stack.orientation = .horizontal
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -5),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
        ])
        return box
    }
}
