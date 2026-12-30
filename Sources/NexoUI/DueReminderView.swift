import AppKit
import NexoCanvas

/// A reminder whose time came. It waits at the corner, over the canvas, until the person answers.
final class DueReminderView: NSView {
    struct Content: Equatable {
        let project, note: UUID
        var title: String
        /// When it was for.
        var time: String
        /// The project, and where in it.
        var place: String
    }

    let content: Content
    let laterButton: ActionButton
    let doneButton: ActionButton
    let title: TextLabel
    let time: TextLabel
    let location: TextLabel
    private var tokens: Tokens

    init(_ content: Content, theme: Theme, onLater: @escaping () -> Void, onDone: @escaping () -> Void) {
        self.content = content
        tokens = .of(theme)
        title = TextLabel(content.title, font: Fonts.dueTitle, color: tokens.text.ns)
        time = TextLabel(content.time, font: Fonts.reminderHelp, color: tokens.secondary.ns)
        location = TextLabel(content.place, font: Fonts.reminderHelp, color: tokens.secondary.ns)
        laterButton = ActionButton("Adiar 15 minutos", style: .canvas, theme: theme)
        doneButton = ActionButton("Concluir", style: .canvasPrimary, theme: theme)
        super.init(frame: .zero)
        applyShadow(tokens, Metrics.DueReminder.shadow)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Lembrete: \(content.title)")
        laterButton.onClick = onLater
        doneButton.onClick = onDone
        for view in [title, time, location, laterButton, doneButton] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        title.color = tokens.text.ns
        time.color = tokens.secondary.ns
        location.color = tokens.secondary.ns
        laterButton.apply(theme)
        doneButton.apply(theme)
        applyShadow(tokens, Metrics.DueReminder.shadow)
        needsDisplay = true
    }

    func place(in area: CGRect) {
        typealias R = Metrics.DueReminder
        let width = min(R.size.width, area.width - R.margin * 2)
        frame = CGRect(
            x: max(R.margin, area.width - R.right - width).rounded(), y: R.y, width: width, height: R.size.height
        )
    }

    override var isFlipped: Bool { true }
    /// What is behind it does not get the click.
    override func mouseDown(with event: NSEvent) {}

    override func layout() {
        super.layout()
        typealias R = Metrics.DueReminder
        let end = bounds.width - R.endInset, timeWidth = time.naturalWidth
        // Where the design has it, unless it is too long for that.
        let timeX = min(R.timeX - R.size.width + bounds.width, end - timeWidth)
        time.place(x: timeX, midY: R.titleMiddle, width: timeWidth)
        title.place(x: R.titleX, midY: R.titleMiddle, width: max(0, timeX - R.gap - R.titleX))
        location.place(x: R.iconX, midY: R.placeMiddle, width: max(0, end - R.iconX))
        let height = Metrics.Dialog.buttonHeight, free = end - R.iconX - R.buttonSpacing
        let later = (free * R.laterShare).rounded()
        laterButton.frame = CGRect(x: R.iconX, y: R.buttonsTop, width: later, height: height)
        doneButton.frame = CGRect(
            x: laterButton.frame.maxX + R.buttonSpacing, y: R.buttonsTop, width: free - later, height: height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias R = Metrics.DueReminder
        drawCard(bounds, radius: R.radius, background: tokens.toolbarBackground.ns, border: tokens.frameBorder.ns)
        Icon.bell.draw(
            in: CGRect(x: R.iconX, y: R.titleMiddle - R.icon / 2, width: R.icon, height: R.icon), color: tokens.noteAccent.ns
        )
    }
}
