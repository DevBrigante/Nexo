import AppKit
import NexoCanvas

/// The question before a worktree leaves, with its whole branch and folder. What Git ignores there is in no commit and goes to
/// the Trash too: when there is any, all the names are in a list, however long, and the list scrolls.
final class RemovalQuestionView: CardModalView {
    static let heading = "Arquivos ignorados que vão junto para a Lixeira:"

    let branch: TextLabel
    let folder: TextLabel
    let secondary: TextLabel
    let headingLabel: TextLabel
    let list = NSScrollView(frame: .zero)
    let names = NSTextView(usingTextLayoutManager: false)
    /// Before anything is cut to fit in a small window.
    private let whole: (branch: String, folder: String)
    private let files: String
    private var hasFiles: Bool { !files.isEmpty }

    /// `branch`, `folder` and `files` have nothing that is not to be seen.
    init(branch: String, folder: String, files: [String], theme: Theme, onAnswer: @escaping (Int) -> Void) {
        typealias R = Metrics.Removal
        let tokens = Tokens.of(theme), question = "Remover esta worktree?"
        whole = (branch, folder)
        self.files = files.joined(separator: "\n")
        self.branch = TextLabel(branch, font: Fonts.formSection, color: tokens.text.ns, lines: R.nameLines)
        self.folder = TextLabel(folder, font: Fonts.branchPath, color: tokens.secondary.ns, lines: R.nameLines)
        secondary = TextLabel(
            "A pasta está sem alterações pendentes e sem terminais ativos.\nSó a pasta será removida. A branch fica no Git.",
            font: Fonts.secondaryText, color: tokens.secondary.ns, lines: Metrics.Dialog.textLines
        )
        secondary.linePitch = Metrics.Dialog.Shape.removal.secondaryPitch
        headingLabel = TextLabel(Self.heading, font: Fonts.secondaryText, color: tokens.text.ns)
        super.init(title: question, back: "Voltar", confirm: "Remover worktree", style: .destructive, theme: theme) { onAnswer(0) }
        // The title does not tell which one.
        setAccessibilityLabel("\(question) \(branch)")
        confirmButton.onClick = { onAnswer(1) }
        for view in [self.branch, self.folder, secondary] { card.addSubview(view) }
        guard hasFiles else { return }
        for view in [headingLabel, list] { card.addSubview(view) }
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
        branch.color = tokens.text.ns
        folder.color = tokens.secondary.ns
        secondary.color = tokens.secondary.ns
        headingLabel.color = tokens.text.ns
        if hasFiles { showNames() }
    }

    override func layout() {
        super.layout()
        typealias R = Metrics.Removal
        typealias L = Metrics.RemovalList
        typealias D = Metrics.Dialog
        let shape = D.Shape.removal, width = shape.size.width - D.margin * 2
        let secondaryHeight = secondary.height(forWidth: width)
        let headingHeight = hasFiles ? L.headingTop + headingLabel.lineHeight + L.listTop : 0
        let end = (hasFiles ? L.listBottom : D.textToButtons) + D.buttonHeight + shape.buttonsBottom
        // What is left in the window for the branch, the folder and the list, which gives way first.
        let around = shape.textY + R.folderTop + R.textTop + secondaryHeight + headingHeight + end
        let room = bounds.height - D.margin * 2 - around, nameRoom = room - (hasFiles ? L.minListHeight : 0)
        branch.fit(whole.branch, width: width, height: nameRoom - folder.lineHeight)
        let branchHeight = branch.height(forWidth: width)
        folder.fit(whole.folder, width: width, height: nameRoom - branchHeight)
        let folderHeight = folder.height(forWidth: width)

        branch.frame = CGRect(x: D.margin, y: shape.textY, width: width, height: branchHeight)
        folder.frame = CGRect(
            x: D.margin, y: max(R.folderY, branch.frame.maxY + R.folderTop), width: width, height: folderHeight
        )
        secondary.frame = CGRect(
            x: D.margin, y: max(shape.secondaryY, folder.frame.maxY + R.textTop), width: width, height: secondaryHeight
        )
        var height = max(shape.size.height, secondary.frame.maxY + end)
        if hasFiles {
            headingLabel.frame = CGRect(
                x: D.margin, y: secondary.frame.maxY + L.headingTop, width: width, height: headingLabel.lineHeight
            )
            list.frame = CGRect(
                x: D.margin, y: headingLabel.frame.maxY + L.listTop, width: width,
                height: max(L.minListHeight, min(L.listHeight, room - branchHeight - folderHeight))
            )
            names.frame.size.width = list.contentSize.width
            height = list.frame.maxY + end
        }
        placeCard(CGSize(width: shape.size.width, height: height), aboveMiddle: shape.aboveMiddle, titleX: shape.titleX)
        let buttonsY = height - shape.buttonsBottom - D.buttonHeight
        confirmButton.frame = CGRect(
            x: shape.size.width - shape.buttonsRight - R.confirmWidth, y: buttonsY, width: R.confirmWidth, height: D.buttonHeight
        )
        backButton.frame = CGRect(
            x: confirmButton.frame.minX - shape.buttonSpacing - R.backWidth, y: buttonsY, width: R.backWidth,
            height: D.buttonHeight
        )
    }

    // MARK: Keyboard

    /// At the button that changes nothing. Return does not confirm, as in every question.
    override func takeKeyboard() {
        window?.makeFirstResponder(backButton)
        // There may be more than what shows.
        if hasFiles { list.flashScrollers() }
    }

    override func keyDown(with event: NSEvent) {
        guard hasFiles else { return super.keyDown(with: event) }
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
