import AppKit
import NexoCanvas
import NexoProtocol

/// What the person has beside what the disk has. Nothing is joined, and nothing goes away until they choose.
final class MarkdownCompareView: CardModalView {
    enum Kind: Equatable {
        /// The file was changed by something else.
        case changed
        /// The person chose a file that has something else.
        case otherFile
    }

    enum Answer: Equatable {
        case close, takeDisk, keepDraft, saveCopy
    }

    let mine: VersionView
    let disk: VersionView
    let hint: TextLabel
    let keepButton: ActionButton
    var diskButton: ActionButton { backButton }
    private(set) var isWarning = false

    init(_ kind: Kind, name: String, theme: Theme, onAnswer: @escaping (Answer) -> Void) {
        let isOther = kind == .otherFile
        mine = VersionView(isOther ? "Último conteúdo" : "Seu rascunho", isDraft: true, theme: theme)
        disk = VersionView(isOther ? "Arquivo selecionado" : "Versão em disco", isDraft: false, theme: theme)
        hint = TextLabel(font: Fonts.fieldLabel, color: Tokens.of(theme).secondary.ns)
        keepButton = ActionButton("Manter rascunho", style: .normal, theme: theme)
        super.init(
            title: isOther ? "O arquivo selecionado é diferente" : "\(CleanName.clean(name)) foi alterado fora do Nexo",
            back: isOther ? "Usar este arquivo" : "Usar versão em disco", confirm: "Salvar como cópia…", theme: theme
        ) { onAnswer(.close) }
        keepButton.label.font = Fonts.panelButton
        keepButton.isHidden = isOther
        for view in [mine.name, mine, disk.name, disk, hint, keepButton] { card.addSubview(view) }
        // Unlike in the other cards, the first button is an answer, and only the X and Esc give up.
        closeButton.setAccessibilityElement(true)
        closeButton.setAccessibilityLabel("Voltar ao canvas")
        backButton.onClick = { onAnswer(.takeDisk) }
        keepButton.onClick = { onAnswer(.keepDraft) }
        confirmButton.onClick = { onAnswer(.saveCopy) }
        // Two clicks in a row must not decide what the person did not see.
        for button in [backButton, keepButton] { button.needsOwnClick = true }
        for view in [mine, disk] { view.text.onKey = { [weak self] in self?.keyDown(with: $0) } }
    }

    /// `isAgain` when the file changed once more while the person was deciding.
    func show(mine: String, disk: String, isAgain: Bool) {
        let lines = LineDifference.between(mine, disk)
        self.mine.show(mine, changed: lines.a)
        self.disk.show(disk, changed: lines.b)
        isWarning = isAgain
        hint.text = isAgain
            ? "O arquivo mudou novamente. Compare as versões atualizadas."
            : "Você pode salvar uma cópia antes de substituir a versão em disco."
        hint.color = (isAgain ? tokens.warning : tokens.secondary).ns
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        mine.apply(theme)
        disk.apply(theme)
        keepButton.apply(theme)
        hint.color = (isWarning ? tokens.warning : tokens.secondary).ns
    }

    override func layout() {
        super.layout()
        typealias C = Metrics.MarkdownCompare
        let width = min(C.size.width, max(0, bounds.width - C.margin * 2))
        let size = CGSize(width: width, height: min(C.size.height, max(0, bounds.height - C.margin * 2)))
        // In a narrow window the buttons take the sides.
        let buttons = C.diskWidth + C.keepWidth + C.copyWidth + C.buttonSpacing * 2
        let side = max(0, min(C.buttonsRight, (width - buttons) / 2))
        placeCard(size, aboveMiddle: size.height < C.size.height ? 0 : C.aboveMiddle, titleX: C.titleX)
        let column = (width - side * 2 - C.columnSpacing) / 2, height = max(0, size.height - C.columnsTop - C.columnsBottom)
        for (view, x) in [(mine, side), (disk, side + column + C.columnSpacing)] {
            view.name.place(x: x, midY: C.nameMiddle, width: column)
            view.frame = CGRect(x: x, y: C.columnsTop, width: column, height: height)
        }
        hint.place(x: side, midY: size.height - C.hintMiddle, width: width - side * 2)
        let buttonHeight = Metrics.Dialog.buttonHeight, top = size.height - C.buttonsBottom - buttonHeight
        backButton.frame = CGRect(x: side, y: top, width: C.diskWidth, height: buttonHeight)
        confirmButton.frame = CGRect(x: width - side - C.copyWidth, y: top, width: C.copyWidth, height: buttonHeight)
        keepButton.frame = CGRect(
            x: confirmButton.frame.minX - C.buttonSpacing - C.keepWidth, y: top, width: C.keepWidth, height: buttonHeight
        )
    }

    // MARK: Keyboard

    override var stops: [NSView] {
        [mine.text, disk.text, backButton] + (keepButton.isHidden ? [] : [keepButton]) + [confirmButton]
    }
    /// Return does nothing until the person goes to a button.
    override func takeKeyboard() { window?.makeFirstResponder(mine.text) }

}

/// One of the two texts, only to read.
final class VersionView: NSView {
    /// Above it, in the card.
    let name: TextLabel
    let text: VersionText
    private let scrollView = NSScrollView()
    private let isDraft: Bool
    private var content = "", changed: Set<Int> = []
    private var tokens: Tokens

    init(_ title: String, isDraft: Bool, theme: Theme) {
        self.isDraft = isDraft
        tokens = .of(theme)
        name = TextLabel(title, font: Fonts.versionName, color: tokens.text.ns)
        text = VersionText(frame: .zero)
        super.init(frame: .zero)
        text.isEditable = false
        text.isRichText = false
        text.drawsBackground = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.lineFragmentPadding = 0
        text.textContainerInset = Metrics.MarkdownCompare.textInset
        text.setAccessibilityLabel(title)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = text
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: String, changed: Set<Int>) {
        self.content = content
        self.changed = changed
        restyle()
    }

    private func restyle() {
        typealias C = Metrics.MarkdownCompare
        func attributes(_ font: NSFont, _ color: ColorValue, spacing: CGFloat = 0) -> [NSAttributedString.Key: Any] {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = Fonts.lineSpacing(for: font, pitch: C.linePitch)
            paragraph.paragraphSpacing = spacing
            return [.font: font, .foregroundColor: color.ns, .paragraphStyle: paragraph]
        }
        let color = isDraft ? tokens.success : tokens.blue
        let whole = NSMutableAttributedString(string: content, attributes: attributes(Fonts.fileName, tokens.text))
        let lines = TextLines(content), letters = content as NSString
        for line in 0..<lines.count {
            let range = lines.range(of: line), isTitle = MarkdownLook(of: range, in: letters) == .title
            guard isTitle || changed.contains(line) else { continue }
            whole.setAttributes(attributes(
                isTitle ? Fonts.versionTitle : Fonts.fileName, changed.contains(line) ? color : tokens.text,
                spacing: isTitle ? C.titleSpacing : 0
            ), range: range)
        }
        text.textStorage?.setAttributedString(whole)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        name.color = tokens.text.ns
        needsDisplay = true
        restyle()
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        text.minSize = bounds.size
        text.setFrameSize(CGSize(width: bounds.width, height: max(bounds.height, text.frame.height)))
        text.sizeToFit()
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Metrics.MarkdownCompare.radius
        (isDraft ? tokens.draftPaper : tokens.diskPaper).ns.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

final class VersionText: NSTextView {
    /// The keys that are of the card.
    var onKey: ((NSEvent) -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\u{1B}", "\t", "\u{19}": onKey?(event)
        default: super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {}
    override func complete(_ sender: Any?) {}
}
