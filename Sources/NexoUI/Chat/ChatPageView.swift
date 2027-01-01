import AppKit
import NexoProtocol

/// A chat with the window to itself: its name at the top, and the conversation where the canvas was. The rail and the list beside
/// the desk go on as they are.
final class ChatPageView: NSView {
    struct Header: Equatable {
        var title = ""
        var agent = Agent.claudeCode
        /// Where the chat works. `nil` while nobody knows, or without a project.
        var branch: String?
    }

    let chat: ChatView
    let canvasButton: ChatIconButton
    let backButton: ChatIconButton
    /// Only with something to choose in it.
    let moreButton: ChatIconButton
    let title: TextLabel
    let branch: TextLabel
    /// The person wants what was there before the chat.
    var onLeave: (() -> Void)?
    var onMore: ((NSView) -> Void)? { didSet { moreButton.isHidden = onMore == nil } }
    /// What is above the field has to go somewhere else.
    var onFieldMoved: (() -> Void)?
    private(set) var header = Header()
    private var theme: Theme
    private var desk = CGRect.zero
    private var isNarrow = false
    /// A key that the chat does not want comes back here, and goes on from here.
    private var isGivingKey = false
    private lazy var art: FaceView = FaceView { [unowned self] in
        AgentArtwork.draw(header.agent, theme: theme, in: art.bounds, fallbackColor: Tokens.of(theme).secondary.ns)
    }
    private lazy var branchIcon: FaceView = FaceView { [unowned self] in
        DeskIcon.branch.draw(in: branchIcon.bounds, color: Tokens.of(theme).secondary.ns)
    }

    init(_ state: ChatViewState, clipboard: any Clipboard, theme: Theme) {
        typealias P = Metrics.Chat.Page
        self.theme = theme
        let tokens = Tokens.of(theme)
        chat = ChatView(state, clipboard: clipboard, theme: theme)
        canvasButton = ChatIconButton(.canvas, size: P.canvasIcon, label: "Ir para o canvas", theme: theme)
        backButton = ChatIconButton(.back, size: P.backIcon, label: "Voltar ao canvas", theme: theme)
        moreButton = ChatIconButton(.more, size: P.moreIcon, label: "Opções do chat", theme: theme)
        title = TextLabel(font: Fonts.chatTitle(isNarrow: false), color: tokens.text.ns)
        branch = TextLabel(font: Fonts.worktreeBar, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        super.init(frame: .zero)
        backButton.isFilled = true
        moreButton.isHidden = true
        for view in [chat, art, title, branchIcon, branch, backButton, canvasButton, moreButton] { addSubview(view) }
        backButton.onClick = { [weak self] in self?.onLeave?() }
        canvasButton.onClick = { [weak self] in self?.onLeave?() }
        moreButton.onClick = { [weak self] in
            guard let self else { return }
            onMore?(moreButton)
        }
        chat.onFieldMoved = { [weak self] in self?.onFieldMoved?() }
        chat.outerStops = [backButton, canvasButton, moreButton]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The top is the title bar, and the sides are of the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let found = super.hitTest(point)
        return found === self || found === title || found === branch ? nil : found
    }

    // MARK: Showing

    func show(_ new: Header) {
        guard new != header else { return }
        header = new
        title.text = ChatPlainText.line(new.title, limit: 200)
        branch.accessibleText = new.branch.map { "Branch \($0)" }
        art.needsDisplay = true
        needsLayout = true
    }

    func apply(_ theme: Theme) {
        guard theme != self.theme else { return }
        self.theme = theme
        let tokens = Tokens.of(theme)
        title.color = tokens.text.ns
        branch.color = tokens.secondary.ns
        for button in [canvasButton, backButton, moreButton] { button.apply(theme) }
        for view in [art, branchIcon] { view.needsDisplay = true }
        chat.apply(theme)
    }

    // MARK: Keyboard

    var hasKeyboard: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    func takeKeyboard() { chat.takeKeyboard() }

    /// Of who has the keyboard when it is not the chat itself. False when the chat already had it.
    @discardableResult
    func take(_ event: NSEvent) -> Bool {
        guard !isGivingKey else { return false }
        isGivingKey = true
        defer { isGivingKey = false }
        chat.keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        let isInChat = (window?.firstResponder as? NSView)?.isDescendant(of: chat) == true
        if isInChat || !take(event) { super.keyDown(with: event) }
    }

    // MARK: Places

    /// `desk` is where the conversation goes, with the list beside it or not.
    func place(in area: CGRect, desk: CGRect, isNarrow: Bool) {
        if frame != area { frame = area }
        guard self.desk != desk || self.isNarrow != isNarrow else { return }
        self.desk = desk
        self.isNarrow = isNarrow
        needsLayout = true
    }

    /// From the top of what the person writes in to the end of the window.
    var fieldInset: CGFloat {
        let field = chat.composer.frame
        return bounds.maxY - chat.frame.minY - field.minY + Metrics.Chat.Page.noticeGap
    }

    /// Where the pointer is an I, a hand or an arrow. `found` is what a click there reaches.
    func cursor(over found: NSView?, at point: CGPoint) -> NSCursor {
        if let button = found as? Clickable { return button.isEnabled ? .pointingHand : .arrow }
        if let text = found as? ChatSelectableText, text.onMention != nil, text.mention(at: text.convert(point, from: self)) != nil {
            return .pointingHand
        }
        return found is NSText || found is NSTextField ? .iBeam : .arrow
    }

    override func layout() {
        super.layout()
        typealias P = Metrics.Chat.Page
        chat.frame = desk
        backButton.isHidden = !isNarrow
        canvasButton.isHidden = isNarrow
        let middle = desk.minY / 2, side = P.button
        func square(_ x: CGFloat, _ size: CGFloat) -> CGRect { CGRect(x: x, y: middle - size / 2, width: size, height: size) }
        backButton.frame = square(P.backX, side)

        let artSide = isNarrow ? P.narrowArt : P.art
        let start = isNarrow ? backButton.frame.maxX + P.narrowGap : desk.minX + P.leading
        art.frame = square(start, artSide)
        let moreEnd = bounds.maxX - (isNarrow ? P.narrowMargin : P.trailing) + (side - P.moreIcon) / 2
        moreButton.frame = square(moreEnd - side, side)
        canvasButton.frame = square((moreButton.isHidden ? moreEnd : moreButton.frame.minX - P.buttonGap) - side, side)

        let titleX = art.frame.maxX + (isNarrow ? P.narrowGap : P.artGap)
        let titleEnd = isNarrow ? (moreButton.isHidden ? bounds.maxX - P.narrowMargin : moreButton.frame.minX) : canvasButton.frame.minX
        title.font = Fonts.chatTitle(isNarrow: isNarrow)
        title.place(x: titleX, midY: middle, width: max(0, min(title.naturalWidth, titleEnd - P.titleGap - titleX)))

        placeBranch(from: moreEnd + P.titleGap, middle)
    }

    /// At the end of the top, as on the canvas. In a narrow window the name takes its room.
    private func placeBranch(from start: CGFloat, _ middle: CGFloat) {
        typealias P = Metrics.Chat.Page
        let name = header.branch.map { ChatPlainText.line($0) } ?? ""
        branch.isHidden = isNarrow || name.isEmpty
        branchIcon.isHidden = branch.isHidden
        guard !branch.isHidden else { return }
        let end = bounds.maxX - P.margin, room = max(0, end - start - P.branchIcon - P.branchGap)
        branch.text = fitMiddle(name, width: room, font: branch.font)
        let width = min(room, branch.naturalWidth)
        branch.place(x: end - width, midY: middle, width: width)
        branchIcon.frame = CGRect(
            x: end - width - P.branchGap - P.branchIcon, y: middle - P.branchIcon / 2, width: P.branchIcon, height: P.branchIcon
        )
    }
}
