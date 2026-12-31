import AppKit
import NexoFeedback

/// The picture in the form: how to put one there, the one that is there, and what is wrong with one that did not get in.
final class FeedbackPrintArea: NSView {
    let captureButton: ActionButton
    let chooseButton: ActionButton
    let seeButton: ActionButton
    let removeButton: RoundCloseButton
    /// Of a file that was refused, or of a window that was not captured.
    let chooseAgainButton: ActionButton
    let captureAgainButton: ActionButton
    let dismissButton: RoundCloseButton
    let hint: TextLabel
    let name: TextLabel
    let detail: TextLabel
    let refusedName: TextLabel
    let refusal: TextLabel
    let note: TextLabel
    let band: FeedbackBand
    let thumb = PictureView(fills: true)
    private let emptyFace, attachedFace, refusedFace, tile: SurfaceView
    private let hintIcon, tileIcon: DeskIconHolder
    private var tokens: Tokens
    private var look = Metrics.Feedback.regular
    private var hasPrint = false
    private var isLocked = false
    private(set) var problem: PrintProblem?

    init(theme: Theme) {
        typealias F = Metrics.Feedback
        tokens = .of(theme)
        captureButton = ActionButton("Capturar janela", icon: .camera, style: .normal, theme: theme)
        chooseButton = ActionButton("Escolher…", style: .normal, theme: theme)
        seeButton = ActionButton("Ver", style: .normal, theme: theme)
        removeButton = RoundCloseButton(label: "Remover print", theme: theme)
        chooseAgainButton = ActionButton("Escolher outra…", style: .normal, theme: theme)
        captureAgainButton = ActionButton("Capturar de novo", style: .normal, theme: theme)
        dismissButton = RoundCloseButton(label: "Dispensar a imagem recusada", theme: theme)
        let text = tokens.text.ns, secondary = tokens.secondary.ns
        hint = TextLabel(font: Fonts.feedbackDetail, color: secondary)
        name = TextLabel(font: Fonts.feedbackName, color: text, truncation: .byTruncatingMiddle)
        detail = TextLabel(font: Fonts.feedbackDetail, color: secondary)
        refusedName = TextLabel(font: Fonts.feedbackName, color: text, truncation: .byTruncatingMiddle)
        refusal = TextLabel(font: Fonts.feedbackDetail, color: tokens.error.ns)
        note = TextLabel("O texto que você escreveu continua no formulário.", font: Fonts.feedbackDetail, color: secondary)
        band = FeedbackBand(theme: theme)
        band.show(.warning, icon: .warning, rest: FeedbackTexts.notCaptured)
        emptyFace = SurfaceView(.field, radius: F.fieldRadius, theme: theme)
        attachedFace = SurfaceView(.key, radius: F.fieldRadius, theme: theme)
        refusedFace = SurfaceView(.key, radius: F.fieldRadius, theme: theme)
        tile = SurfaceView(.subtle, radius: F.tileRadius, theme: theme)
        hintIcon = DeskIconHolder(.picture, color: tokens.secondary)
        tileIcon = DeskIconHolder(.picture, color: tokens.warning)
        super.init(frame: .zero)
        seeButton.setAccessibilityLabel("Ver o print")
        for button in buttons { button.label.font = Fonts.feedbackSmallButton }
        let views: [NSView] = [
            emptyFace, hintIcon, hint, attachedFace, thumb, name, detail, band, refusedFace, tile, tileIcon, refusedName, refusal, note,
            captureButton, chooseButton, seeButton, removeButton, chooseAgainButton, captureAgainButton, dismissButton,
        ]
        for view in views { addSubview(view) }
        showParts()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var buttons: [ActionButton] { [captureButton, chooseButton, seeButton, chooseAgainButton, captureAgainButton] }

    func show(_ print: PreparedPrint?, problem: PrintProblem?, isLocked: Bool) {
        hasPrint = print != nil
        self.problem = problem
        self.isLocked = isLocked
        if let print {
            thumb.picture = print.picture.image
            name.text = print.attachment.localName
            detail.text = "\(print.attachment.format.name) · \(FeedbackTexts.size(print.attachment.data.count))"
        } else {
            thumb.picture = nil
        }
        switch problem {
        case .tooLarge(let file, _): showRefusal(of: file, .picture)
        case .unknownFormat(let file): showRefusal(of: file, .page)
        case .notCaptured, nil: break
        }
        chooseAgainButton.label.text = problem == .notCaptured ? "Escolher imagem…" : "Escolher outra…"
        chooseAgainButton.setAccessibilityLabel(chooseAgainButton.label.text)
        showParts()
        showColors()
    }

    private func showRefusal(of file: String, _ icon: DeskIcon) {
        refusedName.text = file
        refusal.text = problem.map(FeedbackTexts.refusal) ?? ""
        tileIcon.icon = icon
    }

    private var isRefused: Bool { problem != nil && problem != .notCaptured }
    private var isTooLarge: Bool { if case .tooLarge = problem { true } else { false } }
    /// Without a picture and with nothing wrong.
    private var isEmpty: Bool { !hasPrint && problem == nil }

    private func showParts() {
        func show(_ isShown: Bool, _ views: NSView...) { for view in views { view.isHidden = !isShown } }
        show(isEmpty, emptyFace, hintIcon, hint, captureButton, chooseButton)
        show(hasPrint, attachedFace, thumb, name, detail)
        show(hasPrint && !isLocked, seeButton, removeButton)
        show(problem == .notCaptured, band, captureAgainButton)
        show(isRefused, refusedFace, tile, tileIcon, refusedName, refusal, dismissButton)
        show(isTooLarge, note)
        show(problem != nil, chooseAgainButton)
        for button in [captureButton, chooseButton] { button.isEnabled = !isLocked }
        needsLayout = true
    }

    func show(_ look: Metrics.Feedback) {
        self.look = look
        hint.text = look == .compact ? "Cole ou arraste" : "Cole com ⌘V ou arraste"
        band.show(look)
        thumb.radius = look.thumbRadius
        needsLayout = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        for button in buttons { button.apply(theme) }
        for button in [removeButton, dismissButton] { button.apply(theme) }
        for face in [emptyFace, attachedFace, refusedFace, tile] { face.theme = theme }
        band.apply(theme)
        showColors()
    }

    private func showColors() {
        let secondary = tokens.secondary.ns
        for label in [hint, detail, note] { label.color = secondary }
        name.color = isLocked ? secondary : tokens.text.ns
        refusedName.color = tokens.text.ns
        refusal.color = tokens.error.ns
        hintIcon.color = tokens.secondary
        tileIcon.color = tokens.warning
        thumb.line = tokens.dialogBorder
    }

    /// In the order of the Tab key. Only what is in sight.
    var stops: [NSView] {
        let all: [NSView] = [
            captureButton, chooseButton, seeButton, removeButton, chooseAgainButton, captureAgainButton, dismissButton,
        ]
        return all.filter { !$0.isHidden }
    }

    // MARK: Layout

    private var attachedHeight: CGFloat { look.thumb.height + look.rowInset * 2 }
    private var refusedHeight: CGFloat {
        Metrics.Feedback.tile + look.rowInset * 2 + (isTooLarge ? Metrics.Feedback.noteGap + Metrics.Feedback.noteLine : 0)
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        typealias F = Metrics.Feedback
        guard !isEmpty else { return look.emptyRow }
        var rows: [CGFloat] = hasPrint ? [attachedHeight] : []
        if problem == .notCaptured {
            rows.append(band.height(forWidth: width) + F.problemButtonsGap + Metrics.Button.smallHeight)
        } else if isRefused {
            rows.append(refusedHeight)
        }
        return rows.reduce(0, +) + F.rowsGap * CGFloat(rows.count - 1)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        if isEmpty { return placeEmpty() }
        var y: CGFloat = 0
        if hasPrint {
            placeAttached()
            y = attachedHeight + Metrics.Feedback.rowsGap
        }
        if problem == .notCaptured { placeNotCaptured(at: y) } else if isRefused { placeRefused(at: y) }
    }

    /// From the right to the left. Returns where the last one starts.
    private func place(_ views: [NSView], endingAt right: CGFloat, middle: CGFloat, gap: CGFloat) -> CGFloat {
        var end = right
        for view in views.reversed() {
            let round = Metrics.Feedback.round
            let size = (view as? ActionButton).map { CGSize(width: $0.smallWidth, height: Metrics.Button.smallHeight) }
                ?? CGSize(width: round, height: round)
            view.frame = CGRect(x: end - size.width, y: middle - size.height / 2, width: size.width, height: size.height)
            end = view.frame.minX - gap
        }
        return end
    }

    private func placeEmpty() {
        emptyFace.frame = bounds
        let end = place([captureButton, chooseButton], endingAt: bounds.width - look.emptyRight, middle: bounds.midY, gap: look.buttonsGap)
        let side = look.emptyIcon
        hintIcon.frame = CGRect(x: look.emptyLeft, y: bounds.midY - side / 2, width: side, height: side)
        let x = hintIcon.frame.maxX + look.emptyGap
        hint.place(x: x, midY: bounds.midY, width: max(0, end - x))
    }

    private func placeAttached() {
        typealias F = Metrics.Feedback
        let row = CGRect(x: 0, y: 0, width: bounds.width, height: attachedHeight)
        attachedFace.frame = row
        thumb.frame = CGRect(origin: CGPoint(x: look.rowInset, y: look.rowInset), size: look.thumb)
        let right = row.width - look.rowRight
        let end = isLocked ? right : place([seeButton, removeButton], endingAt: right, middle: row.midY, gap: F.roundGap)
        placeTexts(name, detail, x: thumb.frame.maxX + look.rowGap, end: end, middle: row.midY)
    }

    private func placeTexts(_ first: TextLabel, _ second: TextLabel, x: CGFloat, end: CGFloat, middle: CGFloat) {
        typealias F = Metrics.Feedback
        let top = middle - (F.nameLine + F.detailLine) / 2, width = max(0, end - x)
        first.place(x: x, midY: top + F.nameLine / 2, width: width)
        second.place(x: x, midY: top + F.nameLine + F.detailLine / 2, width: width)
    }

    private func placeNotCaptured(at y: CGFloat) {
        band.frame = CGRect(x: 0, y: y, width: bounds.width, height: band.height(forWidth: bounds.width))
        var x: CGFloat = 0
        for button in [chooseAgainButton, captureAgainButton] {
            button.frame = CGRect(
                x: x, y: band.frame.maxY + Metrics.Feedback.problemButtonsGap, width: button.smallWidth, height: Metrics.Button.smallHeight
            )
            x = button.frame.maxX + look.buttonsGap
        }
    }

    private func placeRefused(at y: CGFloat) {
        typealias F = Metrics.Feedback
        let row = CGRect(x: 0, y: y, width: bounds.width, height: F.tile + look.rowInset * 2)
        refusedFace.frame = row
        tile.frame = CGRect(x: look.rowInset, y: y + look.rowInset, width: F.tile, height: F.tile)
        let inset = (F.tile - F.tileIcon) / 2
        tileIcon.frame = tile.frame.insetBy(dx: inset, dy: inset)
        let end = place([chooseAgainButton, dismissButton], endingAt: row.width - look.rowRight, middle: row.midY, gap: F.roundGap)
        placeTexts(refusedName, refusal, x: tile.frame.maxX + F.tileGap, end: end, middle: row.midY)
        note.place(x: 0, midY: row.maxY + F.noteGap + F.noteLine / 2, width: bounds.width)
    }
}
