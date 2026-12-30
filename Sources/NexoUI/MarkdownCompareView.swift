import AppKit
import NexoCanvas
import NexoProtocol

/// What the person has beside what the disk has. Nothing is joined, and nothing goes away until they choose.
final class MarkdownCompareView: WorktreeCardView {
    enum Kind: Equatable {
        /// The file was changed by something else.
        case changed
        /// Only the person wrote: it is what they had when a window ended.
        case draft
        /// What another program wrote just as Nexo saved, which is not in the file.
        case beside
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
    let kind: Kind
    private let name: String

    init(_ kind: Kind, name: String, theme: Theme, onAnswer: @escaping (Answer) -> Void) {
        self.kind = kind
        self.name = CleanName.clean(name)
        let (mineName, diskName, useDisk, keepMine) = switch kind {
        case .changed, .draft: ("Seu rascunho", "Versão em disco", "Usar versão em disco", "Manter rascunho")
        case .beside: ("Sua versão", "Outra versão", "Usar outra versão", "Manter sua versão")
        case .otherFile: ("Último conteúdo", "Arquivo selecionado", "Usar este arquivo", "")
        }
        mine = VersionView(mineName, isDraft: true, theme: theme)
        disk = VersionView(diskName, isDraft: false, theme: theme)
        hint = TextLabel(font: Fonts.worktreeLabel(.regular), color: Tokens.of(theme).secondary.ns)
        keepButton = ActionButton(keepMine, style: .normal, theme: theme)
        super.init(
            title: Self.title(kind, self.name), back: useDisk,
            confirm: kind == .beside ? "Salvar outra como cópia…" : "Salvar como cópia…", theme: theme
        ) { onAnswer(.close) }
        keepButton.isHidden = kind == .otherFile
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

    private static func title(_ kind: Kind, _ name: String) -> String {
        switch kind {
        case .changed, .beside: "\(name) foi alterado fora do Nexo"
        case .draft: "Rascunho de \(name)"
        case .otherFile: "O arquivo selecionado é diferente"
        }
    }

    /// `isAgain` when the file changed once more while the person was deciding.
    func show(mine: String, disk: String, isAgain: Bool) {
        let lines = LineDifference.between(mine, disk)
        self.mine.show(mine, changed: lines.a)
        self.disk.show(disk, changed: lines.b)
        isWarning = isAgain
        title.text = Self.title(isAgain ? .changed : kind, name)
        setAccessibilityLabel(title.text)
        hint.text = if isAgain {
            "O arquivo mudou novamente. Compare as versões atualizadas."
        } else if kind == .beside {
            "Outro programa gravou esta versão enquanto o Nexo salvava a sua."
        } else {
            "Você pode salvar uma cópia antes de substituir a versão em disco."
        }
        hint.color = (isAgain ? tokens.warning : tokens.secondary).ns
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        mine.apply(theme)
        disk.apply(theme)
        keepButton.apply(theme)
        hint.color = (isWarning ? tokens.warning : tokens.secondary).ns
    }

    override func showLetters() {
        hint.font = Fonts.worktreeLabel(measures)
        showLetters(of: keepButton)
    }

    override func layout() {
        super.layout()
        typealias C = Metrics.MarkdownCompare
        measureWindow()
        let measures = measures, x = measures.margin, cardWidth = min(C.size.width, roomWidth)
        // In a low window the two texts are what gives way.
        let size = CGSize(width: cardWidth, height: min(C.size.height, roomHeight(forWidth: cardWidth)))
        placeCard(size)
        let width = size.width - x * 2, column = ((width - C.columnGap) / 2).rounded(.down)
        let trailing = keepButton.isHidden ? [confirmButton] : [keepButton, confirmButton]
        let allButtons = [backButton] + trailing
        func rowWidth(for buttonMeasures: Metrics.Modal) -> CGFloat {
            for button in allButtons { button.label.font = buttonMeasures.buttonFont(button.style) }
            return allButtons.reduce(0) { $0 + $1.label.naturalWidth + buttonMeasures.buttonPadding * 2 }
                + Metrics.Modal.buttonGap * CGFloat(max(0, allButtons.count - 1))
        }
        // In a narrow window that is not low, regular buttons may be wider than the card.
        var buttonMeasures = measures
        if rowWidth(for: buttonMeasures) > width, buttonMeasures != .compact {
            buttonMeasures = .compact
        }
        let wraps = rowWidth(for: buttonMeasures) > width && !trailing.isEmpty
        let buttonHeight = buttonMeasures.buttonHeight
        let bottomRowTop = size.height - measures.margin - buttonHeight
        let buttonsTop = wraps ? bottomRowTop - Metrics.Modal.buttonGap - buttonHeight : bottomRowTop
        let hintMiddle = buttonsTop - measures.bodyGap - hint.lineHeight / 2
        hint.place(x: x, midY: hintMiddle, width: width)
        let top = measures.header + mine.name.lineHeight + C.nameGap
        let height = max(0, hintMiddle - hint.lineHeight / 2 - C.hintGap - top)
        for (view, left) in [(mine, x), (disk, x + width - column)] {
            view.name.place(x: left, midY: measures.header + view.name.lineHeight / 2, width: column)
            view.frame = CGRect(x: left, y: top, width: column, height: height)
        }
        func buttonWidth(_ button: ActionButton) -> CGFloat { button.label.naturalWidth + buttonMeasures.buttonPadding * 2 }
        backButton.frame = CGRect(x: x, y: buttonsTop, width: buttonWidth(backButton), height: buttonHeight)
        var end = size.width - measures.margin
        for button in trailing.reversed() {
            let itemWidth = buttonWidth(button)
            button.frame = CGRect(x: end - itemWidth, y: bottomRowTop, width: itemWidth, height: buttonHeight)
            end -= itemWidth + Metrics.Modal.buttonGap
        }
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
        let whole = NSMutableAttributedString(string: content, attributes: attributes(Fonts.body, tokens.text))
        let lines = TextLines(content), letters = content as NSString
        for line in 0..<lines.count {
            let range = lines.range(of: line), isTitle = MarkdownLook(of: range, in: letters) == .title
            guard isTitle || changed.contains(line) else { continue }
            whole.setAttributes(attributes(
                isTitle ? Fonts.noteTitle : Fonts.body, changed.contains(line) ? color : tokens.text,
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

    /// Both are a place to read, as a field is, and none of them is the paper of a note.
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        Surface.of(.field, tokens.theme, options: .current).draw(in: bounds, radius: Metrics.MarkdownCompare.radius, context: context)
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
