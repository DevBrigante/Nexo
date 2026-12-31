import AppKit
import NexoCanvas

/// The question before a worktree leaves, with its whole branch and folder. What Git ignores there is in no commit and goes to
/// the Trash too: when there is any, all the names are in a list, however long, and the list scrolls when
/// it is taller than its room.
final class RemovalQuestionView: WorktreeCardView {
    static let heading = "Arquivos ignorados que vão junto para a Lixeira:"

    let branch: TextLabel
    let folder: TextLabel
    let secondary: TextLabel
    let headingLabel: TextLabel
    let list = NSScrollView(frame: .zero)
    let names = NSTextView(usingTextLayoutManager: false)
    private let well: SurfaceView
    private let fade: FadeView
    /// Before anything is cut to fit in a small window.
    private let whole: (branch: String, folder: String)
    private let files: String
    /// Of all the names, which only change of color.
    private var measured: (width: CGFloat, height: CGFloat)?
    private var hasFiles: Bool { !files.isEmpty }

    /// `branch`, `folder` and `files` have nothing that cannot be seen.
    init(branch: String, folder: String, files: [String], theme: Theme, onAnswer: @escaping (Int) -> Void) {
        typealias R = Metrics.Removal
        let tokens = Tokens.of(theme), question = "Remover esta worktree?", letters = Metrics.Modal.regular
        whole = (branch, folder)
        self.files = files.joined(separator: "\n")
        self.branch = TextLabel(branch, font: letters.strongFont, color: tokens.text.ns, lines: R.nameLines)
        self.folder = TextLabel(folder, font: letters.commandFont, color: tokens.secondary.ns, lines: R.nameLines)
        secondary = TextLabel(
            "A pasta está sem alterações pendentes e sem terminais ativos.\nSó a pasta será removida. A branch fica no Git.",
            font: letters.textFont, color: tokens.secondary.ns, lines: Metrics.Dialog.textLines
        )
        headingLabel = TextLabel(Self.heading, font: letters.textFont(weight: 500), color: tokens.text.ns)
        well = SurfaceView(.field, radius: Metrics.RemovalList.listRadius, theme: theme)
        fade = FadeView(over: list, color: tokens.fieldBackground.ns)
        super.init(title: question, back: "Voltar", confirm: "Remover worktree", style: .destructive, theme: theme) { onAnswer(0) }
        // The title does not tell which one.
        setAccessibilityLabel("\(question) \(branch)")
        confirmButton.onClick = { onAnswer(1) }
        for view in [self.branch, self.folder, secondary] { card.addSubview(view) }
        guard hasFiles else { return }
        for view in [headingLabel, well, list, fade] { card.addSubview(view) }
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
        // What scrolls does not go over the corners of what is behind it.
        list.wantsLayer = true
        list.layer?.cornerRadius = L.listRadius
        list.layer?.masksToBounds = true
    }

    private func showNames() {
        let paragraph = NSMutableParagraphStyle()
        // A path has few spaces, and none of it is left out.
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.headIndent = Metrics.RemovalList.hanging
        paragraph.paragraphSpacing = Metrics.RemovalList.nameSpacing
        names.textStorage?.setAttributedString(NSAttributedString(string: files, attributes: [
            .font: Fonts.worktreeFiles, .foregroundColor: tokens.text.ns, .paragraphStyle: paragraph,
        ]))
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        branch.color = tokens.text.ns
        folder.color = tokens.secondary.ns
        secondary.color = tokens.secondary.ns
        headingLabel.color = tokens.text.ns
        well.theme = theme
        fade.color = tokens.fieldBackground.ns
        if hasFiles { showNames() }
    }

    private var plain: Metrics.Removal.Plain? {
        hasFiles ? nil : (measures == .compact ? .compact : .regular)
    }

    override func showLetters() {
        branch.font = measures.strongFont
        folder.font = measures.commandFont
        secondary.font = measures.textFont
        secondary.linePitch = plain?.textPitch ?? (measures == .compact ? Metrics.Removal.compactTextPitch : Metrics.Removal.textPitch)
        headingLabel.font = measures.textFont(weight: 500)
    }

    override func layout() {
        super.layout()
        typealias R = Metrics.Removal
        typealias L = Metrics.RemovalList
        measureWindow()
        let measures = measures, isLow = measures == .compact, plain = plain
        let x = plain?.inset ?? measures.margin
        let cardWidth = min(measures.scaled(R.width), roomWidth), width = cardWidth - x * 2
        let folderGap = plain?.folderGap ?? R.folderTop
        let textTop = plain?.textGap ?? (isLow ? R.compactTextTop : R.textTop)
        let headingTop = isLow ? L.compactHeadingTop : L.headingTop, listTop = isLow ? L.compactListTop : L.listTop
        let top = plain?.branchY ?? (measures.header + (isLow ? R.compactBranchTop : R.branchTop))
        let secondaryHeight = max(secondary.height(forWidth: width), plain.map { R.Plain.line + $0.textPitch } ?? 0)
        let headingHeight = hasFiles ? headingTop + headingLabel.lineHeight + listTop : 0
        let toButtons = plain?.buttonGap ?? (isLow ? L.compactListBottom : L.listBottom)
        let end = toButtons + measures.buttonHeight + (plain?.bottom ?? measures.margin)
        // What is left in the window for the branch, the folder and the list, which gives way first.
        let left = roomHeight(forWidth: cardWidth) - (top + folderGap + textTop + secondaryHeight + headingHeight + end)
        let namesHeight = hasFiles ? namesHeight(forWidth: width) : 0, minListHeight = min(L.minListHeight, namesHeight)
        let nameRoom = left - minListHeight
        let pathLine = hasFiles ? folder.lineHeight : max(folder.lineHeight, R.Plain.pathLine)
        branch.fit(whole.branch, width: width, height: nameRoom - pathLine)
        let branchHeight = max(branch.height(forWidth: width), hasFiles ? 0 : R.Plain.line)
        folder.fit(whole.folder, width: width, height: nameRoom - branchHeight)
        let folderHeight = max(folder.height(forWidth: width), hasFiles ? 0 : pathLine)

        branch.frame = CGRect(x: x, y: top, width: width, height: branchHeight)
        folder.frame = CGRect(x: x, y: branch.frame.maxY + folderGap, width: width, height: folderHeight)
        secondary.frame = CGRect(x: x, y: folder.frame.maxY + textTop, width: width, height: secondaryHeight)
        var bottom = secondary.frame.maxY
        if hasFiles {
            headingLabel.frame = CGRect(x: x, y: bottom + headingTop, width: width, height: headingLabel.lineHeight)
            let scrolled = list.contentView.bounds.minY
            list.frame = CGRect(
                x: x, y: headingLabel.frame.maxY + listTop, width: width,
                height: max(minListHeight, min(namesHeight, L.listHeight, left - branchHeight - folderHeight))
            )
            // With all of the names in view, a gesture does not move them.
            list.verticalScrollElasticity = namesHeight > list.frame.height ? .automatic : .none
            well.frame = list.frame
            names.frame.size.width = list.contentSize.width
            // With another width, a text view scrolls to keep the same letters in view, and leaves the top.
            scroll(to: scrolled)
            fade.place(height: L.fade, radius: L.listRadius)
            bottom = list.frame.maxY
        }
        placeCard(CGSize(width: cardWidth, height: bottom + end), titleX: plain?.inset)
        let y = bottom + toButtons
        if let plain {
            let right = cardWidth - plain.trailing
            confirmButton.frame = CGRect(
                x: right - plain.confirmWidth, y: y, width: plain.confirmWidth, height: measures.buttonHeight
            )
            backButton.frame = CGRect(
                x: confirmButton.frame.minX - plain.spacing - plain.backWidth, y: y, width: plain.backWidth, height: measures.buttonHeight
            )
        } else {
            placeButtons([backButton, confirmButton], y: y)
        }
    }

    /// Measured apart: to resize the names before their list has a size leaves it scrolled.
    private func namesHeight(forWidth width: CGFloat) -> CGFloat {
        if let measured, measured.width == width { return measured.height }
        let inset = names.textContainerInset
        let storage = NSTextStorage(attributedString: names.attributedString()), layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width - inset.width * 2, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        // The layout does not keep its text alive.
        let height = withExtendedLifetime(storage) {
            layout.ensureLayout(for: container)
            return (layout.usedRect(for: container).height + inset.height * 2).rounded(.up)
        }
        measured = (width, height)
        return height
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
