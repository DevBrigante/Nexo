import AppKit
import NexoProtocol

/// The chats and the files of an open `@`. The cursor stays in the field, which has all the keys.
final class ChatMentionListView: NSView {
    var onChoose: ((ChatMentionCandidate) -> Void)?
    var onMark: ((ChatMentionChip.Target) -> Void)?
    private let face: SurfaceView
    private let scrollView = NSScrollView()
    private let content = ChatMentionContent()
    private let footer: TextLabel
    private lazy var divider: FaceView = FaceView { [unowned self] in
        Tokens.of(theme).dialogBorder.ns.setFill()
        divider.bounds.fill()
    }
    private var theme: Theme
    private var headers: [TextLabel] = []
    private var rows: [ChatMentionRow] = []
    private var message: TextLabel?
    private var contentHeight: CGFloat = 0

    init(theme: Theme) {
        self.theme = theme
        face = SurfaceView(.menu, radius: Metrics.Chat.Mentions.radius, theme: theme)
        footer = TextLabel(font: Fonts.caption, color: Tokens.of(theme).secondary.ns)
        super.init(frame: .zero)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = content
        for view in [face, scrollView, divider, footer] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Chats e arquivos para mencionar")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ session: ChatMentionSession, theme: Theme) {
        self.theme = theme
        let tokens = Tokens.of(theme)
        face.theme = theme
        divider.needsDisplay = true
        let shown = (session.current ?? ChatMentionResults(query: "")).shown, count = shown.chats.count + shown.files.count
        headers.forEach { $0.removeFromSuperview() }
        rows.forEach { $0.removeFromSuperview() }
        message?.removeFromSuperview()
        headers = []
        message = nil
        let old = rows
        rows = (shown.chats + shown.files).enumerated().map { index, candidate in
            let known = old.first { $0.candidate == candidate && $0.theme == theme }
            let row = known ?? ChatMentionRow(candidate, theme: theme)
            row.show(match: session.query?.match(in: ChatPlainText.mentionName(candidate.name)), isMarked: candidate.target == session.marked)
            row.setAccessibilityLabel(candidate.spoken(at: index, of: count))
            row.onClick = { [weak self] in self?.onChoose?(candidate) }
            row.onPointer = { [weak self] in self?.onMark?(candidate.target) }
            content.addSubview(row)
            return row
        }
        layoutRows(session, chats: shown.chats.count)
        let foot = session.footer
        footer.text = foot?.text ?? ""
        footer.color = (foot?.isWarning == true ? tokens.warning : tokens.secondary).ns
        footer.isHidden = foot == nil
        divider.isHidden = foot == nil
        needsLayout = true
    }

    private func header(_ text: String) -> TextLabel {
        let label = TextLabel(text, font: Fonts.strongCaption, color: Tokens.of(theme).secondary.ns)
        content.addSubview(label)
        headers.append(label)
        return label
    }

    private func layoutRows(_ session: ChatMentionSession, chats: Int) {
        typealias M = Metrics.Chat.Mentions
        let width = M.width - M.padding * 2
        var y: CGFloat = 0
        func section(_ title: String) {
            header(title).place(x: M.headerX, midY: y + M.header / 2, width: width - M.headerX * 2)
            y += M.header
        }
        for (index, row) in rows.enumerated() {
            if index == 0, chats > 0 { section("Chats") }
            if index == chats { section(session.query?.text.isEmpty == true ? "Arquivos com mudança" : "Arquivos") }
            row.frame = CGRect(x: 0, y: y, width: width, height: row.isChat ? M.chat : M.file)
            y = row.frame.maxY
        }
        let isLooking = session.current == nil || session.current?.isLookingForFiles == true
        if isLooking || rows.isEmpty {
            // It takes the place of the files, and a search without anything is a little taller.
            let isEmpty = !isLooking, height = isEmpty ? M.empty : M.looking
            let nothing = session.query?.text.isEmpty == true ? "Escreva o nome de um arquivo." : "Nada encontrado."
            let text = isEmpty ? nothing : session.current == nil && rows.isEmpty ? "Procurando…" : "Procurando arquivos…"
            let label = TextLabel(text, font: Fonts.secondaryText, color: Tokens.of(theme).secondary.ns)
            label.place(x: M.headerX, midY: y + height / 2, width: width - M.headerX * 2)
            content.addSubview(label)
            message = label
            y += height
        }
        contentHeight = y
        content.frame = CGRect(x: 0, y: 0, width: width, height: y)
        content.order = rows
        if let marked = rows.first(where: \.isMarked) { content.scrollToVisible(marked.frame) }
    }

    private var footerHeight: CGFloat { footer.isHidden ? 0 : Metrics.Chat.Mentions.footer + Metrics.Chat.Mentions.footerGap }
    var naturalHeight: CGFloat { contentHeight + footerHeight + Metrics.Chat.Mentions.padding * 2 }

    override func layout() {
        super.layout()
        typealias M = Metrics.Chat.Mentions
        face.frame = bounds
        let inside = bounds.insetBy(dx: M.padding, dy: M.padding)
        scrollView.frame = CGRect(x: inside.minX, y: inside.minY, width: inside.width, height: max(0, inside.height - footerHeight))
        content.frame.size.width = inside.width
        for row in rows { row.frame.size.width = inside.width }
        divider.frame = CGRect(x: inside.minX, y: inside.maxY - M.footer, width: inside.width, height: Metrics.border)
        footer.place(x: inside.minX + M.headerX, midY: inside.maxY - M.footer / 2, width: inside.width - M.headerX * 2)
        if let marked = rows.first(where: \.isMarked) { content.scrollToVisible(marked.frame) }
    }

    // What is between the rows is still the list, and a click there does not go to the conversation behind it.
    override func mouseDown(with event: NSEvent) {}
}

private final class ChatMentionContent: NSView {
    var order: [NSView] = [] { didSet { setAccessibilityChildrenInNavigationOrder(order) } }
    override var isFlipped: Bool { true }
}

private final class ChatMentionRow: Clickable {
    let candidate: ChatMentionCandidate
    let theme: Theme
    var onPointer: (() -> Void)?
    private(set) var isMarked = false
    private var match: NSRange?
    private lazy var drawing = FaceView { [unowned self] in drawRow() }

    init(_ candidate: ChatMentionCandidate, theme: Theme) {
        self.candidate = candidate
        self.theme = theme
        super.init(label: candidate.name)
        toolTip = ChatPlainText.mentionName(candidate.name)
        addSubview(drawing)
    }

    var isChat: Bool { if case .chat = candidate.target { true } else { false } }

    func show(match: NSRange?, isMarked: Bool) {
        self.match = match
        self.isMarked = isMarked
        setAccessibilitySelected(isMarked)
        drawing.needsDisplay = true
    }

    override func hoverChanged() { if isHovered { onPointer?() } }

    override func layout() {
        super.layout()
        drawing.frame = bounds
    }

    private func drawRow() {
        typealias M = Metrics.Chat.Mentions
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let tokens = Tokens.of(theme), color = tokens.secondary.ns
        if isMarked {
            let radius = isChat ? M.chatRadius : M.fileRadius
            Surface.of(.subtle, theme, options: .current).draw(in: bounds, radius: radius, context: context)
        }
        let side = isChat ? M.chatArt : M.fileIcon, middle = M.rowLeading + M.chatArt / 2
        let icon = CGRect(x: middle - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        switch candidate.target {
        case .chat:
            if let agent = candidate.agent {
                AgentArtwork.draw(agent, theme: theme, in: icon, fallbackColor: color)
            } else {
                ChatIcon.chat.draw(in: icon, color: color)
            }
        case .file: ChatIcon.file.draw(in: icon, color: color)
        case .folder: ChatIcon.folder.draw(in: icon, color: color)
        }
        let start = M.rowLeading + M.chatArt + M.gap
        var end = bounds.width - M.rowTrailing
        if !candidate.statusText.isEmpty {
            let status = NSAttributedString(string: ChatPlainText.line(candidate.statusText, limit: 30), attributes: [
                .font: Fonts.caption, .foregroundColor: ChatLook(theme).statusColor(candidate.status).ns,
            ])
            let size = status.size()
            end -= size.width.rounded(.up)
            status.draw(at: CGPoint(x: end, y: bounds.midY - size.height / 2))
            end -= M.gap
        }
        if candidate.isChild {
            end -= M.child
            ChatIcon.child.draw(in: CGRect(x: end, y: bounds.midY - M.child / 2, width: M.child, height: M.child), color: color)
            end -= M.gap / 2
        }
        let name = NSMutableAttributedString(
            string: ChatPlainText.mentionName(candidate.name), attributes: [.font: Fonts.control, .foregroundColor: tokens.text.ns]
        )
        if let match, NSMaxRange(match) <= name.length { name.addAttribute(.foregroundColor, value: tokens.blue.ns, range: match) }
        let place = NSAttributedString(
            string: ChatPlainText.line(candidate.place), attributes: [.font: Fonts.caption, .foregroundColor: color]
        )
        if isChat {
            draw(name, x: start, middle: M.nameY, end: end)
            draw(place, x: start, middle: M.placeY, end: end)
        } else {
            let width = min(name.size().width.rounded(.up), end - start)
            draw(name, x: start, middle: bounds.midY, end: start + width)
            draw(place, x: start + width + M.gap, middle: bounds.midY, end: end)
        }
    }

    private func draw(_ text: NSAttributedString, x: CGFloat, middle: CGFloat, end: CGFloat) {
        guard end > x, text.length > 0 else { return }
        let line = NSMutableAttributedString(attributedString: text), paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
        let height = text.size().height
        line.draw(
            with: CGRect(x: x, y: middle - height / 2, width: end - x + Metrics.Text.slack, height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil
        )
    }
}
