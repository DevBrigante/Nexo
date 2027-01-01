import AppKit
import NexoFeedback

/// What takes the place of the form once a feedback arrived.
final class FeedbackSentCard: NSView {
    let card: DialogCard
    let title: TextLabel
    let text = RunsLabel()
    let againButton: ActionButton
    let closeButton: ActionButton
    private let icon: DeskIconHolder
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        card = DialogCard(theme: theme)
        icon = DeskIconHolder(.sent, color: tokens.success)
        title = TextLabel("Feedback enviado", font: Fonts.feedbackSentTitle(.regular), color: tokens.text.ns, centered: true)
        againButton = ActionButton("Enviar outro", style: .normal, theme: theme)
        closeButton = ActionButton("Fechar", style: .primary, theme: theme)
        super.init(frame: .zero)
        text.isCentered = true
        for view in [icon, title, text, againButton, closeButton] { card.addSubview(view) }
        addSubview(card)
        showColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        card.apply(theme)
        for button in [againButton, closeButton] { button.apply(theme) }
        showColors()
    }

    private func showColors() {
        icon.color = tokens.success
        title.color = tokens.text.ns
        text.runs = [.init(
            text: "Obrigado. Seu relato foi registrado para análise.", font: Metrics.Modal.regular.textFont, color: tokens.secondary
        )]
    }

    override var isFlipped: Bool { true }

    /// Two buttons side by side, in the middle.
    override func layout() {
        super.layout()
        let isLow = bounds.height < Metrics.Modal.lowWindow, measures = isLow ? Metrics.Modal.compact : .regular
        let sent = isLow ? Metrics.Feedback.Sent.compact : .regular, form = isLow ? Metrics.Feedback.compact : .regular
        typealias S = Metrics.Feedback.Sent
        card.radius = measures.radius
        card.frame = cardPlace(sent.size)
        icon.frame = CGRect(x: (sent.size.width - sent.icon) / 2, y: sent.marginY, width: sent.icon, height: sent.icon)
        title.font = Fonts.feedbackSentTitle(sent)
        let line = (sent.title * Metrics.Text.lineHeight).rounded(.up), width = sent.size.width - sent.marginX * 2
        title.place(x: sent.marginX, midY: icon.frame.maxY + S.titleGap + line / 2, width: width)
        text.pitch = S.textPitch
        text.frame = CGRect(
            x: sent.marginX, y: icon.frame.maxY + S.titleGap + line + S.textGap, width: width, height: text.height(forWidth: width)
        )
        let buttons = [againButton, closeButton], gap = Metrics.Modal.buttonGap
        for button in buttons { button.label.font = measures.buttonFont(button.style) }
        let widths = buttons.map { $0.label.naturalWidth + form.buttonPadding * 2 }
        var x = (sent.size.width - widths.reduce(gap, +)) / 2
        for (button, width) in zip(buttons, widths) {
            button.frame = CGRect(x: x, y: text.frame.maxY + sent.buttonsTop, width: width, height: form.button)
            x += width + gap
        }
    }
}

extension NSView {
    /// In the middle, below the buttons of the window when it would touch them.
    func cardPlace(_ size: CGSize) -> CGRect {
        let top = Metrics.Modal.cardTop(width: size.width, inWindow: bounds.width)
        let height = min(size.height, max(0, bounds.height - top))
        return CGRect(
            x: ((bounds.width - size.width) / 2).rounded(), y: max(top, ((bounds.height - height) / 2).rounded()), width: size.width,
            height: height
        )
    }
}

/// While a picture is over the form.
final class FeedbackDropCard: NSView {
    let card: DialogCard
    let title: TextLabel
    let text: TextLabel
    private let zone: DropZoneView
    private let icon: DeskIconHolder

    init(theme: Theme) {
        let tokens = Tokens.of(theme)
        card = DialogCard(theme: theme)
        zone = DropZoneView(tokens: tokens)
        icon = DeskIconHolder(.picture, color: tokens.blue)
        title = TextLabel("Solte para anexar o print", font: Fonts.feedbackDropTitle, color: tokens.text.ns, centered: true)
        text = TextLabel(
            "PNG, JPEG ou WebP · até \(FeedbackTexts.limit)", font: Fonts.feedbackDetail, color: tokens.secondary.ns, centered: true
        )
        super.init(frame: .zero)
        for view in [zone, icon, title, text] { card.addSubview(view) }
        addSubview(card)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        let tokens = Tokens.of(theme)
        card.apply(theme)
        zone.tokens = tokens
        icon.color = tokens.blue
        title.color = tokens.text.ns
        text.color = tokens.secondary.ns
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias D = Metrics.Feedback.Drop
        let line = Metrics.Text.lineHeight
        card.radius = Metrics.Modal.of(windowHeight: bounds.height).radius
        card.frame = cardPlace(D.size)
        zone.frame = card.bounds.insetBy(dx: D.inset, dy: D.inset)
        let titleHeight = title.font.pointSize * line, textHeight = text.font.pointSize * line
        let height = D.icon + D.titleGap + titleHeight + D.textGap + textHeight, top = card.bounds.midY - height / 2
        icon.frame = CGRect(x: card.bounds.midX - D.icon / 2, y: top, width: D.icon, height: D.icon)
        title.place(x: 0, midY: top + D.icon + D.titleGap + titleHeight / 2, width: card.bounds.width)
        text.place(x: 0, midY: top + height - textHeight / 2, width: card.bounds.width)
    }
}

/// The picture as large as it fits, for the person to check what is in it.
final class FeedbackPreviewCard: NSView {
    let card: DialogCard
    let name: TextLabel
    let size: TextLabel
    let text: TextLabel
    let closeButton: RoundCloseButton
    let removeButton: ActionButton
    let backButton: ActionButton
    let picture = PictureView(fills: false)
    private let face: SurfaceView

    init(theme: Theme) {
        let tokens = Tokens.of(theme)
        card = DialogCard(theme: theme)
        name = TextLabel(font: Fonts.feedbackPreviewName, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        size = TextLabel(font: Fonts.feedbackDetail, color: tokens.secondary.ns)
        text = TextLabel(
            "Confira se a imagem não mostra dados que você não quer enviar.", font: Fonts.feedbackDetail, color: tokens.secondary.ns
        )
        closeButton = RoundCloseButton(icon: Metrics.Modal.close, label: "Fechar a prévia", theme: theme)
        removeButton = ActionButton("Remover print", style: .destructive, theme: theme)
        backButton = ActionButton("Voltar", style: .normal, theme: theme)
        face = SurfaceView(.field, radius: Metrics.Feedback.fieldRadius, theme: theme)
        super.init(frame: .zero)
        for button in [removeButton, backButton] { button.label.font = Fonts.feedbackSmallButton }
        picture.setAccessibilityElement(true)
        picture.setAccessibilityRole(.image)
        for view in [name, size, closeButton, face, picture, text, removeButton, backButton] { card.addSubview(view) }
        addSubview(card)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ print: PreparedPrint?) {
        guard let print else { return picture.picture = nil }
        name.text = print.attachment.localName
        size.text = FeedbackTexts.size(print.attachment.data.count)
        picture.picture = print.picture.image
        picture.setAccessibilityLabel("Prévia de \(print.attachment.localName)")
        needsLayout = true
    }

    func apply(_ theme: Theme) {
        let tokens = Tokens.of(theme)
        card.apply(theme)
        name.color = tokens.text.ns
        for label in [size, text] { label.color = tokens.secondary.ns }
        closeButton.apply(theme)
        for button in [removeButton, backButton] { button.apply(theme) }
        face.theme = theme
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias P = Metrics.Feedback.Preview
        let width = P.size.width, right = width - P.marginX, round = Metrics.Feedback.round
        card.radius = Metrics.Modal.of(windowHeight: bounds.height).radius
        card.frame = cardPlace(P.size)
        let line = (name.font.pointSize * Metrics.Text.lineHeight).rounded(.up), middle = P.marginY + line / 2
        // The X is as far from the edge as the rest, and what takes the click goes past it.
        closeButton.frame = CGRect(
            x: right - (round + Metrics.Modal.close) / 2, y: middle - round / 2, width: round, height: round
        )
        let sizeWidth = size.naturalWidth, room = closeButton.frame.minX - P.marginX - P.sizeGap * 2 - sizeWidth
        name.place(x: P.marginX, midY: middle, width: max(0, min(name.naturalWidth, room)))
        size.place(x: name.frame.maxX + P.sizeGap, midY: middle, width: sizeWidth)
        let buttonsY = card.bounds.height - P.marginY - Metrics.Button.smallHeight
        let textLine = Metrics.Feedback.detailLine
        let imageY = P.marginY + line + P.imageTop, below = buttonsY - P.imageTop - textLine - P.textGap - imageY
        face.frame = CGRect(x: P.marginX, y: imageY, width: right - P.marginX, height: max(0, min(P.image, below)))
        picture.frame = face.frame.insetBy(dx: P.imageInset, dy: P.imageInset)
        text.place(x: P.marginX, midY: face.frame.maxY + P.textGap + textLine / 2, width: right - P.marginX)
        removeButton.frame = CGRect(x: P.marginX, y: buttonsY, width: removeButton.smallWidth, height: Metrics.Button.smallHeight)
        let backWidth = backButton.smallWidth
        backButton.frame = CGRect(x: right - backWidth, y: buttonsY, width: backWidth, height: Metrics.Button.smallHeight)
    }
}
