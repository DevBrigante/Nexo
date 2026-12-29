import AppKit

/// The bar at the bottom right: project map, smaller, the scale, larger, and everything in view.
/// `CanvasView` hands it the clicks, as with the toolbar.
final class ZoomControls: NSView {
    let mapButton, zoomOut, percentage, zoomIn, fitAll: ZoomButton
    private var tokens: Tokens

    init(theme: Theme, onChange: @escaping (CameraChange) -> Void, onToggleMap: @escaping () -> Void = {}) {
        tokens = .of(theme)
        mapButton = ZoomButton(.icon(.map), label: "Mapa do projeto", theme: theme)
        zoomOut = ZoomButton(.icon(.minus), label: "Afastar", theme: theme)
        percentage = ZoomButton(.text, label: "Tamanho real", theme: theme)
        zoomIn = ZoomButton(.icon(.plus), label: "Aproximar", theme: theme)
        fitAll = ZoomButton(.icon(.expand), label: "Enquadrar tudo", theme: theme)
        super.init(frame: .zero)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        mapButton.onClick = onToggleMap
        mapButton.setAccessibilityExpanded(false)
        addSubview(mapButton)
        for (button, change) in [
            (zoomOut, .zoomOut), (percentage, .actualSize), (zoomIn, .zoomIn), (fitAll, .fitAll),
        ] as [(ZoomButton, CameraChange)] {
            button.onClick = { onChange(change) }
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(scale: CGFloat) {
        percentage.text = "\(Int((scale * 100).rounded()))%"
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        subviews.forEach { ($0 as? ZoomButton)?.apply(theme) }
        applyShadow(tokens, Metrics.Toolbar.shadow)
        needsDisplay = true
    }

    func place(in area: CGRect) {
        typealias Z = Metrics.ZoomControls
        frame = CGRect(
            x: area.maxX - Z.margin - Z.size.width, y: area.maxY - Z.margin - Z.size.height,
            width: Z.size.width, height: Z.size.height
        )
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias Z = Metrics.ZoomControls
        for (button, columns) in [
            (mapButton, Z.map), (zoomOut, Z.zoomOut), (percentage, Z.percentage), (zoomIn, Z.zoomIn), (fitAll, Z.fitAll),
        ] {
            button.frame = CGRect(
                x: columns.lowerBound, y: 0, width: columns.upperBound - columns.lowerBound, height: bounds.height
            )
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCard(
            bounds, radius: Metrics.Toolbar.radius, background: tokens.toolbarBackground.ns, border: tokens.toolbarBorder.ns
        )
    }
}

final class ZoomButton: Clickable {
    enum Content {
        case icon(Icon), text
    }

    private let content: Content
    let label: TextLabel
    private var tokens: Tokens

    init(_ content: Content, label name: String, theme: Theme) {
        self.content = content
        tokens = .of(theme)
        label = TextLabel(font: Fonts.zoom, color: tokens.text.ns)
        super.init(label: name)
        // The value of the button already says it.
        label.setAccessibilityElement(false)
        addSubview(label)
    }

    var text: String {
        get { label.text }
        set {
            guard newValue != label.text else { return }
            label.text = newValue
            setAccessibilityValue(newValue)
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        label.color = tokens.text.ns
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        typealias Z = Metrics.ZoomControls
        let x = Z.textX - Z.percentage.lowerBound
        label.place(x: x, midY: bounds.midY, width: max(0, bounds.width - x))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard case .icon(let icon) = content else { return }
        let size = Metrics.ZoomControls.icon
        icon.draw(
            in: CGRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size),
            color: tokens.secondary.ns
        )
    }
}
