import AppKit
import PDFKit

/// Isolated native PDFKit viewer window for local `.pdf` files so `WKWebView`
/// keeps `file://` permanently blocked for web security.
@MainActor
final class PDFViewerWindowController: NSWindowController {
    private let pdfView = PDFView()
    private let fileURL: URL

    init?(fileURL: URL) {
        guard fileURL.isFileURL,
              fileURL.pathExtension.lowercased() == "pdf",
              let document = PDFDocument(url: fileURL) else {
            return nil
        }
        self.fileURL = fileURL
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "\(fileURL.lastPathComponent) — PDF"
        win.backgroundColor = KestrelTheme.ground
        win.center()
        super.init(window: win)

        guard let root = win.contentView else { return }
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = KestrelTheme.sidebar.cgColor
        bar.translatesAutoresizingMaskIntoConstraints = false

        let zoomOutBtn = NSButton(title: "−", target: self, action: #selector(zoomOut))
        let zoomInBtn = NSButton(title: "+", target: self, action: #selector(zoomIn))
        let fitBtn = NSButton(title: "Fit", target: self, action: #selector(zoomFit))
        let printBtn = NSButton(title: "Print", target: self, action: #selector(printPDF))
        let revealBtn = NSButton(title: "Show in Finder", target: self, action: #selector(revealInFinder))
        [zoomOutBtn, zoomInBtn, fitBtn, printBtn, revealBtn].forEach { $0.bezelStyle = .rounded }

        let controls = NSStackView(views: [zoomOutBtn, zoomInBtn, fitBtn, NSView(), revealBtn, printBtn])
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(controls)

        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        pdfView.document = document
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(bar)
        root.addSubview(rule)
        root.addSubview(pdfView)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 40),
            controls.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            controls.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            controls.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            rule.topAnchor.constraint(equalTo: bar.bottomAnchor),
            rule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1),
            pdfView.topAnchor.constraint(equalTo: rule.bottomAnchor),
            pdfView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pdfView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    @objc private func zoomOut() { pdfView.zoomOut(nil) }
    @objc private func zoomIn() { pdfView.zoomIn(nil) }
    @objc private func zoomFit() { pdfView.autoScales = true }
    @objc private func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }
    @objc private func printPDF() {
        guard let window else { return }
        pdfView.print(with: .shared, autoRotate: true)
        _ = window
    }
}
