import AppKit
import Security

/// Per-origin permissions managed by Kestrel's Site-Info popover.
enum SitePermissionKind: String, Codable, CaseIterable, Sendable {
    case camera
    case microphone
    case geolocation
    case motion

    /// True only for permissions backed by a public macOS `WKUIDelegate` interception hook.
    var isEnforceableInKestrel: Bool {
        switch self {
        case .camera, .microphone: return true
        case .geolocation, .motion: return false
        }
    }

    /// Permissions surfaced in the macOS Site-Info popover (omits `motion`, which is
    /// `API_UNAVAILABLE(macos)` in the macOS 15.4 WebKit SDK).
    static let macOSVisibleCases: [SitePermissionKind] = [.camera, .microphone, .geolocation]

    var displayName: String {
        switch self {
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .geolocation: return "Location"
        case .motion: return "Motion"
        }
    }

    var symbolName: String {
        switch self {
        case .camera: return "video"
        case .microphone: return "mic"
        case .geolocation: return "location"
        case .motion: return "gyroscope"
        }
    }
}

enum SitePermissionDecision: String, Codable, Sendable {
    case allow
    case deny

    var displayName: String {
        switch self {
        case .allow: return "Allowed"
        case .deny: return "Denied"
        }
    }
}

enum SiteConnectionState: String, Equatable, Sendable {
    case secure
    case insecure
    case internalPage
    case untrusted
    case other
}

struct SiteCertificateSummary: Equatable, Sendable {
    let subject: String
    let issuer: String?
    let isTrusted: Bool
    let errorReason: String?

    /// Extracts leaf subject and immediate issuer using modern public Security APIs only.
    nonisolated static func extract(
        from trust: SecTrust,
        isTrusted: Bool,
        errorReason: String? = nil
    ) -> SiteCertificateSummary? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let subject = (SecCertificateCopySubjectSummary(leaf) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let subject, !subject.isEmpty else { return nil }
        let issuer: String?
        if chain.count > 1 {
            let raw = (SecCertificateCopySubjectSummary(chain[1]) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
            issuer = (raw?.isEmpty == false) ? raw : nil
        } else {
            issuer = nil
        }
        return SiteCertificateSummary(
            subject: subject,
            issuer: issuer,
            isTrusted: isTrusted,
            errorReason: errorReason
        )
    }

    nonisolated static func classifyTLSError(_ error: Error?) -> String {
        SiteInfoSnapshot.classifyTLSError(error)
    }
}

/// Pure testable model summarizing TLS status, controls, and saved permissions for the Omnibox popover.
struct SiteInfoSnapshot: Equatable, Sendable {
    let urlString: String
    let scheme: String
    let host: String
    let connectionState: SiteConnectionState
    let statusTitle: String
    let statusDetail: String
    let symbolName: String
    let isShieldEnabled: Bool
    let isLockdown: Bool
    let customization: SiteCustomization
    let certificateSummary: SiteCertificateSummary?
    let permissions: [SitePermissionKind: SitePermissionDecision]
    let canToggleSiteControls: Bool

    nonisolated static func build(
        urlString: String,
        isShieldEnabled: Bool,
        isLockdown: Bool,
        certificateSummary: SiteCertificateSummary?,
        permissions: [SitePermissionKind: SitePermissionDecision],
        customization: SiteCustomization = SiteCustomization()
    ) -> SiteInfoSnapshot {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = URL(string: trimmed)
        let scheme = (parsed?.scheme ?? "").lowercased()
        let host = (parsed?.host ?? "").lowercased()

        if scheme == "kestrel" {
            return SiteInfoSnapshot(
                urlString: trimmed,
                scheme: scheme,
                host: host.isEmpty ? "kestrel" : host,
                connectionState: .internalPage,
                statusTitle: "Internal Kestrel page",
                statusDetail: "Served locally inside Kestrel without network access.",
                symbolName: "terminal",
                isShieldEnabled: isShieldEnabled,
                isLockdown: isLockdown,
                customization: customization,
                certificateSummary: nil,
                permissions: [:],
                canToggleSiteControls: false
            )
        }

        if scheme == "https" && !host.isEmpty {
            if let cert = certificateSummary, !cert.isTrusted {
                let reason = cert.errorReason ?? "The TLS certificate could not be verified."
                return SiteInfoSnapshot(
                    urlString: trimmed,
                    scheme: scheme,
                    host: host,
                    connectionState: .untrusted,
                    statusTitle: "Certificate not trusted",
                    statusDetail: reason,
                    symbolName: "exclamationmark.shield.fill",
                    isShieldEnabled: isShieldEnabled,
                    isLockdown: isLockdown,
                    customization: customization,
                    certificateSummary: cert,
                    permissions: permissions,
                    canToggleSiteControls: true
                )
            }

            let detail: String
            if let cert = certificateSummary {
                if let issuer = cert.issuer, !issuer.isEmpty {
                    detail = "Encrypted with HTTPS. Issued to \(cert.subject) by \(issuer)."
                } else {
                    detail = "Encrypted with HTTPS. Issued to \(cert.subject)."
                }
            } else {
                detail = "Encrypted with HTTPS."
            }
            return SiteInfoSnapshot(
                urlString: trimmed,
                scheme: scheme,
                host: host,
                connectionState: .secure,
                statusTitle: "Connection is secure",
                statusDetail: detail,
                symbolName: "lock.fill",
                isShieldEnabled: isShieldEnabled,
                isLockdown: isLockdown,
                customization: customization,
                certificateSummary: certificateSummary,
                permissions: permissions,
                canToggleSiteControls: true
            )
        }

        if scheme == "http" && !host.isEmpty {
            return SiteInfoSnapshot(
                urlString: trimmed,
                scheme: scheme,
                host: host,
                connectionState: .insecure,
                statusTitle: "Not secure (HTTP)",
                statusDetail: "Traffic on this site is not encrypted.",
                symbolName: "exclamationmark.triangle.fill",
                isShieldEnabled: isShieldEnabled,
                isLockdown: isLockdown,
                customization: customization,
                certificateSummary: nil,
                permissions: permissions,
                canToggleSiteControls: true
            )
        }

        return SiteInfoSnapshot(
            urlString: trimmed,
            scheme: scheme,
            host: host,
            connectionState: .other,
            statusTitle: "No active website",
            statusDetail: "Open an HTTP or HTTPS page to inspect connection security.",
            symbolName: "globe",
            isShieldEnabled: isShieldEnabled,
            isLockdown: isLockdown,
            customization: customization,
            certificateSummary: nil,
            permissions: [:],
            canToggleSiteControls: false
        )
    }

    nonisolated static func classifyTLSError(_ error: Error?) -> String {
        guard let error else {
            return "The server's TLS certificate could not be verified."
        }
        let nsError = error as NSError
        let code = nsError.code
        let desc = nsError.localizedDescription.lowercased()

        if code == NSURLErrorServerCertificateHasBadDate
            || code == NSURLErrorServerCertificateNotYetValid
            || desc.contains("expired")
            || desc.contains("not yet valid")
            || desc.contains("validity") {
            return "The server's TLS certificate has expired or is not yet valid."
        }
        if code == Int(errSSLHostNameMismatch)
            || desc.contains("hostname")
            || desc.contains("host name")
            || desc.contains("name mismatch") {
            return "The server's TLS certificate does not match this hostname."
        }
        if code == Int(errSSLXCertChainInvalid)
            || code == NSURLErrorServerCertificateUntrusted
            || code == NSURLErrorServerCertificateHasUnknownRoot
            || code == Int(errSecNotTrusted)
            || desc.contains("untrusted")
            || desc.contains("not trusted")
            || desc.contains("self-signed")
            || desc.contains("unknown root") {
            return "The server's TLS certificate is untrusted or signed by an unknown authority."
        }
        if desc.contains("revoked") {
            return "The server's TLS certificate has been revoked."
        }
        let cleaned = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "The server's TLS certificate could not be verified." : cleaned
    }

    nonisolated static func classifyTLSError(_ cfError: CFError?) -> String {
        guard let cfError else {
            return classifyTLSError(nil as Error?)
        }
        return classifyTLSError(cfError as Error)
    }

    /// Strict domain boundary matcher so clearing `example.com` never matches `notexample.com`.
    nonisolated static func matchesHost(recordDisplayName: String, targetHost: String) -> Bool {
        let rec = recordDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let host = targetHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rec.isEmpty, !host.isEmpty else { return false }
        return rec == host || rec.hasSuffix(".\(host)") || host.hasSuffix(".\(rec)")
    }
}

/// Architectural popover anchored to the Omnibox security icon for TLS info, Shields,
/// JS Lockdown, saved site permissions, and per-host cookie/site-data clearing.
@MainActor
final class SiteInfoPopoverController: NSViewController {
    private let popover = NSPopover()
    private let rootStack = NSStackView()
    private let statusIcon = NSImageView()
    private let hostLabel = NSTextField(labelWithString: "")
    private let statusTitleLabel = NSTextField(labelWithString: "")
    private let statusDetailLabel = NSTextField(wrappingLabelWithString: "")
    private let shieldBtn = NSButton()
    private let lockdownBtn = NSButton()
    private let forceDarkCheck = NSButton(checkboxWithTitle: "Force dark mode on this site", target: nil, action: nil)
    private let killStickyCheck = NSButton(checkboxWithTitle: "Remove sticky / fixed headers", target: nil, action: nil)
    private let unlockCopyCheck = NSButton(checkboxWithTitle: "Unlock copy, paste & right-click", target: nil, action: nil)
    private let blockWebfontsCheck = NSButton(checkboxWithTitle: "Block webfonts (system font)", target: nil, action: nil)
    private let blockJSCheck = NSButton(checkboxWithTitle: "Block JavaScript for this site", target: nil, action: nil)
    private let permissionsStack = NSStackView()
    private let resetPermissionsBtn = NSButton()
    private let clearDataBtn = NSButton()
    private let feedbackLabel = NSTextField(wrappingLabelWithString: "")
    private let controlsSection = NSStackView()
    private let permissionsSection = NSStackView()
    private let dataSection = NSStackView()

    private var currentSnapshot: SiteInfoSnapshot?

    var onToggleShield: (() -> Void)?
    var onToggleLockdown: (() -> Void)?
    var onUpdateCustomization: ((String, SiteCustomization) -> Void)?
    var onResetPermissions: ((String) -> Void)?
    var onClearSiteData: ((String) -> Void)?

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
        container.wantsLayer = true
        container.layer?.backgroundColor = KestrelTheme.surface.cgColor

        statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 20).isActive = true

        hostLabel.font = KestrelTheme.uiFont(size: 13.5, weight: .semibold)
        hostLabel.textColor = KestrelTheme.ink
        hostLabel.lineBreakMode = .byTruncatingMiddle

        statusTitleLabel.font = KestrelTheme.uiFont(size: 12, weight: .medium)
        statusTitleLabel.textColor = KestrelTheme.ink

        statusDetailLabel.font = KestrelTheme.uiFont(size: 11.5)
        statusDetailLabel.textColor = KestrelTheme.inkMuted
        statusDetailLabel.maximumNumberOfLines = 4

        let headingText = NSStackView(views: [hostLabel, statusTitleLabel])
        headingText.orientation = .vertical
        headingText.alignment = .leading
        headingText.spacing = 1

        let headerRow = NSStackView(views: [statusIcon, headingText])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10

        shieldBtn.bezelStyle = .rounded
        shieldBtn.font = KestrelTheme.uiFont(size: 12, weight: .medium)
        shieldBtn.target = self
        shieldBtn.action = #selector(shieldTapped)

        lockdownBtn.bezelStyle = .rounded
        lockdownBtn.font = KestrelTheme.uiFont(size: 12, weight: .medium)
        lockdownBtn.target = self
        lockdownBtn.action = #selector(lockdownTapped)

        [forceDarkCheck, killStickyCheck, unlockCopyCheck, blockWebfontsCheck, blockJSCheck].forEach { chk in
            chk.font = KestrelTheme.uiFont(size: 11.5)
            chk.target = self
            chk.action = #selector(customizationChanged)
        }

        let controlsRule = makeRule()
        controlsSection.orientation = .vertical
        controlsSection.alignment = .leading
        controlsSection.spacing = 6
        controlsSection.addArrangedSubview(controlsRule)
        controlsSection.addArrangedSubview(shieldBtn)
        controlsSection.addArrangedSubview(lockdownBtn)
        controlsSection.addArrangedSubview(forceDarkCheck)
        controlsSection.addArrangedSubview(killStickyCheck)
        controlsSection.addArrangedSubview(unlockCopyCheck)
        controlsSection.addArrangedSubview(blockWebfontsCheck)
        controlsSection.addArrangedSubview(blockJSCheck)

        let permHeading = NSTextField(labelWithString: "Site permissions")
        permHeading.font = KestrelTheme.uiFont(size: 11.5, weight: .semibold)
        permHeading.textColor = KestrelTheme.inkMuted

        permissionsStack.orientation = .vertical
        permissionsStack.alignment = .leading
        permissionsStack.spacing = 4

        resetPermissionsBtn.title = "Reset Permissions"
        resetPermissionsBtn.bezelStyle = .rounded
        resetPermissionsBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        resetPermissionsBtn.target = self
        resetPermissionsBtn.action = #selector(resetPermissionsTapped)

        let permRule = makeRule()
        permissionsSection.orientation = .vertical
        permissionsSection.alignment = .leading
        permissionsSection.spacing = 6
        permissionsSection.addArrangedSubview(permRule)
        permissionsSection.addArrangedSubview(permHeading)
        permissionsSection.addArrangedSubview(permissionsStack)
        permissionsSection.addArrangedSubview(resetPermissionsBtn)

        clearDataBtn.title = "Clear Cookies & Site Data for This Site"
        clearDataBtn.toolTip = "Clears cookies, cache, and storage for matching domain records (including parent/subdomains)."
        clearDataBtn.bezelStyle = .rounded
        clearDataBtn.font = KestrelTheme.uiFont(size: 11.5, weight: .medium)
        clearDataBtn.contentTintColor = KestrelTheme.danger
        clearDataBtn.target = self
        clearDataBtn.action = #selector(clearDataTapped)

        let clearDataHint = NSTextField(wrappingLabelWithString: "Matches this host's domain record (may include subdomains).")
        clearDataHint.font = KestrelTheme.uiFont(size: 10.5)
        clearDataHint.textColor = KestrelTheme.inkMuted
        clearDataHint.maximumNumberOfLines = 2

        feedbackLabel.font = KestrelTheme.monoFont(size: 10.5)
        feedbackLabel.textColor = KestrelTheme.inkMuted
        feedbackLabel.maximumNumberOfLines = 2
        feedbackLabel.isHidden = true

        let dataRule = makeRule()
        dataSection.orientation = .vertical
        dataSection.alignment = .leading
        dataSection.spacing = 6
        dataSection.addArrangedSubview(dataRule)
        dataSection.addArrangedSubview(clearDataBtn)
        dataSection.addArrangedSubview(clearDataHint)
        dataSection.addArrangedSubview(feedbackLabel)

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(headerRow)
        rootStack.addArrangedSubview(statusDetailLabel)
        rootStack.addArrangedSubview(controlsSection)
        rootStack.addArrangedSubview(permissionsSection)
        rootStack.addArrangedSubview(dataSection)

        container.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            rootStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            rootStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            rootStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            container.widthAnchor.constraint(equalToConstant: 320),
            headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            statusDetailLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            controlsSection.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            controlsRule.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            permissionsSection.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            permRule.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            permissionsStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            dataSection.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            dataRule.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            shieldBtn.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            lockdownBtn.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            resetPermissionsBtn.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            clearDataBtn.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            clearDataHint.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            feedbackLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
        ])

        self.view = container
        popover.behavior = .transient
        popover.contentViewController = self
    }

    private func makeRule() -> NSBox {
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false
        return rule
    }

    var isShown: Bool { popover.isShown }

    func close() {
        popover.performClose(nil)
    }

    func show(snapshot: SiteInfoSnapshot, relativeTo anchor: NSView) {
        loadViewIfNeeded()
        feedbackLabel.stringValue = ""
        feedbackLabel.isHidden = true
        apply(snapshot: snapshot)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    func update(snapshot: SiteInfoSnapshot) {
        loadViewIfNeeded()
        apply(snapshot: snapshot)
    }

    func setFeedback(_ message: String, isError: Bool = false) {
        loadViewIfNeeded()
        feedbackLabel.stringValue = message
        feedbackLabel.textColor = isError ? KestrelTheme.danger : KestrelTheme.inkMuted
        feedbackLabel.isHidden = message.isEmpty
    }

    private func apply(snapshot: SiteInfoSnapshot) {
        currentSnapshot = snapshot
        view.layer?.backgroundColor = KestrelTheme.surface.cgColor
        hostLabel.textColor = KestrelTheme.ink
        statusDetailLabel.textColor = KestrelTheme.inkMuted

        let displayHost: String
        if !snapshot.host.isEmpty {
            displayHost = snapshot.scheme.isEmpty ? snapshot.host : "\(snapshot.scheme)://\(snapshot.host)"
        } else {
            displayHost = snapshot.urlString.isEmpty ? "New Tab" : snapshot.urlString
        }
        hostLabel.stringValue = displayHost
        statusTitleLabel.stringValue = snapshot.statusTitle
        statusDetailLabel.stringValue = snapshot.statusDetail

        statusIcon.image = NSImage(systemSymbolName: snapshot.symbolName, accessibilityDescription: snapshot.statusTitle)
        switch snapshot.connectionState {
        case .secure, .internalPage:
            statusIcon.contentTintColor = KestrelTheme.accent
            statusTitleLabel.textColor = KestrelTheme.accent
        case .insecure:
            statusIcon.contentTintColor = KestrelTheme.warn
            statusTitleLabel.textColor = KestrelTheme.warn
        case .untrusted:
            statusIcon.contentTintColor = KestrelTheme.danger
            statusTitleLabel.textColor = KestrelTheme.danger
        case .other:
            statusIcon.contentTintColor = KestrelTheme.inkMuted
            statusTitleLabel.textColor = KestrelTheme.inkMuted
        }

        let showControls = snapshot.canToggleSiteControls
        controlsSection.isHidden = !showControls
        permissionsSection.isHidden = !showControls
        dataSection.isHidden = !showControls

        if showControls {
            shieldBtn.title = snapshot.isShieldEnabled
                ? "Pause Shields for This Site"
                : "Enable Shields for This Site"
            shieldBtn.contentTintColor = snapshot.isShieldEnabled ? KestrelTheme.accent : KestrelTheme.warn

            lockdownBtn.title = snapshot.isLockdown
                ? "Resume JavaScript on This Tab"
                : "Pause JavaScript on This Tab"
            lockdownBtn.contentTintColor = snapshot.isLockdown ? KestrelTheme.danger : KestrelTheme.ink

            forceDarkCheck.state = snapshot.customization.forceDark ? .on : .off
            killStickyCheck.state = snapshot.customization.killSticky ? .on : .off
            unlockCopyCheck.state = snapshot.customization.unlockCopyPaste ? .on : .off
            blockWebfontsCheck.state = snapshot.customization.blockWebfonts ? .on : .off
            blockJSCheck.state = snapshot.customization.blockJS ? .on : .off

            permissionsStack.arrangedSubviews.forEach {
                permissionsStack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            for kind in SitePermissionKind.macOSVisibleCases {
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 6

                let icon = NSImageView()
                icon.image = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: kind.displayName)
                icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
                icon.contentTintColor = KestrelTheme.inkMuted
                icon.translatesAutoresizingMaskIntoConstraints = false
                icon.widthAnchor.constraint(equalToConstant: 14).isActive = true

                let nameLabel = NSTextField(labelWithString: kind.displayName)
                nameLabel.font = KestrelTheme.uiFont(size: 11.5)
                nameLabel.textColor = KestrelTheme.ink

                row.addArrangedSubview(icon)
                row.addArrangedSubview(nameLabel)
                row.addArrangedSubview(NSView())

                if kind == .geolocation {
                    let sysBtn = NSButton(title: "macOS Settings…", target: self, action: #selector(openLocationSettingsTapped))
                    sysBtn.bezelStyle = .inline
                    sysBtn.font = KestrelTheme.uiFont(size: 10.5, weight: .medium)
                    sysBtn.toolTip = "Location access on macOS is enforced by CoreLocation in System Settings."
                    row.addArrangedSubview(sysBtn)
                } else {
                    let valueLabel = NSTextField(labelWithString: permissionLabel(for: kind, decision: snapshot.permissions[kind]))
                    valueLabel.font = KestrelTheme.monoFont(size: 10.5, weight: .medium)
                    switch snapshot.permissions[kind] {
                    case .allow: valueLabel.textColor = KestrelTheme.accent
                    case .deny: valueLabel.textColor = KestrelTheme.danger
                    case nil: valueLabel.textColor = KestrelTheme.inkMuted
                    }
                    row.addArrangedSubview(valueLabel)
                }

                permissionsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: permissionsStack.widthAnchor).isActive = true
            }
            resetPermissionsBtn.isEnabled = snapshot.permissions.keys.contains(where: \.isEnforceableInKestrel)
            clearDataBtn.isEnabled = !snapshot.host.isEmpty
        }
    }

    private func permissionLabel(for kind: SitePermissionKind, decision: SitePermissionDecision?) -> String {
        if let decision { return decision.displayName }
        switch kind {
        case .camera, .microphone: return "Ask"
        case .geolocation, .motion: return "macOS Settings"
        }
    }

    @objc private func openLocationSettingsTapped() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func shieldTapped() { onToggleShield?() }
    @objc private func lockdownTapped() { onToggleLockdown?() }
    @objc private func customizationChanged() {
        guard let host = currentSnapshot?.host, !host.isEmpty else { return }
        let updated = SiteCustomization(
            forceDark: forceDarkCheck.state == .on,
            killSticky: killStickyCheck.state == .on,
            unlockCopyPaste: unlockCopyCheck.state == .on,
            blockWebfonts: blockWebfontsCheck.state == .on,
            blockJS: blockJSCheck.state == .on
        )
        onUpdateCustomization?(host, updated)
    }
    @objc private func resetPermissionsTapped() {
        guard let host = currentSnapshot?.host, !host.isEmpty else { return }
        onResetPermissions?(host)
    }
    @objc private func clearDataTapped() {
        guard let host = currentSnapshot?.host, !host.isEmpty else { return }
        clearDataBtn.isEnabled = false
        setFeedback("Clearing site data for \(host)…")
        onClearSiteData?(host)
    }
}
