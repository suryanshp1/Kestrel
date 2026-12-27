import AppKit

/// Obscura-inspired live frame viewer for the offscreen Visual Agent Lane & zero-paint workers.
@MainActor
final class LiveLanePreviewView: NSView {
    private let imageView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "IDLE · NO ACTIVE LANE")
    private let urlLabel = NSTextField(labelWithString: "Watch offscreen agent sessions live")
    private let dotLayer = CALayer()
    private let emptyGlyph = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = KestrelTheme.ground.cgColor
        layer?.borderColor = KestrelTheme.hairline.cgColor
    }

    private func buildUI() {
        wantsLayer = true
        layer?.backgroundColor = KestrelTheme.ground.cgColor
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        layer?.borderColor = KestrelTheme.hairline.cgColor
        layer?.masksToBounds = true

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false

        emptyGlyph.image = NSImage(systemSymbolName: "rectangle.dashed", accessibilityDescription: "Idle lane")
        emptyGlyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        emptyGlyph.contentTintColor = KestrelTheme.inkMuted.withAlphaComponent(0.6)
        emptyGlyph.translatesAutoresizingMaskIntoConstraints = false

        let footer = NSView()
        footer.wantsLayer = true
        footer.layer?.backgroundColor = KestrelTheme.surface.withAlphaComponent(0.92).cgColor
        footer.translatesAutoresizingMaskIntoConstraints = false

        let dotHost = NSView()
        dotHost.wantsLayer = true
        dotHost.translatesAutoresizingMaskIntoConstraints = false
        dotLayer.frame = CGRect(x: 0, y: 0, width: 6, height: 6)
        dotLayer.cornerRadius = 3
        dotLayer.backgroundColor = KestrelTheme.inkMuted.cgColor
        dotHost.layer?.addSublayer(dotLayer)
        dotHost.widthAnchor.constraint(equalToConstant: 6).isActive = true
        dotHost.heightAnchor.constraint(equalToConstant: 6).isActive = true

        statusLabel.font = KestrelTheme.monoFont(size: 9.5, weight: .semibold)
        statusLabel.textColor = KestrelTheme.inkMuted
        statusLabel.lineBreakMode = .byTruncatingTail

        urlLabel.font = KestrelTheme.uiFont(size: 10.5)
        urlLabel.textColor = KestrelTheme.inkMuted
        urlLabel.lineBreakMode = .byTruncatingMiddle

        let statusRow = NSStackView(views: [dotHost, statusLabel])
        statusRow.orientation = .horizontal
        statusRow.spacing = 5
        statusRow.alignment = .centerY
        statusRow.translatesAutoresizingMaskIntoConstraints = false

        urlLabel.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(statusRow)
        footer.addSubview(urlLabel)

        addSubview(imageView)
        addSubview(emptyGlyph)
        addSubview(footer)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 132),

            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: footer.topAnchor),

            emptyGlyph.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            emptyGlyph.centerYAnchor.constraint(equalTo: imageView.centerYAnchor),

            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 36),

            statusRow.topAnchor.constraint(equalTo: footer.topAnchor, constant: 5),
            statusRow.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 8),
            statusRow.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -8),

            urlLabel.topAnchor.constraint(equalTo: statusRow.bottomAnchor, constant: 1),
            urlLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 8),
            urlLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -8),
        ])
    }

    func updateFrame(_ image: NSImage?, status: String, url: String?, active: Bool) {
        imageView.image = image
        emptyGlyph.isHidden = (image != nil)
        statusLabel.stringValue = status
        statusLabel.textColor = active ? KestrelTheme.accent : KestrelTheme.inkMuted
        dotLayer.backgroundColor = (active ? KestrelTheme.accent : KestrelTheme.inkMuted).cgColor
        urlLabel.stringValue = url ?? "Watch offscreen agent sessions live"
    }
}
