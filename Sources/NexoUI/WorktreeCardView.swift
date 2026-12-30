import AppKit

/// A card about worktrees: what `CardModalView` does, with buttons as wide as their texts and room for whatever is between the
/// title and them.
class WorktreeCardView: CardModalView {
    /// What the letters are of.
    private var shownMeasures: Metrics.Modal?

    /// Before anything else in a layout. The texts have the size of this window from here on.
    func measureWindow() {
        guard measures != shownMeasures else { return }
        shownMeasures = measures
        showLetters()
    }

    /// The window got another set of measures. The title and its two buttons are of `placeCard`.
    func showLetters() {}

    func showLetters(of button: ActionButton) { button.label.font = measures.buttonFont(button.style) }

    /// The largest card there is room for.
    var room: CGSize {
        let margin = measures.windowMargin * 2
        return CGSize(width: max(0, bounds.width - margin), height: max(0, bounds.height - margin))
    }

    func width(of button: ActionButton) -> CGFloat { button.label.naturalWidth + measures.buttonPadding * 2 }

    /// At the end of the card, after `placeCard`. The first one is where the row starts.
    func placeButtons(_ buttons: [ActionButton], y: CGFloat, right: CGFloat? = nil) {
        var end = card.bounds.width - (right ?? measures.margin)
        for button in buttons.reversed() {
            let width = width(of: button)
            button.frame = CGRect(x: end - width, y: y, width: width, height: measures.buttonHeight)
            end -= width + Metrics.Modal.buttonGap
        }
    }
}
