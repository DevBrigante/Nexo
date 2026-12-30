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
    private let face: SurfaceView
    private let disc: SurfaceView
    private lazy var bell: FaceView = FaceView { [unowned self] in
        DeskIcon.bell.draw(in: bell.bounds, color: tokens.blue.ns)
    }

    init(_ content: Content, theme: Theme, onLater: @escaping () -> Void, onDone: @escaping () -> Void) {
        self.content = content
        tokens = .of(theme)
        face = SurfaceView(.menu, radius: Metrics.DueReminder.radius, theme: theme)
        disc = SurfaceView(.disc, theme: theme)
        title = TextLabel(content.title, font: Fonts.strongControl, color: tokens.text.ns)
        time = TextLabel(content.time, font: Fonts.caption, color: tokens.secondary.ns)
        location = TextLabel(content.place, font: Fonts.body, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        laterButton = ActionButton("Adiar 15 minutos", style: .normal, theme: theme)
        doneButton = ActionButton("Concluir", style: .secondary, theme: theme)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Lembrete: \(content.title)")
        laterButton.onClick = onLater
        doneButton.onClick = onDone
        for button in [laterButton, doneButton] {
            button.takesKeyboard = false
            button.label.font = Metrics.Modal.compact.buttonFont(button.style)
        }
        for view in [face, disc, bell, title, time, location, laterButton, doneButton] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        face.theme = theme
        disc.theme = theme
        title.color = tokens.text.ns
        time.color = tokens.secondary.ns
        location.color = tokens.secondary.ns
        laterButton.apply(theme)
        doneButton.apply(theme)
        bell.needsDisplay = true
    }

    private var height: CGFloat {
        typealias R = Metrics.DueReminder
        return R.padding * 2 + title.lineHeight + location.lineHeight + R.buttonsGap + Metrics.Button.smallHeight
    }

    /// At the corner of `area`, which is where the desk is.
    func place(in area: CGRect) {
        typealias R = Metrics.DueReminder
        let width = min(R.width, max(0, area.width - R.margin * 2))
        frame = CGRect(
            x: max(area.minX + R.margin, area.maxX - R.inset - width).rounded(), y: area.minY + R.inset, width: width, height: height
        )
    }

    override var isFlipped: Bool { true }
    /// What is behind it does not get the click.
    override func mouseDown(with event: NSEvent) {}

    override func layout() {
        super.layout()
        typealias R = Metrics.DueReminder
        face.frame = bounds
        disc.frame = CGRect(x: R.padding, y: R.padding, width: R.disc, height: R.disc)
        bell.frame = disc.frame.insetBy(dx: (R.disc - R.icon) / 2, dy: (R.disc - R.icon) / 2)
        let x = disc.frame.maxX + R.gap, end = bounds.width - R.padding, timeWidth = min(time.naturalWidth, max(0, end - x))
        let middle = R.padding + title.lineHeight / 2
        time.place(x: end - timeWidth, midY: middle, width: timeWidth)
        title.place(x: x, midY: middle, width: max(0, end - timeWidth - R.gap - x))
        location.place(x: x, midY: R.padding + title.lineHeight + location.lineHeight / 2, width: max(0, end - x))
        let top = R.padding + title.lineHeight + location.lineHeight + R.buttonsGap
        var left = x
        for button in [laterButton, doneButton] {
            let width = button.label.naturalWidth + Metrics.Button.smallPadding * 2
            button.frame = CGRect(x: left, y: top, width: width, height: Metrics.Button.smallHeight)
            left += width + R.buttonSpacing
        }
    }
}
