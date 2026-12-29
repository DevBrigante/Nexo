import AppKit
import NexoCanvas

/// The question before a worktree leaves, with every file that Git ignores: they are in no commit, and go to the Trash too.
/// All the names are there, however long, and the list scrolls.
final class RemovalListView: CardModalView {
    static let heading = "Arquivos ignorados que vão junto para a Lixeira:"

    let text: TextLabel
    let secondary: TextLabel
    let headingLabel: TextLabel
    let list = NSScrollView(frame: .zero)
    let names = NSTextView(usingTextLayoutManager: false)
    private let files: String
    private let widths: (back: CGFloat, confirm: CGFloat)
    private let onAnswer: (Int) -> Void

    /// `files` have nothing that is not to be seen.
    init(_ content: DialogContent, files: [String], theme: Theme, onAnswer: @escaping (Int) -> Void) {
        let tokens = Tokens.of(theme), back = content.buttons[0], confirm = content.buttons[1]
        self.files = files.joined(separator: "\n")
        self.onAnswer = onAnswer
        widths = (back.width ?? Metrics.Dialog.minButtonWidth, confirm.width ?? Metrics.Dialog.minButtonWidth)
        text = TextLabel(content.text, font: content.layout.textFont, color: tokens.text.ns)
        secondary = TextLabel(
            content.secondary, font: Fonts.secondaryText, color: tokens.secondary.ns, lines: Metrics.Dialog.textLines
        )
        secondary.linePitch = content.layout.shape.secondaryPitch
        headingLabel = TextLabel(Self.heading, font: Fonts.secondaryText, color: tokens.text.ns)
        super.init(title: content.title, back: back.title, confirm: confirm.title, style: confirm.style, theme: theme) { onAnswer(0) }
        title.accessibleText = content.spokenTitle
        setAccessibilityLabel(content.spokenTitle ?? content.title)
        confirmButton.onClick = { onAnswer(1) }
        for view in [text, secondary, headingLabel, list] { card.addSubview(view) }
        setUpList()
        showNames()
    }

    private func setUpList() {
        typealias L = Metrics.RemovalList
        names.isEditable = false
        // Nothing to choose here, and the keyboard stays with the buttons.
        names.isSelectable = false
        names.drawsBackground = false
        names.isHorizontallyResizable = false
        names.isVerticallyResizable = true
        names.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        names.autoresizingMask = [.width]
        names.textContainerInset = L.textInset
        names.textContainer?.lineFragmentPadding = 0
        names.textContainer?.widthTracksTextView = true
        names.setAccessibilityLabel(Self.heading)
        list.documentView = names
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        list.scrollerStyle = .overlay
        list.drawsBackground = false
        list.wantsLayer = true
        list.layer?.cornerRadius = L.listRadius
        list.layer?.borderWidth = Metrics.border
    }

    private func showNames() {
        let paragraph = NSMutableParagraphStyle()
        // A path has few spaces, and none of it is left out.
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.headIndent = Metrics.RemovalList.hanging
        paragraph.paragraphSpacing = Metrics.RemovalList.nameSpacing
        names.textStorage?.setAttributedString(NSAttributedString(string: files, attributes: [
            .font: Fonts.branchPath, .foregroundColor: tokens.text.ns, .paragraphStyle: paragraph,
        ]))
        list.layer?.borderColor = tokens.frameBorder.ns.cgColor
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        text.color = tokens.text.ns
        secondary.color = tokens.secondary.ns
        headingLabel.color = tokens.text.ns
        showNames()
    }

    override func layout() {
        super.layout()
        typealias L = Metrics.RemovalList
        typealias D = Metrics.Dialog
        let shape = D.Shape.removal, width = shape.size.width - D.margin * 2
        text.frame = CGRect(x: D.margin, y: shape.textY, width: width, height: text.lineHeight)
        secondary.frame = CGRect(x: D.margin, y: shape.secondaryY, width: width, height: secondary.height(forWidth: width))
        headingLabel.frame = CGRect(
            x: D.margin, y: secondary.frame.maxY + L.headingTop, width: width, height: headingLabel.lineHeight
        )
        list.frame = CGRect(x: D.margin, y: headingLabel.frame.maxY + L.listTop, width: width, height: L.listHeight)
        names.frame.size.width = list.contentSize.width
        let buttonsY = list.frame.maxY + L.listBottom
        placeCard(
            CGSize(width: shape.size.width, height: buttonsY + D.buttonHeight + shape.buttonsBottom),
            aboveMiddle: shape.aboveMiddle, titleX: shape.titleX
        )
        confirmButton.frame = CGRect(
            x: shape.size.width - shape.buttonsRight - widths.confirm, y: buttonsY, width: widths.confirm, height: D.buttonHeight
        )
        backButton.frame = CGRect(
            x: confirmButton.frame.minX - shape.buttonSpacing - widths.back, y: buttonsY, width: widths.back,
            height: D.buttonHeight
        )
    }

    // MARK: Keyboard

    /// At the button that changes nothing. Return does not confirm, as in every question.
    override func takeKeyboard() {
        window?.makeFirstResponder(backButton)
        // There may be more than what shows.
        list.flashScrollers()
    }

    override func keyDown(with event: NSEvent) {
        typealias L = Metrics.RemovalList
        let page = list.contentSize.height - L.pageOverlap, top = list.contentView.bounds.minY
        switch event.charactersIgnoringModifiers {
        case Direction.down.key: scroll(to: top + L.step)
        case Direction.up.key: scroll(to: top - L.step)
        case String(UnicodeScalar(NSPageDownFunctionKey)!): scroll(to: top + page)
        case String(UnicodeScalar(NSPageUpFunctionKey)!): scroll(to: top - page)
        case String(UnicodeScalar(NSHomeFunctionKey)!): scroll(to: 0)
        case String(UnicodeScalar(NSEndFunctionKey)!): scroll(to: .greatestFiniteMagnitude)
        default: super.keyDown(with: event)
        }
    }

    /// At once, also without Reduce Motion.
    private func scroll(to top: CGFloat) {
        // It is only as tall as what was laid out.
        if let container = names.textContainer { names.layoutManager?.ensureLayout(for: container) }
        let last = max(0, names.frame.height - list.contentSize.height)
        list.contentView.scroll(to: CGPoint(x: 0, y: min(max(0, top), last)))
        list.reflectScrolledClipView(list.contentView)
    }
}
