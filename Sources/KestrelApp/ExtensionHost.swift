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

struct PersistedExtensionEntry: Codable, Equatable, Sendable {
    let name: String
    let version: String
    let manifestVersion: Int
    let path: String
    var isEnabled: Bool
    var bookmarkData: Data?
    var consentedPermissions: [String]? = nil
}

/// First-party Apple WKWebExtension (macOS 15.4+) host manager with upfront manifest.json auditing,
/// cross-window shared controller ownership, persistent unpacked extension loading, and explicit
/// per-permission user consent prompts (PRD FR-09).
@MainActor
final class ExtensionHost: NSObject {
    private var _controller: AnyObject?
    private var loadedContexts: [String: AnyObject] = [:]
    private var missingPersistedEntries: [PersistedExtensionEntry] = []
    private var consentedPermissionsByPath: [String: [String]] = [:]
    private weak var hostWindow: NSWindow?
    private let persistenceURL: URL?
    private var hasLoadedPersisted = false
    var onExtensionsChanged: (() -> Void)?

    static let referenceCatalog: [ExtensionRecord] = [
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

    private(set) var extensions: [ExtensionRecord] = ExtensionHost.referenceCatalog

    init(persistenceURL: URL? = nil) {
        self.persistenceURL = persistenceURL
        super.init()
    }

    nonisolated static func defaultPersistenceURL(
        in appSupportDir: URL = KestrelPaths.appSupportDirectory
    ) -> URL {
        appSupportDir.appendingPathComponent("extensions.json")
    }

    nonisolated static func canonicalPath(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    nonisolated static func loadPersistedEntries(from url: URL) -> [PersistedExtensionEntry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PersistedExtensionEntry].self, from: data) else {
            return []
        }
        var seen = Set<String>()
        return decoded.filter { entry in
            let cleaned = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.hasPrefix("/") else { return false }
            let canonical = canonicalPath(for: URL(fileURLWithPath: cleaned, isDirectory: true))
            return seen.insert(canonical).inserted
        }
    }

    nonisolated static func savePersistedEntries(_ entries: [PersistedExtensionEntry], to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entries)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func attach(window: NSWindow?) {
        self.hostWindow = window
    }

    /// Shared WKWebExtensionController wired to WKWebViewConfiguration.webExtensionController
    /// for non-ephemeral Spaces across all non-private windows (ADR-01 / FR-09).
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

    func loadPersistedExtensionsIfNeeded() {
        guard !hasLoadedPersisted else { return }
        hasLoadedPersisted = true
        guard let persistenceURL else { return }
        let entries = Self.loadPersistedEntries(from: persistenceURL)
        guard !entries.isEmpty else { return }
        if MDMPolicy.current().disableAgentMode {
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var changed = false
            var unresolved: [PersistedExtensionEntry] = []
            for entry in entries {
                let folder = self.resolveFolderURL(for: entry)
                let canonical = Self.canonicalPath(for: folder)
                let manifestURL = folder.appendingPathComponent("manifest.json")
                guard FileManager.default.fileExists(atPath: manifestURL.path),
                      let raw = try? String(contentsOf: manifestURL, encoding: .utf8),
                      let audit = KestrelCoreBridge.auditExtensionManifest(raw) else {
                    unresolved.append(entry)
                    continue
                }
                var warnings = audit.warnings
                let permissionsExpanded = Self.hasExpandedPermissions(
                    current: audit.permissions,
                    consented: entry.consentedPermissions
                )
                if entry.consentedPermissions == nil {
                    self.consentedPermissionsByPath[canonical] = audit.permissions.sorted()
                } else if let consented = entry.consentedPermissions {
                    self.consentedPermissionsByPath[canonical] = consented.sorted()
                }
                var isEnabled = entry.isEnabled && audit.compatible && !permissionsExpanded
                if permissionsExpanded {
                    warnings.append("Permissions expanded since last consent; disabled until re-approved.")
                }
                var resolvedVersion = entry.version
                if isEnabled {
                    do {
                        let loadedVersion = try await self.loadContext(from: folder)
                        if !loadedVersion.isEmpty && loadedVersion != "local" {
                            resolvedVersion = loadedVersion
                        }
                    } catch {
                        isEnabled = false
                    }
                }
                let rec = ExtensionRecord(
                    id: UUID(),
                    name: audit.name,
                    version: resolvedVersion,
                    manifestVersion: audit.manifest_version,
                    curatedVerified: audit.curated_verified,
                    compatible: audit.compatible,
                    warnings: warnings,
                    isEnabled: isEnabled,
                    bundleURL: folder
                )
                self.upsertRecord(rec)
                changed = true
            }
            self.missingPersistedEntries = unresolved
            if changed {
                self.persistLoadedExtensions()
                self.onExtensionsChanged?()
            }
        }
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
        onExtensionsChanged?()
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
                    let version = try await self?.loadContext(from: folder) ?? "local"
                    let rec = ExtensionRecord(
                        id: UUID(), name: audit.name, version: version,
                        manifestVersion: audit.manifest_version, curatedVerified: audit.curated_verified,
                        compatible: audit.compatible, warnings: audit.warnings, isEnabled: true, bundleURL: folder
                    )
                    if let self {
                        let key = Self.canonicalPath(for: folder)
                        self.consentedPermissionsByPath[key] = audit.permissions.sorted()
                        self.missingPersistedEntries.removeAll { Self.canonicalPath(for: URL(fileURLWithPath: $0.path, isDirectory: true)) == key }
                    }
                    self?.upsertRecord(rec)
                    self?.persistLoadedExtensions()
                    self?.onExtensionsChanged?()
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

    func setExtensionEnabled(_ enabled: Bool, path: String, completion: @escaping @MainActor (String, Bool) -> Void) {
        let canonical = Self.canonicalPath(for: URL(fileURLWithPath: path, isDirectory: true))
        guard let idx = extensions.firstIndex(where: {
            guard let url = $0.bundleURL else { return false }
            return Self.canonicalPath(for: url) == canonical
        }) else {
            completion("Extension not found.", false)
            return
        }
        let rec = extensions[idx]
        guard let folder = rec.bundleURL else {
            completion("Extension folder is unavailable.", false)
            return
        }
        if enabled {
            guard rec.compatible else {
                completion("Cannot enable \(rec.name): incompatible manifest.", false)
                return
            }
            if MDMPolicy.current().disableAgentMode {
                completion("Blocked enabling \(rec.name): managed MDM profile restricts unpacked extensions.", false)
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let manifestURL = folder.appendingPathComponent("manifest.json")
                if let raw = try? String(contentsOf: manifestURL, encoding: .utf8),
                   let audit = KestrelCoreBridge.auditExtensionManifest(raw) {
                    if !audit.compatible {
                        completion("Cannot enable \(rec.name): incompatible manifest.", false)
                        return
                    }
                    if Self.hasExpandedPermissions(current: audit.permissions, consented: self.consentedPermissionsByPath[canonical]) {
                        let consent = NSAlert()
                        consent.alertStyle = .informational
                        consent.messageText = "Allow updated permissions for \(audit.name)?"
                        consent.informativeText = "Requested permissions:\n• " + audit.permissions.joined(separator: "\n• ")
                        consent.addButton(withTitle: "Allow & Enable")
                        consent.addButton(withTitle: "Cancel")
                        if consent.runModal() != .alertFirstButtonReturn {
                            completion("Cancelled enabling \(rec.name) (updated permissions declined).", false)
                            return
                        }
                        self.consentedPermissionsByPath[canonical] = audit.permissions.sorted()
                    }
                }
                do {
                    let version = try await self.loadContext(from: folder)
                    if let curIdx = self.extensions.firstIndex(where: { $0.id == rec.id }) {
                        self.extensions[curIdx].isEnabled = true
                        if !version.isEmpty && version != "local" {
                            let old = self.extensions[curIdx]
                            self.extensions[curIdx] = ExtensionRecord(
                                id: old.id, name: old.name, version: version,
                                manifestVersion: old.manifestVersion, curatedVerified: old.curatedVerified,
                                compatible: old.compatible, warnings: old.warnings, isEnabled: true, bundleURL: old.bundleURL
                            )
                        }
                    }
                    self.persistLoadedExtensions()
                    self.onExtensionsChanged?()
                    completion("Enabled \(rec.name).", true)
                } catch {
                    completion("Could not enable \(rec.name): \(error.localizedDescription)", false)
                }
            }
        } else {
            unloadContext(forPath: canonical)
            extensions[idx].isEnabled = false
            persistLoadedExtensions()
            onExtensionsChanged?()
            completion("Disabled \(rec.name).", true)
        }
    }

    func removeExtension(path: String) -> (message: String, ok: Bool) {
        let canonical = Self.canonicalPath(for: URL(fileURLWithPath: path, isDirectory: true))
        guard let idx = extensions.firstIndex(where: {
            guard let url = $0.bundleURL else { return false }
            return Self.canonicalPath(for: url) == canonical
        }) else {
            return ("Extension not found.", false)
        }
        let name = extensions[idx].name
        unloadContext(forPath: canonical)
        consentedPermissionsByPath.removeValue(forKey: canonical)
        missingPersistedEntries.removeAll { Self.canonicalPath(for: URL(fileURLWithPath: $0.path, isDirectory: true)) == canonical }
        extensions.remove(at: idx)
        persistLoadedExtensions()
        onExtensionsChanged?()
        return ("Removed \(name).", true)
    }

    nonisolated static func hasExpandedPermissions(current: [String], consented: [String]?) -> Bool {
        guard let consented else { return false }
        return !Set(current).isSubset(of: Set(consented))
    }

    nonisolated static func statusLabel(compatible: Bool, isEnabled: Bool, hasBundle: Bool) -> String {
        guard compatible else { return "Unsupported" }
        guard hasBundle else { return "Compatible" }
        return isEnabled ? "Loaded" : "Disabled"
    }

    private func upsertRecord(_ record: ExtensionRecord) {
        if let folder = record.bundleURL {
            let key = Self.canonicalPath(for: folder)
            extensions.removeAll { existing in
                guard let url = existing.bundleURL else { return false }
                return Self.canonicalPath(for: url) == key
            }
        }
        extensions.insert(record, at: 0)
    }

    private func resolveFolderURL(for entry: PersistedExtensionEntry) -> URL {
        if let bookmark = entry.bookmarkData {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                return resolved
            }
        }
        return URL(fileURLWithPath: entry.path, isDirectory: true)
    }

    private func persistLoadedExtensions() {
        guard let persistenceURL else { return }
        var entries: [PersistedExtensionEntry] = extensions.compactMap { rec in
            guard let url = rec.bundleURL else { return nil }
            let canonical = Self.canonicalPath(for: url)
            let bookmark = try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            return PersistedExtensionEntry(
                name: rec.name,
                version: rec.version,
                manifestVersion: rec.manifestVersion,
                path: canonical,
                isEnabled: rec.isEnabled,
                bookmarkData: bookmark,
                consentedPermissions: consentedPermissionsByPath[canonical]
            )
        }
        let presentPaths = Set(entries.map(\.path))
        for missing in missingPersistedEntries {
            let canonical = Self.canonicalPath(for: URL(fileURLWithPath: missing.path, isDirectory: true))
            if !presentPaths.contains(canonical) {
                entries.append(missing)
            }
        }
        try? Self.savePersistedEntries(entries, to: persistenceURL)
    }

    @available(macOS 15.4, *)
    private func loadContext(from folder: URL) async throws -> String {
        let key = Self.canonicalPath(for: folder)
        unloadContext(forPath: key)
        let ext = try await WKWebExtension(resourceBaseURL: folder)
        let ctx = WKWebExtensionContext(for: ext)
        ctx.isInspectable = false
        guard let ctrl = sharedController as? WKWebExtensionController else {
            throw NSError(domain: "KestrelExtensionHost", code: 1, userInfo: [NSLocalizedDescriptionKey: "WKWebExtensionController unavailable"])
        }
        try ctrl.load(ctx)
        loadedContexts[key] = ctx
        return ext.version ?? "local"
    }

    private func unloadContext(forPath canonicalPath: String) {
        guard #available(macOS 15.4, *) else { return }
        if let ctx = loadedContexts.removeValue(forKey: canonicalPath) as? WKWebExtensionContext,
           let ctrl = _controller as? WKWebExtensionController {
            try? ctrl.unload(ctx)
        }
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
