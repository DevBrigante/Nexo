import AppKit

/// The conversation. However long it is, there are only views for the rows that show and for the ones right beside them.
final class ChatListView: NSView {
    var onAction: ((ChatScreenAction) -> Void)?
    /// A menu or a list is over it, and nothing under it can be said to be seen.
    var isObscured = false { didSet { if isObscured != oldValue { tellVisible() } } }
    /// There is more before the first row, and it is asked for before the person gets there.
    var hasOlder = false
    let scrollView = NSScrollView()
    private let content: ChatListContent
    private var context: ChatContext
    private var list = ChatListLayout()
    private var rows: [ChatRow] = []
    private var made: [String: (item: ChatItem, rows: [ChatRow])] = [:]
    private(set) var views: [ChatRow.ID: ChatRowView] = [:]
    private var follower = EndFollower()
    private var lastPlace = EndFollower.Place(offset: 0, height: 0, content: 0)
    private var isPlacing = false
    private var isScrolling = false
    private let editButton: ActionButton
    private var editable: ChatRow.ID?
    /// The message that has the keyboard.
    private var focused: ChatRow.ID?

    init(_ context: ChatContext) {
        self.context = context
        content = ChatListContent()
        editButton = ActionButton(ChatTexts.editFromHere, icon: .pencil, style: .canvas, theme: context.theme)
        super.init(frame: .zero)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        // A bounce would fight with the row that is kept in its place.
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = content
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)
        content.addSubview(editButton)
        editButton.isHidden = true
        editButton.onClick = { [weak self] in
            guard let self, let editable else { return }
            onAction?(.editFrom(item: editable.item))
        }
        content.onPointer = { [weak self] _ in self?.showEdit() }
        content.setAccessibilityElement(true)
        content.setAccessibilityRole(.list)
        content.setAccessibilityLabel("Conversa")
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        center.addObserver(self, selector: #selector(scrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        center.addObserver(self, selector: #selector(scrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // MARK: Showing

    func show(_ items: [ChatItem], _ context: ChatContext) {
        let isNewLook = context.theme != self.context.theme || context.layout != self.context.layout
        self.context = context
        if isNewLook { list.forgetHeights() }
        var made: [String: (item: ChatItem, rows: [ChatRow])] = [:]
        var rows: [ChatRow] = [], same: Set<ChatRow.ID> = []
        let old = Dictionary(self.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Two with the same name would be one view in two places.
        for item in items where made[item.id] == nil {
            let known = self.made[item.id]
            let parts = known?.item == item ? known?.rows ?? [] : ChatRows.make(item)
            made[item.id] = (item, parts)
            rows += parts
        }
        for row in rows where old[row.id] == row { same.insert(row.id) }
        self.made = made
        self.rows = rows
        // Where the person is reading stays where it is.
        let anchor = follower.isFollowing ? nil : list.anchor(at: offset)
        let heights = Dictionary(list.rows.map { ($0.id, $0.height) }, uniquingKeysWith: { first, _ in first })
        if list.top != context.layout.top { list = ChatListLayout(top: context.layout.top, bottom: Metrics.Chat.endMargin) }
        list.bottom = canEditLast ? Metrics.Chat.editRoom : Metrics.Chat.endMargin
        list.setRows(rows.enumerated().map { index, row in
            let gap = index == 0 ? 0 : row.isContinuation ? 0 : context.layout.gap
            let known = same.contains(row.id) ? heights[row.id] : nil
            return .init(id: row.id, gap: gap, height: known ?? guess(row))
        }, keeping: isNewLook ? [] : same)
        for (id, view) in views {
            guard let row = list.index(of: id).map({ rows[$0] }), view.canShow(row.content) else {
                remove(id)
                continue
            }
            view.show(row, context)
        }
        editButton.apply(context.theme)
        place(keeping: anchor)
        showEdit()
    }

    private var canEditLast: Bool {
        guard context.isIdle, case .item(.person(let message))? = rows.last?.content else { return false }
        return message.canGoBack
    }

    /// Close to the height of a text, for the scroller to say something true before it is measured.
    private func guess(_ row: ChatRow) -> CGFloat {
        switch row.content {
        case .text(let text), .thinking(let text):
            let lines = text.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
            let letters = CGFloat(text.utf8.count) / Metrics.Chat.lettersPerLine
            return max(CGFloat(lines), letters.rounded(.up)) * context.layout.textPitch
        default: return Metrics.Chat.rowGuess
        }
    }

    private func remove(_ id: ChatRow.ID) {
        views.removeValue(forKey: id)?.removeFromSuperview()
        // A view that is taken out is not told that it lost the keyboard.
        if focused == id { focused = nil }
        if editable == id { hideEdit() }
    }

    // MARK: Places

    private var offset: CGFloat { scrollView.contentView.bounds.minY }
    private var column: (x: CGFloat, width: CGFloat) {
        let most = Metrics.Chat.column - Metrics.Chat.columnInset * 2
        let width = max(1, min(most, bounds.width - context.layout.side * 2))
        return (((bounds.width - width) / 2).rounded(), width)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let isWider = scrollView.frame.width != bounds.width
        let anchor = follower.isFollowing ? nil : list.anchor(at: offset)
        isPlacing = true
        scrollView.frame = bounds
        isPlacing = false
        if isWider { list.forgetHeights() }
        place(keeping: anchor)
    }

    /// Makes and measures the rows that show, and puts the ones that are read in the same place as before.
    private func place(keeping anchor: ChatListLayout.Anchor?) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        isPlacing = true
        let height = bounds.height, column = column
        var top = offset
        // What is measured changes what shows. It settles soon, for each row is measured once.
        for _ in 0..<Self.passes {
            top = wanted(anchor, height: height, now: top)
            let range = list.rows(from: top - Metrics.Chat.overscan, to: top + height + Metrics.Chat.overscan)
            let new = range.filter { !list.rows[$0].isMeasured }
            for index in range where views[rows[index].id] == nil { make(index) }
            if new.isEmpty { break }
            list.measure(new.map { ($0, measured($0, width: column.width)) })
        }
        top = wanted(anchor, height: height, now: top)
        content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(list.height, height))
        if top != offset {
            scrollView.contentView.setBoundsOrigin(CGPoint(x: 0, y: top))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        let shown = list.rows(from: top - Metrics.Chat.overscan, to: top + height + Metrics.Chat.overscan)
        let ids = Set(shown.map { rows[$0].id })
        for (id, view) in views {
            // The keyboard is in it, and would be lost.
            guard ids.contains(id) || view.hasKeyboard else {
                remove(id)
                continue
            }
            guard let index = list.index(of: id) else { continue }
            let place = list.frame(index)
            view.frame = CGRect(x: column.x, y: place.lowerBound, width: column.width, height: place.upperBound - place.lowerBound)
        }
        content.order = shown.map { rows[$0].id }.compactMap { views[$0] }
        lastPlace = .init(offset: top, height: height, content: content.frame.height)
        isPlacing = false
        placeEdit()
        tellVisible()
        if hasOlder, top < Metrics.Chat.overscan { onAction?(.loadOlder) }
    }

    private static let passes = 12

    private func wanted(_ anchor: ChatListLayout.Anchor?, height: CGFloat, now: CGFloat) -> CGFloat {
        let end = max(0, list.height - height)
        if follower.isFollowing { return end }
        return min(max(0, anchor.flatMap(list.offset) ?? now), end)
    }

    private func make(_ index: Int) {
        let row = rows[index], view = ChatRowView.make(row.content, context)
        view.onAction = { [weak self] in self?.onAction?($0) }
        view.show(row, context)
        if let request = view as? ChatQuestionRow {
            request.onResize = { [weak self] in self?.resized(row.id) }
            request.onReveal = { [weak self] in self?.reveal($0, of: row.id) }
        }
        if let person = view as? ChatPersonRow {
            person.onFocusChange = { [weak self] hasFocus in
                guard let self else { return }
                if hasFocus { focused = row.id } else if focused == row.id { focused = nil }
                showEdit()
            }
        }
        views[row.id] = view
        content.addSubview(view, positioned: .below, relativeTo: editButton)
    }

    private func measured(_ index: Int, width: CGFloat) -> CGFloat {
        views[rows[index].id]?.height(forWidth: width).rounded(.up) ?? list.rows[index].height
    }

    /// It grew without another state. What is above it does not move, and the list no longer runs to its end.
    private func resized(_ id: ChatRow.ID) {
        guard let index = list.index(of: id) else { return }
        let anchor = list.anchor(at: offset)
        list.measure([(index, measured(index, width: column.width))])
        stopFollowing()
        place(keeping: anchor)
    }

    private func stopFollowing() {
        // A step back that nothing else explains.
        _ = follower.moved(
            from: .init(offset: 1, height: 0, content: .greatestFiniteMagnitude),
            to: .init(offset: 0, height: 0, content: .greatestFiniteMagnitude), isScrolling: true
        )
    }

    // MARK: Scrolling

    @objc private func scrollStarted() { isScrolling = true }
    @objc private func scrollEnded() { isScrolling = false }

    @objc private func scrolled() {
        guard !isPlacing else { return }
        let new = EndFollower.Place(offset: offset, height: scrollView.contentView.bounds.height, content: content.frame.height)
        _ = follower.moved(from: lastPlace, to: new, isScrolling: isScrolling)
        lastPlace = new
        place(keeping: list.anchor(at: offset))
    }

    func scrollToEnd() {
        follower = EndFollower()
        place(keeping: nil)
    }

    /// `area` is in the points of the row. One that does not fit shows its start.
    func reveal(_ area: CGRect, of id: ChatRow.ID) {
        guard let index = list.index(of: id), bounds.height > 0 else { return }
        let margin = Metrics.Chat.Request.scrollMargin, start = list.frame(index).lowerBound + area.minY - margin
        let end = start + area.height + margin * 2
        guard start < offset || end > offset + bounds.height else { return }
        let top = start < offset || end - start > bounds.height ? start : end - bounds.height
        stopFollowing()
        list.anchor(at: max(0, top)).map { place(keeping: $0) }
        // What comes next still shows by itself.
        if lastPlace.isAtEnd { follower = EndFollower() }
    }

    /// Shows all of what is about to get the keyboard.
    func reveal(_ view: NSView) {
        guard let row = views.first(where: { view.isDescendant(of: $0.value) }) else { return }
        // Of a question, all of it: nobody answers what they do not see.
        reveal(row.value is ChatQuestionRow ? row.value.bounds : row.value.convert(view.bounds, from: view), of: row.key)
    }

    func scrollByPage(_ direction: CGFloat) {
        let top = offset + direction * (bounds.height - Metrics.Chat.rowGuess)
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: min(max(0, top), max(0, content.frame.height - bounds.height))))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func tellVisible() {
        let area = scrollView.contentView.bounds
        for view in views.values { view.visibleChanged(view.convert(area, from: content), isObscured: isObscured) }
    }

    // MARK: Going back to a message

    /// The first question that waits is where Tab goes from the field.
    var stops: [NSView] {
        let mounted = content.order, open = mounted.filter { ($0 as? ChatQuestionRow)?.isOpen == true }
        let rest = mounted.filter { ($0 as? ChatQuestionRow)?.isOpen != true }
        return (open + rest).flatMap(\.stops)
    }

    /// Makes the first question that waits, wherever it is, for the keyboard to reach it.
    func showFirstRequest() {
        guard let index = rows.firstIndex(where: { row in
            if case .item(.request(let request)) = row.content { request.state == .waiting } else { false }
        }) else { return }
        let id = rows[index].id
        if let view = views[id] { return reveal(view.bounds, of: id) }
        let place = list.frame(index)
        reveal(CGRect(x: 0, y: 0, width: column.width, height: place.upperBound - place.lowerBound), of: id)
        // Now it is measured.
        if let view = views[id] { reveal(view.bounds, of: id) }
    }

    /// Below the message under the pointer, or the one with the keyboard.
    private func showEdit() {
        let people = views.filter { ($0.value as? ChatPersonRow)?.canEdit == true }
        let isOnButton = !editButton.isHidden && (editButton.isHovered || content.pointer.map(editButton.frame.contains) == true)
        if isOnButton, let editable, people[editable] != nil { return }
        let hovered = people.first { person in content.pointer.map(person.value.frame.contains) == true }?.key
        guard let found = focused.flatMap({ people[$0] == nil ? nil : $0 }) ?? hovered else { return hideEdit() }
        editable = found
        editButton.isHidden = false
        placeEdit()
    }

    private func hideEdit() {
        editable = nil
        editButton.isHidden = true
    }

    private func placeEdit() {
        guard let editable, let row = views[editable] as? ChatPersonRow else { return hideEdit() }
        let message = row.convert(row.bubbleFrame, to: content)
        editButton.frame = CGRect(
            x: message.maxX - editButton.smallWidth, y: message.maxY - Metrics.Chat.Bubble.editOverlap, width: editButton.smallWidth,
            height: Metrics.Button.smallHeight
        )
    }
}

private extension NSView {
    var hasKeyboard: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }
}

/// What scrolls. VoiceOver reads the rows in their order, and not in the one in which they were made.
final class ChatListContent: NSView {
    var order: [ChatRowView] = [] { didSet { if order != oldValue { setAccessibilityChildrenInNavigationOrder(order) } } }
    var onPointer: ((CGPoint?) -> Void)?
    private(set) var pointer: CGPoint?

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self
        ))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { moved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { moved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { moved(to: nil) }

    private func moved(to point: CGPoint?) {
        pointer = point
        onPointer?(point)
    }
}
