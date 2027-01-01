import AppKit
import NexoProtocol

/// A chat, in the window or in a piece of the canvas: the conversation, what the agent is doing and the field.
///
/// It shows a `ChatViewState` and asks for things with `onAction`. It knows nothing else, and decides nothing.
final class ChatView: NSView {
    var onAction: ((ChatScreenAction) -> Void)?
    /// To VoiceOver.
    var announce: @MainActor (String) -> Void = { _ in }
    let list: ChatListView
    let composer: ChatComposerView
    let work: ChatWorkView
    private let emptyTitle: TextLabel
    private let emptyPlace: TextLabel
    private let mentions: ChatMentionListView
    private let cover = ChatMenuCover()
    private(set) var modelMenu: ChatModelMenuView?
    private(set) var permissionMenu: ChatPermissionMenuView?
    private(set) var contextCard: ChatContextCard?
    private(set) var state: ChatViewState
    /// What is around the chat, and comes after all of it with Tab.
    var outerStops: [NSView] = []
    /// The field is in another place, or has another height.
    var onFieldMoved: (() -> Void)?
    private var theme: Theme
    private let clipboard: any Clipboard

    init(_ state: ChatViewState, clipboard: any Clipboard, theme: Theme) {
        self.state = state
        self.theme = theme
        self.clipboard = clipboard
        let context = ChatContext(theme: theme, layout: Metrics.Chat.wide, isIdle: state.work == .idle, clipboard: clipboard)
        list = ChatListView(context)
        composer = ChatComposerView(state, context)
        work = ChatWorkView(theme: theme)
        emptyTitle = TextLabel(ChatTexts.empty, font: Fonts.chatEmpty, color: context.tokens.text.ns, centered: true)
        emptyPlace = TextLabel(font: Fonts.body, color: context.tokens.secondary.ns, centered: true, truncation: .byTruncatingMiddle)
        mentions = ChatMentionListView(theme: theme)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Chat")
        for view in [list, emptyTitle, emptyPlace, work, composer, cover, mentions] { addSubview(view) }
        cover.isHidden = true
        mentions.isHidden = true
        listen()
        showAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func listen() {
        list.onAction = { [weak self] in self?.onAction?($0) }
        work.onAction = { [weak self] in self?.onAction?($0) }
        work.onResize = { [weak self] in self?.needsLayout = true }
        composer.onAction = { [weak self] in self?.onAction?($0) }
        composer.onResize = { [weak self] in self?.needsLayout = true }
        composer.onMentions = { [weak self] in self?.showMentions() }
        composer.onEscape = { [weak self] in self?.escapeInField() }
        composer.onLeave = { [weak self] in self?.leaveField($0) }
        composer.onModelMenu = { [weak self] in self?.toggleModelMenu() }
        composer.onPermissionMenu = { [weak self] in self?.togglePermissionMenu() }
        composer.onContextCard = { [weak self] in self?.toggleContextCard() }
        mentions.onChoose = { [weak self] in self?.composer.insert($0) }
        mentions.onMark = { [weak self] in self?.composer.mark($0) }
        cover.onClick = { [weak self] in self?.closeMenus() }
    }

    override var isFlipped: Bool { true }

    // MARK: Showing

    private var context: ChatContext {
        ChatContext(theme: theme, layout: Metrics.Chat.layout(bounds.size), isIdle: state.work == .idle, clipboard: clipboard)
    }

    func show(_ new: ChatViewState) {
        let old = state
        state = new
        showAll()
        ChatAnnouncements.between(old, and: new).forEach(announce)
    }

    func apply(_ theme: Theme) {
        guard theme != self.theme else { return }
        closeMenus()
        self.theme = theme
        showAll()
    }

    private func showAll() {
        let context = context, tokens = context.tokens
        list.hasOlder = state.hasOlder
        list.show(state.items, context)
        list.isHidden = state.items.isEmpty
        work.show(state.work, theme: theme)
        composer.show(state, context)
        emptyTitle.color = tokens.text.ns
        emptyPlace.color = tokens.secondary.ns
        emptyPlace.text = ChatPlainText.line(state.place)
        for view in [emptyTitle, emptyPlace] { view.isHidden = !state.items.isEmpty }
        modelMenu?.update(state.models)
        permissionMenu?.update(state.permission)
        // The measure is gone, and there is nothing to tell.
        if let use = state.context { contextCard?.update(use) } else if contextCard != nil { closeMenus() }
        needsLayout = true
    }

    /// Where the keyboard starts.
    func takeKeyboard() { window?.makeFirstResponder(composer.text) }

    // MARK: Menus

    private var isMenuOpen: Bool { modelMenu != nil || permissionMenu != nil || contextCard != nil }

    private func toggleModelMenu() {
        let wasOpen = modelMenu != nil
        closeMenus()
        guard !wasOpen else { return }
        let menu = ChatModelMenuView(state.models, isCompact: context.layout.isCompact, theme: theme)
        menu.onAction = { [weak self] in self?.onAction?($0) }
        menu.onClose = { [weak self] in self?.closeMenus() }
        modelMenu = menu
        composer.modelPill.isOpen = true
        open(menu)
        menu.takeKeyboard()
    }

    private func togglePermissionMenu() {
        let wasOpen = permissionMenu != nil
        closeMenus()
        guard !wasOpen else { return }
        let menu = ChatPermissionMenuView(state.permission, agent: state.agent, theme: theme)
        menu.onAction = { [weak self] in self?.onAction?($0) }
        menu.onClose = { [weak self] in self?.closeMenus() }
        permissionMenu = menu
        composer.permissionPill.isOpen = true
        open(menu)
        window?.makeFirstResponder(menu)
    }

    private func toggleContextCard() {
        let wasOpen = contextCard != nil
        closeMenus()
        guard !wasOpen, let use = state.context else { return }
        let card = ChatContextCard(use, theme: theme)
        card.onAction = { [weak self] in self?.onAction?($0) }
        card.onClose = { [weak self] in self?.closeMenus() }
        contextCard = card
        composer.ring.isOpen = true
        open(card)
        card.takeKeyboard()
    }

    private func open(_ menu: NSView) {
        composer.closeMentions(isDismissal: true)
        addSubview(menu, positioned: .above, relativeTo: cover)
        menusChanged()
        layoutSubtreeIfNeeded()
        guard let layer = menu.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = DisplayOptions.current.reducesMotion ? Metrics.Motion.reduced : Metrics.Motion.menu
        layer.add(fade, forKey: "fade")
    }

    /// The keyboard goes back to the button that opened it.
    func closeMenus() {
        guard isMenuOpen else { return }
        let opener: NSView = contextCard != nil ? composer.ring : modelMenu == nil ? composer.permissionPill : composer.modelPill
        let menus = ([modelMenu, permissionMenu, contextCard] as [NSView?]).compactMap(\.self)
        let hadKeyboard = menus.contains { (window?.firstResponder as? NSView)?.isDescendant(of: $0) == true }
        modelMenu = nil
        permissionMenu = nil
        contextCard = nil
        composer.modelPill.isOpen = false
        composer.permissionPill.isOpen = false
        composer.ring.isOpen = false
        // Before they go, or the window would keep it for itself.
        if hadKeyboard { window?.makeFirstResponder(opener.isHidden ? composer.text : opener) }
        menus.forEach { $0.removeFromSuperview() }
        menusChanged()
    }

    private func menusChanged() {
        cover.isHidden = !isMenuOpen
        composer.isMenuOpen = isMenuOpen
        list.isObscured = isMenuOpen || !mentions.isHidden
        needsLayout = true
    }

    private func showMentions() {
        let session = composer.session
        mentions.isHidden = !session.isOpen
        if session.isOpen { mentions.show(session, theme: theme) }
        menusChanged()
    }

    // MARK: Keyboard

    /// Esc has already closed what was open over the field.
    private func escapeInField() {
        if isMenuOpen { return closeMenus() }
        if state.escapeStops(composer.written) { onAction?(.stop) }
    }

    private func leaveField(_ step: Int) {
        // The question that waits may be out of sight, and the keyboard only goes to what is there.
        if step > 0 { list.showFirstRequest() }
        moveFocus(from: composer.text, step)
    }

    /// From the field to the conversation, where a question comes first, then to what goes on and to the tools.
    private var stops: [NSView] {
        var stops: [NSView] = [composer.text]
        for others in [list.stops, work.stops, composer.stops, outerStops] { stops.append(contentsOf: others) }
        return stops
    }

    private func moveFocus(from view: NSView?, _ step: Int) {
        let stops = stops.filter { !$0.isHiddenOrHasHiddenAncestor && $0.acceptsFirstResponder }
        guard !stops.isEmpty else { return }
        let index = stops.firstIndex { $0 === view } ?? 0
        let next = stops[(index + step + stops.count) % stops.count]
        list.reveal(next)
        // Showing a question may have changed what it can do.
        if next.acceptsFirstResponder { window?.makeFirstResponder(next) } else { takeKeyboard() }
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        let focused = window?.firstResponder as? NSView
        switch event.specialKey {
        case .tab: moveFocus(from: focused, 1)
        case .backTab: moveFocus(from: focused, -1)
        case .pageUp: list.scrollByPage(-1)
        case .pageDown: list.scrollByPage(1)
        case .end: list.scrollToEnd()
        case .carriageReturn, .enter: press(focused, event)
        default:
            switch event.charactersIgnoringModifiers {
            // It answers nothing: it only goes back to where the person writes.
            case "\u{1B}": takeKeyboard()
            case " ": press(focused, event)
            default: type(event)
            }
        }
    }

    /// Return and Space press what has the ring. Held down, they may be of what was here before.
    private func press(_ view: NSView?, _ event: NSEvent) {
        guard let control = view as? Clickable, control.isEnabled, !event.isARepeat else { return }
        control.onClick?()
    }

    /// What is typed anywhere in the chat is for the field.
    private func type(_ event: NSEvent) {
        guard event.isOfText else { return super.keyDown(with: event) }
        takeKeyboard()
        composer.text.keyDown(with: event)
    }

    // MARK: Places

    override func setFrameSize(_ newSize: NSSize) {
        let isNewLayout = Metrics.Chat.layout(newSize) != Metrics.Chat.layout(frame.size)
        super.setFrameSize(newSize)
        guard isNewLayout else { return }
        // The menus have other measures too.
        closeMenus()
        list.show(state.items, context)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        typealias C = Metrics.Chat
        let look = context.layout, width = min(C.column, max(1, bounds.width - look.fieldSide * 2))
        let x = ((bounds.width - width) / 2).rounded()
        composer.mostHeight = max(C.Field.tools * 2, bounds.height * C.Field.share)
        let field = composer.height(forWidth: width).rounded(.up)
        let oldField = composer.frame
        composer.frame = CGRect(x: x, y: bounds.height - look.fieldBottom - field, width: width, height: field)
        composer.needsLayout = true
        var end = composer.frame.minY - look.fieldTop
        if !work.isHidden {
            let height = work.naturalHeight
            work.frame = CGRect(x: x, y: composer.frame.minY - C.Work.below - height, width: width, height: height)
            end = work.frame.minY - C.Work.below
        }
        list.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, end))
        let gap = emptyPlace.text.isEmpty ? 0 : C.Empty.gap + emptyPlace.lineHeight, middle = max(0, end) / 2 - gap / 2
        let room = max(0, bounds.width - look.side * 2)
        emptyTitle.place(x: look.side, midY: middle, width: room)
        emptyPlace.place(x: look.side, midY: middle + emptyTitle.lineHeight / 2 + gap / 2, width: room)
        cover.frame = bounds
        layoutMenus(look)
        if composer.frame != oldField { onFieldMoved?() }
    }

    /// Above the field, and never over it. What does not fit scrolls inside.
    private func layoutMenus(_ look: Metrics.Chat.Layout) {
        typealias C = Metrics.Chat
        let field = composer.frame, room = max(0, field.minY - look.fieldTop), most = max(1, bounds.width - look.fieldSide * 2)
        func place(_ view: NSView, size: CGSize, start: CGFloat, above: CGFloat) {
            let width = min(size.width, most), height = min(size.height, max(0, room - above))
            let x = min(max(look.fieldSide, start), bounds.width - look.fieldSide - width)
            view.frame = CGRect(x: x.rounded(), y: field.minY - above - height, width: width, height: height)
        }
        if !mentions.isHidden {
            place(
                mentions, size: CGSize(width: C.Mentions.width, height: mentions.naturalHeight), start: field.minX,
                above: C.Mentions.above
            )
        }
        if let modelMenu {
            let start = composer.convert(composer.modelPill.frame.origin, to: self).x
            place(modelMenu, size: modelMenu.naturalSize, start: start, above: C.Models.above)
        }
        if let permissionMenu {
            let width = min(C.Permissions.width, most), end = composer.convert(composer.permissionPill.frame, to: self).maxX
            let size = CGSize(width: width, height: permissionMenu.height(forWidth: width))
            place(permissionMenu, size: size, start: end - width, above: C.Permissions.above)
        }
        if let contextCard {
            // At the right end of the field.
            let width = min(C.ContextCard.width, most), size = CGSize(width: width, height: contextCard.height(forWidth: width))
            place(contextCard, size: size, start: field.maxX - width, above: C.ContextCard.above)
        }
    }
}

/// Under a menu, over all the rest of the chat. A click on it closes the menu and does nothing else.
final class ChatMenuCover: NSView {
    var onClick: (() -> Void)?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func scrollWheel(with event: NSEvent) {}
}
