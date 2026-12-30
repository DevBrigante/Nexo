import AppKit

/// What can be done to the selected terminals, under the toolbar. Shows with two or more.
/// `CanvasView` hands it the clicks, as with the toolbar.
final class SelectionBar: NSView {
    let count: TextLabel
    let group, align, distribute, undo: ActionButton
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        count = TextLabel(font: Fonts.selectionCount, color: tokens.blue.ns)
        group = ActionButton("Agrupar…", style: .selection, theme: theme)
        align = ActionButton("Alinhar acima", style: .selection, theme: theme)
        distribute = ActionButton("Distribuir", style: .selection, theme: theme)
        undo = ActionButton("Desfazer", style: .selectionUndo, theme: theme)
        super.init(frame: .zero)
        isHidden = true
        applyShadow(tokens, Metrics.SelectionBar.shadow)
        for view in [count, group, align, distribute, undo] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        count.color = tokens.blue.ns
        [group, align, distribute, undo].forEach { $0.apply(theme) }
        applyShadow(tokens, Metrics.SelectionBar.shadow)
        needsDisplay = true
    }

    func show(count selected: Int, canUndo: Bool, canGroup: Bool = false) {
        count.text = "\(selected) selecionados"
        group.isHidden = !canGroup
        // Two have nothing between them to move.
        distribute.isHidden = selected < 3
        undo.isHidden = !canUndo
    }

    /// As wide as what it shows.
    func place(in area: CGRect) {
        typealias B = Metrics.SelectionBar
        count.place(x: B.margin, midY: B.height / 2, width: count.naturalWidth)
        var end = count.frame.maxX + B.countSpacing
        for button in [group, align, distribute, undo] where !button.isHidden {
            // The full height, to be easy to hit.
            button.frame = CGRect(x: end, y: 0, width: button.label.naturalWidth + B.buttonMargin * 2, height: B.height)
            end = button.frame.maxX
        }
        let width = end + B.margin
        frame = CGRect(x: (area.midX - width / 2).rounded(), y: B.y, width: width, height: B.height)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        drawCard(
            bounds, radius: Metrics.SelectionBar.radius, background: tokens.toolbarBackground.ns, border: tokens.frameBorder.ns
        )
    }
}
