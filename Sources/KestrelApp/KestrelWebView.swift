import AppKit
import WebKit

/// Public AppKit subclass of WKWebView adding native "Inspect Element", "Hide Element…",
/// and "View Page Source" right-click actions with exact CSS viewport coordinates.
/// Uses zero private APIs (pure `NSView.willOpenMenu(_:with:)`).
@MainActor
final class KestrelWebView: WKWebView {
    var onCopyCleanLink: ((_ x: Int, _ y: Int) -> Void)?
    var onInspectElementAtPoint: ((_ x: Int, _ y: Int) -> Void)?
    var onHideElement: (() -> Void)?
    var onViewPageSource: (() -> Void)?

    private var lastMenuPoint: NSPoint = .zero

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let cssY = isFlipped ? local.y : (bounds.height - local.y)
        lastMenuPoint = NSPoint(x: max(0, local.x), y: max(0, cssY))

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
