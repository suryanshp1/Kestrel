import AppKit

/// Obscura-inspired Space / Identity editor (proxy template with ${ENV_VAR}, User-Agent override,
/// timezone metadata, allowPrivateNetwork opt-in, and CaMeL policy preset).
@MainActor
final class IdentityEditorPresenter {
    struct Result {
        let name: String
        let policy: AgentPolicy
        let isEphemeral: Bool
        let proxyTemplate: String?
        let userAgentOverride: String?
        let timezone: String?
        let allowPrivateNetwork: Bool
    }

    static func present(
        existing: SpaceModel? = nil,
        over window: NSWindow?,
        completion: @escaping @MainActor (Result?) -> Void
    ) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 390),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = existing == nil ? "Create Space Identity" : "Edit Identity — \(existing!.name)"
        panel.backgroundColor = KestrelTheme.ground

        let root = NSView(frame: panel.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        panel.contentView = root

        let nameField = NSTextField(string: existing?.name ?? "")
        nameField.placeholderString = "Research"
        let proxyField = NSTextField(string: existing?.proxyTemplate ?? "")
        proxyField.placeholderString = "http://user:${PROXY_PASS}@proxy.example:8080"
        proxyField.font = KestrelTheme.monoFont(size: 11.5)
        let uaField = NSTextField(string: existing?.userAgentOverride ?? "")
        uaField.placeholderString = "Optional custom User-Agent"
        let tzField = NSTextField(string: existing?.timezone ?? "")
        tzField.placeholderString = "e.g. America/New_York"

        let policyPop = NSPopUpButton()
        for p in AgentPolicy.allCases { policyPop.addItem(withTitle: p.displayName) }
        if let existing, let idx = AgentPolicy.allCases.firstIndex(of: existing.policy) {
            policyPop.selectItem(at: idx)
        }

        let ephCheck = NSButton(checkboxWithTitle: "Ephemeral store (Agent Sandbox DLP proxy)", target: nil, action: nil)
        ephCheck.state = (existing?.isEphemeral == true) ? .on : .off
        ephCheck.isEnabled = (existing == nil)

        let lanCheck = NSButton(checkboxWithTitle: "Allow Private Network / localhost (SSRF opt-in)", target: nil, action: nil)
        lanCheck.state = (existing?.allowPrivateNetwork == true) ? .on : .off

        let warnLabel = NSTextField(wrappingLabelWithString: "Tip: Use ${ENV_VAR} syntax for proxy passwords so secrets never hit state.json.")
        warnLabel.font = KestrelTheme.uiFont(size: 11)
        warnLabel.textColor = KestrelTheme.inkMuted

        let errorLabel = NSTextField(wrappingLabelWithString: "")
        errorLabel.font = KestrelTheme.uiFont(size: 11, weight: .medium)
        errorLabel.textColor = NSColor.systemRed
        errorLabel.isHidden = true

        func labeled(_ label: String, _ field: NSView) -> NSStackView {
            let lbl = NSTextField(labelWithString: label)
            lbl.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
            lbl.textColor = KestrelTheme.inkMuted
            let s = NSStackView(views: [lbl, field])
            s.orientation = .vertical
            s.alignment = .leading
            s.spacing = 4
            field.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
            return s
        }

        let stack = NSStackView(views: [
            labeled("Identity / Space name", nameField),
            labeled("CaMeL agent policy", policyPop),
            labeled("Proxy template (optional)", proxyField),
            labeled("User-Agent override (optional)", uaField),
            labeled("Timezone metadata (optional)", tzField),
            ephCheck,
            lanCheck,
            warnLabel,
            errorLabel,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let cancelBtn = NSButton(title: "Cancel", target: nil, action: nil)
        let saveBtn = NSButton(title: existing == nil ? "Create Space" : "Save Identity", target: nil, action: nil)
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        let btnRow = NSStackView(views: [cancelBtn, saveBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 8
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        root.addSubview(btnRow)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            btnRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            btnRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        final class Handler: NSObject {
            let finish: (Bool) -> Void
            init(_ finish: @escaping (Bool) -> Void) { self.finish = finish }
            @objc func save() { finish(true) }
            @objc func cancel() { finish(false) }
        }
        var retained: Handler?
        let finish: (Bool) -> Void = { ok in
            if ok {
                let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if name.isEmpty {
                    errorLabel.stringValue = "Enter a name for this Space."
                    errorLabel.isHidden = false
                    return
                }
                let proxy = proxyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !proxy.isEmpty, case .failure(let err) = SpaceProxyParser.parse(proxy) {
                    errorLabel.stringValue = err.userMessage
                    errorLabel.isHidden = false
                    return
                }
                let tz = tzField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tz.isEmpty, SpaceTimezonePolicy.validatedIdentifier(tz) == nil {
                    errorLabel.stringValue = "Unknown IANA timezone (example: America/New_York or UTC)."
                    errorLabel.isHidden = false
                    return
                }
                errorLabel.isHidden = true
            }
            let r = retained; retained = nil; _ = r
            let done = {
                if !ok {
                    completion(nil)
                    return
                }
                let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else {
                    completion(nil)
                    return
                }
                let polIdx = max(0, min(AgentPolicy.allCases.count - 1, policyPop.indexOfSelectedItem))
                let proxy = proxyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                let ua = uaField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                let tz = tzField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                let validatedTZ = SpaceTimezonePolicy.validatedIdentifier(tz)
                completion(Result(
                    name: name,
                    policy: AgentPolicy.allCases[polIdx],
                    isEphemeral: ephCheck.state == .on,
                    proxyTemplate: proxy.isEmpty ? nil : proxy,
                    userAgentOverride: ua.isEmpty ? nil : ua,
                    timezone: validatedTZ,
                    allowPrivateNetwork: lanCheck.state == .on
                ))
            }
            if let window {
                window.endSheet(panel)
            } else {
                panel.close()
                NSApp.stopModal()
            }
            Task { @MainActor in done() }
        }
        let h = Handler(finish)
        retained = h
        saveBtn.target = h
        saveBtn.action = #selector(Handler.save)
        cancelBtn.target = h
        cancelBtn.action = #selector(Handler.cancel)

        if let window {
            window.beginSheet(panel)
            panel.makeFirstResponder(nameField)
        } else {
            panel.center()
            panel.makeFirstResponder(nameField)
            NSApp.runModal(for: panel)
        }
    }
}
