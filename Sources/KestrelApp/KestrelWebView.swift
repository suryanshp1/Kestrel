import AppKit
import WebKit

/// Public AppKit subclass of WKWebView adding native "Inspect Element", "Hide Element…",
/// and "View Page Source" right-click actions with exact CSS viewport coordinates.
/// Uses zero private APIs (pure `NSView.willOpenMenu(_:with:)`).
@MainActor
final class KestrelWebView: WKWebView {
    var onCopyCleanLink: ((_ x: Int, _ y: Int) -> Void)?
    var onDownloadImage: ((_ x: Int, _ y: Int) -> Void)?
    var onInspectElementAtPoint: ((_ x: Int, _ y: Int) -> Void)?
    var onHideElement: (() -> Void)?
    var onViewPageSource: (() -> Void)?

    private var lastMenuPoint: NSPoint = .zero

    static func isDownloadImageMenuItem(_ item: NSMenuItem) -> Bool {
        if item.identifier?.rawValue == "WKMenuItemIdentifierDownloadImage" {
            return true
        }
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.caseInsensitiveCompare("Download Image") == .orderedSame
    }

    static func cssViewportPoint(
        viewPoint: NSPoint,
        boundsHeight: CGFloat,
        isFlipped: Bool,
        pageZoom: CGFloat
    ) -> NSPoint {
        let zoom = max(0.1, pageZoom)
        let rawY = isFlipped ? viewPoint.y : (boundsHeight - viewPoint.y)
        return NSPoint(x: max(0, viewPoint.x / zoom), y: max(0, rawY / zoom))
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        lastMenuPoint = Self.cssViewportPoint(
            viewPoint: local,
            boundsHeight: bounds.height,
            isFlipped: isFlipped,
            pageZoom: pageZoom
        )

        if onDownloadImage != nil,
           let downloadItem = menu.items.first(where: { Self.isDownloadImageMenuItem($0) }) {
            downloadItem.target = self
            downloadItem.action = #selector(handleDownloadImage)
            downloadItem.isEnabled = true
        }

        if let copyLinkIdx = menu.items.firstIndex(where: {
            $0.identifier?.rawValue == "WKMenuItemIdentifierCopyLink" ||
                $0.title.localizedCaseInsensitiveContains("Copy Link")
        }) {
            let cleanItem = NSMenuItem(title: "Copy Clean Link", action: #selector(handleCopyCleanLink), keyEquivalent: "")
            cleanItem.target = self
            menu.insertItem(cleanItem, at: copyLinkIdx + 1)
        }

        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }

        let inspectItem = NSMenuItem(title: "Inspect Element", action: #selector(handleInspectElement), keyEquivalent: "")
        inspectItem.target = self
        menu.addItem(inspectItem)

        let zapItem = NSMenuItem(title: "Hide Element…", action: #selector(handleHideElement), keyEquivalent: "")
        zapItem.target = self
        menu.addItem(zapItem)

        let sourceItem = NSMenuItem(title: "View Page Source", action: #selector(handleViewSource), keyEquivalent: "")
        sourceItem.target = self
        menu.addItem(sourceItem)

        super.willOpenMenu(menu, with: event)
    }

    @objc private func handleCopyCleanLink() {
        onCopyCleanLink?(Int(lastMenuPoint.x.rounded()), Int(lastMenuPoint.y.rounded()))
    }

    @objc private func handleDownloadImage() {
        onDownloadImage?(Int(lastMenuPoint.x.rounded()), Int(lastMenuPoint.y.rounded()))
    }

    @objc private func handleInspectElement() {
        onInspectElementAtPoint?(Int(lastMenuPoint.x.rounded()), Int(lastMenuPoint.y.rounded()))
    }

    @objc private func handleHideElement() {
        onHideElement?()
    }

    @objc private func handleViewSource() {
        onViewPageSource?()
    }
}
