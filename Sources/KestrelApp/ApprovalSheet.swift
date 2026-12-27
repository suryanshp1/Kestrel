import AppKit

/// Deterministic CaMeL HITL Approval Sheet (OWASP ASI09).
/// Custom NSPanel sheet stripping all persuasive agent prose and rendering strictly structured fields:
/// Risk stripe, Action, Target Domain, Data Origin, Risk Level, and monospace Payload Preview.
@MainActor
final class ApprovalSheetPresenter {
    /// Strips Unicode BiDi override/isolate characters and control characters to prevent visual spoofing.
    static func sanitizeDisplayText(_ text: String) -> String {
        String(text.unicodeScalars.filter { scalar in
            let v = scalar.value
            if (0x200B...0x200F).contains(v) || (0x202A...0x202E).contains(v) || (0x2060...0x2069).contains(v) || v == 0xFEFF || (0xE0000...0xE007F).contains(v) {
                return false
            }
            if v < 0x20 && v != 0x0A && v != 0x09 { return false }
            return true
        })
    }

    static func present(request: ApprovalRequest, over window: NSWindow?) {
        let isCritical = request.riskLevel.lowercased() == "critical"
        let accentColor = isCritical ? KestrelTheme.danger : KestrelTheme.warn

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.title = "Approve agent action"
        panel.backgroundColor = KestrelTheme.ground

        let root = NSView(frame: panel.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        panel.contentView = root

        let stripe = NSView()
        stripe.wantsLayer = true
        stripe.layer?.backgroundColor = accentColor.cgColor
        stripe.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: "Approve agent action")
        heading.font = KestrelTheme.uiFont(size: 15, weight: .semibold)
        heading.textColor = KestrelTheme.ink

        let badge = NSTextField(labelWithString: "Deterministic sheet — persuasive agent prose stripped (ASI09)")
        badge.font = KestrelTheme.monoFont(size: 10.5, weight: .medium)
        badge.textColor = accentColor

        let safeAction = sanitizeDisplayText(request.action)
        let safeDomain = sanitizeDisplayText(request.targetDomain)
        let safeOrigin = sanitizeDisplayText(request.dataOrigin)
        let safeRisk = sanitizeDisplayText(request.riskLevel).uppercased()
        let safePreview = sanitizeDisplayText(request.payloadPreview)

        let grid = NSGridView(views: [
            [fieldLabel("Action"), fieldValue(safeAction, mono: true)],
            [fieldLabel("Target domain"), fieldValue(safeDomain, mono: true)],
            [fieldLabel("Data origin"), fieldValue(safeOrigin, mono: false)],
            [fieldLabel("Risk level"), fieldValue(safeRisk, mono: true, color: accentColor)],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 14
        grid.column(at: 0).xPlacement = .trailing
        grid.translatesAutoresizingMaskIntoConstraints = false

        let payloadLbl = fieldLabel("Payload preview")
        let payloadView = NSTextView()
        payloadView.isEditable = false
        payloadView.isSelectable = true
        payloadView.font = KestrelTheme.monoFont(size: 11.5)
        payloadView.textColor = KestrelTheme.ink
        payloadView.backgroundColor = KestrelTheme.surface
        payloadView.string = safePreview.isEmpty ? "(empty)" : safePreview
        payloadView.textContainerInset = NSSize(width: 8, height: 8)

        let payloadScroll = NSScrollView()
        payloadScroll.documentView = payloadView
        payloadScroll.hasVerticalScroller = true
        payloadScroll.borderType = .lineBorder
        payloadScroll.wantsLayer = true
        payloadScroll.layer?.cornerRadius = 5
        payloadScroll.layer?.borderWidth = 1
        payloadScroll.layer?.borderColor = KestrelTheme.hairline.cgColor
        payloadScroll.translatesAutoresizingMaskIntoConstraints = false

        let denyBtn = NSButton(title: "Deny action", target: nil, action: nil)
        denyBtn.bezelStyle = .rounded
        denyBtn.keyEquivalent = "\u{1b}"

        let approveBtn = NSButton(title: "Approve with Touch ID", target: nil, action: nil)
        approveBtn.bezelStyle = .rounded
        approveBtn.contentTintColor = KestrelTheme.accent

        let btnRow = NSStackView(views: [denyBtn, approveBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 8
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        [stripe, heading, badge, grid, payloadLbl, payloadScroll, btnRow].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            stripe.topAnchor.constraint(equalTo: root.topAnchor),
            stripe.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stripe.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stripe.heightAnchor.constraint(equalToConstant: 4),

            heading.topAnchor.constraint(equalTo: stripe.bottomAnchor, constant: 16),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            heading.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            badge.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 3),
            badge.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            badge.trailingAnchor.constraint(equalTo: heading.trailingAnchor),

            grid.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            grid.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: heading.trailingAnchor),

            payloadLbl.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 12),
            payloadLbl.leadingAnchor.constraint(equalTo: heading.leadingAnchor),

            payloadScroll.topAnchor.constraint(equalTo: payloadLbl.bottomAnchor, constant: 5),
            payloadScroll.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            payloadScroll.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            payloadScroll.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -14),
            payloadScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 78),

            btnRow.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            btnRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        final class Handler: NSObject {
            let resolve: (Bool) -> Void
            init(_ resolve: @escaping (Bool) -> Void) { self.resolve = resolve }
            @objc func deny() { resolve(false) }
            @objc func approve() { resolve(true) }
        }
        var retained: Handler?
        let resolve: (Bool) -> Void = { approved in
            let r = retained; retained = nil; _ = r
            if let window {
                window.endSheet(panel)
            } else {
                panel.close()
                NSApp.stopModal()
            }
            Task { @MainActor in
                request.completion(approved)
            }
        }
        let h = Handler(resolve)
        retained = h
        denyBtn.target = h
        denyBtn.action = #selector(Handler.deny)
        approveBtn.target = h
        approveBtn.action = #selector(Handler.approve)

        if let window {
            window.beginSheet(panel)
        } else {
            panel.center()
            NSApp.runModal(for: panel)
        }
    }

    private static func fieldLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        lbl.textColor = KestrelTheme.inkMuted
        return lbl
    }

    private static func fieldValue(_ text: String, mono: Bool, color: NSColor? = nil) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = mono ? KestrelTheme.monoFont(size: 11.5, weight: .medium) : KestrelTheme.uiFont(size: 12)
        lbl.textColor = color ?? KestrelTheme.ink
        lbl.lineBreakMode = .byTruncatingMiddle
        return lbl
    }
}
