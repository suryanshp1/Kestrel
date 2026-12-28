import AppKit
import Foundation
import WebKit

struct ExtensionRecord: Identifiable, Sendable {
    let id: UUID
    let name: String
    let version: String
    let manifestVersion: Int
    let curatedVerified: Bool
    let compatible: Bool
    let warnings: [String]
    var isEnabled: Bool
    var bundleURL: URL?
}

/// First-party Apple WKWebExtension (macOS 15.4+) host manager with upfront manifest.json auditing
/// and explicit per-permission user consent prompts (PRD FR-09).
@MainActor
final class ExtensionHost: NSObject {
    private var _controller: AnyObject?
    private weak var hostWindow: NSWindow?
    private(set) var extensions: [ExtensionRecord] = [
        ExtensionRecord(id: UUID(), name: "Bitwarden Password Manager", version: "2026.11", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "1Password", version: "8.11", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "Proton Pass", version: "1.30", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "Dark Reader", version: "4.9", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "Refined GitHub", version: "26.10", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "Vimium", version: "2.2", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "Zotero Connector", version: "5.0", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "SponsorBlock", version: "5.11", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "Kagi Search", version: "1.1", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil),
        ExtensionRecord(id: UUID(), name: "Raindrop.io", version: "6.6", manifestVersion: 3, curatedVerified: true, compatible: true, warnings: [], isEnabled: false, bundleURL: nil)
    ]

    func attach(window: NSWindow?) {
        self.hostWindow = window
    }

    /// Shared WKWebExtensionController wired to WKWebViewConfiguration.webExtensionController
    /// for non-ephemeral Spaces (ADR-01 / FR-09).
    var sharedController: AnyObject? {
        if #available(macOS 15.4, *) {
            if _controller == nil {
                let ctrl = WKWebExtensionController()
                ctrl.delegate = self
                _controller = ctrl
            }
            return _controller
        }
        return nil
    }

    func auditAndRegister(manifestJSON: String) -> ExtensionAuditDTO? {
        guard let audit = KestrelCoreBridge.auditExtensionManifest(manifestJSON) else { return nil }
        let rec = ExtensionRecord(
            id: UUID(),
            name: audit.name,
            version: "local",
            manifestVersion: audit.manifest_version,
            curatedVerified: audit.curated_verified,
            compatible: audit.compatible,
            warnings: audit.warnings,
            isEnabled: false,
            bundleURL: nil
        )
        extensions.insert(rec, at: 0)
        return audit
    }

    /// Loads an unpacked Chrome/Firefox extension directory using Apple's native WKWebExtension API.
    func promptAndLoadUnpacked(over window: NSWindow?, completion: @escaping @MainActor (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Select an unpacked extension folder containing manifest.json"
        panel.prompt = "Audit & Load"
        let runHandler: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard resp == .OK, let folder = panel.url else {
                completion("Extension load cancelled.")
                return
            }
            Task { @MainActor in
                let manifestURL = folder.appendingPathComponent("manifest.json")
                guard let raw = try? String(contentsOf: manifestURL, encoding: .utf8),
                      let audit = KestrelCoreBridge.auditExtensionManifest(raw) else {
                    completion("Could not read manifest.json in \(folder.lastPathComponent).")
                    return
                }
                if MDMPolicy.current().disableAgentMode {
                    completion("Blocked loading \(audit.name): managed MDM profile restricts unpacked extensions.")
                    return
                }
                if !audit.compatible {
                    completion("Blocked load of \(audit.name) due to unsupported/deprecated APIs: \(audit.unsupported_apis.joined(separator: ", ")).")
                    return
                }
                // Explicit per-permission user consent prompt (PRD FR-09 / OWASP ASI04).
                if !audit.permissions.isEmpty {
                    let consent = NSAlert()
                    consent.alertStyle = .informational
                    consent.messageText = "Allow permissions for \(audit.name)?"
                    consent.informativeText = "Requested permissions:\n• " + audit.permissions.joined(separator: "\n• ")
                    consent.addButton(withTitle: "Allow & Load")
                    consent.addButton(withTitle: "Cancel")
                    if consent.runModal() != .alertFirstButtonReturn {
                        completion("Cancelled loading \(audit.name) (permissions declined).")
                        return
                    }
                }
                guard #available(macOS 15.4, *) else {
                    completion("WKWebExtension requires macOS 15.4 or later.")
                    return
                }
                do {
                    let ext = try await WKWebExtension(resourceBaseURL: folder)
                    let ctx = WKWebExtensionContext(for: ext)
                    ctx.isInspectable = false
                    let ctrl = self?.sharedController as? WKWebExtensionController
                    try ctrl?.load(ctx)
                    let rec = ExtensionRecord(
                        id: UUID(), name: audit.name, version: ext.version ?? "local",
                        manifestVersion: audit.manifest_version, curatedVerified: audit.curated_verified,
                        compatible: audit.compatible, warnings: audit.warnings, isEnabled: true, bundleURL: folder
                    )
                    self?.extensions.insert(rec, at: 0)
                    completion("Loaded \(audit.name) via Apple WKWebExtension (MV\(audit.manifest_version)).")
                } catch {
                    completion("WKWebExtension load error: \(error.localizedDescription)")
                }
            }
        }
        if let window {
            self.hostWindow = window
            panel.beginSheetModal(for: window, completionHandler: runHandler)
        } else {
            runHandler(panel.runModal())
        }
    }

    nonisolated static func statusLabel(compatible: Bool, isEnabled: Bool, hasBundle: Bool) -> String {
        guard compatible else { return "Unsupported" }
        return (isEnabled && hasBundle) ? "Loaded" : "Compatible"
    }

    private func confirmExtensionGrant(
        title: String,
        items: [String],
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard !items.isEmpty, let window = hostWindow ?? NSApp.keyWindow else {
            completion(false)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = "• " + items.sorted().joined(separator: "\n• ")
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Deny")
        alert.beginSheetModal(for: window) { resp in
            completion(resp == .alertFirstButtonReturn)
        }
    }
}

@available(macOS 15.4, *)
extension ExtensionHost: WKWebExtensionControllerDelegate {
    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        let name = extensionContext.webExtension.displayName ?? "Extension"
        let labels = permissions.map(\.rawValue)
        confirmExtensionGrant(title: "Allow \(name) permissions?", items: labels) { allowed in
            completionHandler(allowed ? permissions : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        let name = extensionContext.webExtension.displayName ?? "Extension"
        let labels = urls.map(\.absoluteString)
        confirmExtensionGrant(title: "Allow \(name) to access sites?", items: labels) { allowed in
            completionHandler(allowed ? urls : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        let name = extensionContext.webExtension.displayName ?? "Extension"
        let labels = matchPatterns.map(\.string)
        confirmExtensionGrant(title: "Allow \(name) site patterns?", items: labels) { allowed in
            completionHandler(allowed ? matchPatterns : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        presentActionPopup action: WKWebExtension.Action,
        for context: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        guard let popover = action.popupPopover,
              let anchor = (hostWindow ?? NSApp.keyWindow)?.contentView else {
            completionHandler(nil)
            return
        }
        popover.show(relativeTo: NSRect(x: anchor.bounds.midX, y: anchor.bounds.maxY - 46, width: 1, height: 1), of: anchor, preferredEdge: .minY)
        completionHandler(nil)
    }
}
