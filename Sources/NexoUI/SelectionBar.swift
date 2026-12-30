import AppKit

/// What can be done to the selected terminals, at the end of the desk. Shows with two or more.
/// `CanvasView` hands it the clicks, as with the toolbar.
final class SelectionBar: NSView {
    let count: TextLabel
    let group, align, distribute, undo: ActionButton
    private let card: SurfaceView
    private var buttons: [ActionButton] { [group, align, distribute, undo] }

    init(theme: Theme) {
        count = TextLabel(font: Fonts.selectionCount, color: Tokens.of(theme).blue.ns)
        group = ActionButton("Agrupar…", style: .notice, theme: theme)
        align = ActionButton("Alinhar acima", style: .notice, theme: theme)
        distribute = ActionButton("Distribuir", style: .notice, theme: theme)
        undo = ActionButton("Desfazer", style: .notice, theme: theme)
        card = SurfaceView(.menu, theme: theme)
        super.init(frame: .zero)
        isHidden = true
        for view in [card, count] + buttons { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        card.theme = theme
        count.color = Tokens.of(theme).blue.ns
        buttons.forEach { $0.apply(theme) }
    }

    func show(count selected: Int, canUndo: Bool, canGroup: Bool = false) {
        count.text = "\(selected) selecionados"
        group.isHidden = !canGroup
        // Two have nothing between them to move.
        distribute.isHidden = selected < 3
        undo.isHidden = !canUndo
    }

    /// As wide as what it shows, in the middle. With something beside it, it ends before that if it still fits.
    func place(
        in desk: CGRect, bottomInset: CGFloat = Metrics.SelectionBar.bottomInset, endingBefore end: CGFloat? = nil
    ) {
        typealias B = Metrics.SelectionBar
        count.place(x: B.padding, midY: B.height / 2, width: count.naturalWidth)
        let inset = (B.height - Metrics.Button.smallHeight) / 2
        var x = count.frame.maxX + B.countSpacing
        for button in buttons where !button.isHidden {
            // The full height, to be easy to hit.
            button.margins = NSEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
            button.frame = CGRect(
                x: x, y: 0, width: button.label.naturalWidth + Metrics.Button.smallPadding * 2, height: B.height
            )
            x = button.frame.maxX + B.gap
        }
        let width = x - B.gap + B.endPadding
        var start = desk.midX - width / 2
        if let end, end - width >= desk.minX + B.mapGap { start = min(start, end - width) }
        frame = CGRect(x: start.rounded(), y: desk.maxY - bottomInset - B.height, width: width, height: B.height)
        card.frame = bounds
    }

    override var isFlipped: Bool { true }
}
