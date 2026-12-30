import AppKit

/// Smaller, the scale, larger, and everything in view, in the card of the map.
/// `CanvasView` hands it the clicks, as with the toolbar.
final class ZoomControls: NSView {
    let zoomOut, percentage, zoomIn, fitAll: ZoomButton

    init(theme: Theme, onChange: @escaping (CameraChange) -> Void) {
        zoomOut = ZoomButton(.icon(.minus), label: "Afastar", theme: theme)
        percentage = ZoomButton(.text, label: "Tamanho real", theme: theme)
        zoomIn = ZoomButton(.icon(.plus), label: "Aproximar", theme: theme)
        fitAll = ZoomButton(.icon(.fit), label: "Enquadrar tudo", theme: theme)
        super.init(frame: .zero)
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
        for button in [zoomOut, percentage, zoomIn, fitAll] { button.apply(theme) }
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        typealias M = Metrics.Map
        let y = (bounds.height - M.zoomButton) / 2
        var x: CGFloat = 0
        for (button, width) in [(zoomOut, M.zoomButton), (percentage, M.zoomValue), (zoomIn, M.zoomButton)] {
            button.frame = CGRect(x: x, y: y, width: width, height: M.zoomButton)
            x += width
        }
        fitAll.frame = CGRect(x: bounds.width - M.zoomButton, y: y, width: M.zoomButton, height: M.zoomButton)
    }
}

final class ZoomButton: Clickable {
    enum Content {
        case icon(DeskIcon), text
    }

    private let content: Content
    let label: TextLabel
    private var theme: Theme

    init(_ content: Content, label name: String, theme: Theme) {
        self.content = content
        self.theme = theme
        label = TextLabel(font: Fonts.zoom, color: Tokens.of(theme).text.ns, centered: true)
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
        self.theme = theme
        label.color = Tokens.of(theme).text.ns
        needsDisplay = true
    }

    override func hoverChanged() { needsDisplay = true }
    override func pressChanged() { needsDisplay = true }

    override func layout() {
        super.layout()
        label.place(x: 0, midY: bounds.midY, width: bounds.width)
    }

    override func draw(_ dirtyRect: NSRect) {
        if let highlight = Surface.pointer(look, theme) {
            highlight.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        guard case .icon(let icon) = content else { return }
        let tokens = Tokens.of(theme)
        let size = Metrics.ZoomControls.icon
        icon.draw(
            in: CGRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size),
            color: (look == .normal ? tokens.secondary : tokens.text).ns
        )
    }
}
