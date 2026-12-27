import AppKit

/// Architectural native Box Model diagram rendered directly with AppKit layers/draw.
/// Zero WebView, zero image assets, crisp on Retina in light & dark mode.
@MainActor
final class BoxModelView: NSView {
    private var metrics: DevToolsBoxMetrics = .zero

    override var intrinsicContentSize: NSSize { NSSize(width: 240, height: 112) }

    func update(_ box: DevToolsBoxMetrics) {
        self.metrics = box
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let b = bounds.insetBy(dx: 4, dy: 4)
        guard b.width > 120, b.height > 70 else { return }

        let marginRect = b
        let borderRect = marginRect.insetBy(dx: 22, dy: 16)
        let padRect = borderRect.insetBy(dx: 20, dy: 14)
        let contentRect = padRect.insetBy(dx: 20, dy: 14)

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let marginFill = NSColor(srgbRed: 0.87, green: 0.65, blue: 0.30, alpha: isDark ? 0.16 : 0.18)
        let borderFill = NSColor(srgbRed: 0.72, green: 0.63, blue: 0.42, alpha: isDark ? 0.18 : 0.18)
        let padFill = NSColor(srgbRed: 0.25, green: 0.52, blue: 0.46, alpha: isDark ? 0.18 : 0.15)
        let contentFill = KestrelTheme.accent.withAlphaComponent(isDark ? 0.28 : 0.20)
        let stroke = KestrelTheme.hairline.withAlphaComponent(0.9)

        func drawLayer(_ rect: NSRect, fill: NSColor, dashed: Bool = false) {
            let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            fill.setFill()
            path.fill()
            stroke.setStroke()
            path.lineWidth = 0.75
            if dashed { path.setLineDash([3, 2], count: 2, phase: 0) }
            path.stroke()
        }

        drawLayer(marginRect, fill: marginFill, dashed: true)
        drawLayer(borderRect, fill: borderFill)
        drawLayer(padRect, fill: padFill, dashed: true)
        drawLayer(contentRect, fill: contentFill)

        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: KestrelTheme.monoFont(size: 9.2, weight: .medium),
            .foregroundColor: KestrelTheme.ink
        ]
        let tagAttrs: [NSAttributedString.Key: Any] = [
            .font: KestrelTheme.monoFont(size: 7.5, weight: .regular),
            .foregroundColor: KestrelTheme.inkMuted
        ]

        func drawCentered(_ text: String, at point: NSPoint, attrs: [NSAttributedString.Key: Any]) {
            let s = NSAttributedString(string: text, attributes: attrs)
            let sz = s.size()
            s.draw(at: NSPoint(x: point.x - sz.width / 2, y: point.y - sz.height / 2))
        }

        NSAttributedString(string: "margin", attributes: tagAttrs).draw(at: NSPoint(x: marginRect.minX + 4, y: marginRect.maxY - 12))
        NSAttributedString(string: "border", attributes: tagAttrs).draw(at: NSPoint(x: borderRect.minX + 4, y: borderRect.maxY - 11))
        NSAttributedString(string: "pad", attributes: tagAttrs).draw(at: NSPoint(x: padRect.minX + 4, y: padRect.maxY - 11))

        drawCentered(DevToolsFormat.boxValue(metrics.marginTop), at: NSPoint(x: b.midX, y: marginRect.maxY - 8), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.borderTop), at: NSPoint(x: b.midX, y: borderRect.maxY - 7), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.paddingTop), at: NSPoint(x: b.midX, y: padRect.maxY - 7), attrs: numAttrs)

        drawCentered(DevToolsFormat.boxValue(metrics.marginBottom), at: NSPoint(x: b.midX, y: marginRect.minY + 8), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.borderBottom), at: NSPoint(x: b.midX, y: borderRect.minY + 7), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.paddingBottom), at: NSPoint(x: b.midX, y: padRect.minY + 7), attrs: numAttrs)

        drawCentered(DevToolsFormat.boxValue(metrics.marginLeft), at: NSPoint(x: marginRect.minX + 11, y: b.midY), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.borderLeft), at: NSPoint(x: borderRect.minX + 10, y: b.midY), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.paddingLeft), at: NSPoint(x: padRect.minX + 10, y: b.midY), attrs: numAttrs)

        drawCentered(DevToolsFormat.boxValue(metrics.marginRight), at: NSPoint(x: marginRect.maxX - 11, y: b.midY), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.borderRight), at: NSPoint(x: borderRect.maxX - 10, y: b.midY), attrs: numAttrs)
        drawCentered(DevToolsFormat.boxValue(metrics.paddingRight), at: NSPoint(x: padRect.maxX - 10, y: b.midY), attrs: numAttrs)

        let dims = "\(DevToolsFormat.boxValue(metrics.width)) × \(DevToolsFormat.boxValue(metrics.height))"
        drawCentered(dims, at: NSPoint(x: contentRect.midX, y: contentRect.midY), attrs: numAttrs)
    }
}

/// Top resize handle for the bottom-docked DevTools panel.
@MainActor
final class DevToolsResizeHandleView: NSView {
    var onDragDelta: ((CGFloat) -> Void)?
    private var lastY: CGFloat = 0

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        lastY = event.locationInWindow.y
    }

    override func mouseDragged(with event: NSEvent) {
        let curY = event.locationInWindow.y
        let delta = curY - lastY
        lastY = curY
        onDragDelta?(delta)
    }
}

struct ConsoleDisplayRow: Sendable {
    let level: String
    let message: String
    let source: String
    let timestamp: Date
}
