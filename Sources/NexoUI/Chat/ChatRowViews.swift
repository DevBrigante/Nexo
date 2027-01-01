import AppKit
import NexoProtocol

/// One row of the conversation. The list gives it a width, asks for its height and puts it in its place.
class ChatRowView: NSView {
    var onAction: ((ChatScreenAction) -> Void)?
    /// What can be reached with Tab, in order.
    var stops: [NSView] { [] }
    private(set) var context: ChatContext
    /// The item that it is of.
    fileprivate(set) var item = ""

    init(_ context: ChatContext) {
        self.context = context
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    final func show(_ row: ChatRow, _ context: ChatContext) {
        self.context = context
        item = row.id.item
        show(row.content)
        needsLayout = true
    }

    /// Whether this one can show it, or another kind of row is needed.
    func canShow(_ content: ChatRow.Content) -> Bool { false }
    func show(_ content: ChatRow.Content) {}
    func height(forWidth width: CGFloat) -> CGFloat { 0 }
    /// What shows of this row, in its own points, and whether nothing is over the conversation.
    func visibleChanged(_ visible: CGRect, isObscured: Bool) {}

    override var isFlipped: Bool { true }

    static func make(_ content: ChatRow.Content, _ context: ChatContext) -> ChatRowView {
        switch content {
        case .text, .thinking: ChatTextRow(context)
        case .code: ChatCodeRow(context)
        case .item(.person): ChatPersonRow(context)
        case .item(.compaction(.done)): ChatCompactionRow(context)
        case .item(.activity), .item(.stop), .item(.compaction): ChatLineRow(context)
        case .item(.change): ChatChangeRow(context)
        case .item(.request): ChatQuestionRow(context)
        case .item(.notice): ChatNoticeRow(context)
        // `ChatRows` makes other rows of these.
        case .item(.agent), .item(.thinking): ChatTextRow(context)
        }
    }
}

/// What the agent wrote, or thinks.
final class ChatTextRow: ChatRowView {
    private let piece: ChatTextPiece
    private var isThinking = false

    override init(_ context: ChatContext) {
        piece = ChatTextPiece(clipboard: context.clipboard)
        super.init(context)
        for view in [mark, piece] { addSubview(view) }
    }

    private lazy var mark: FaceView = FaceView { [unowned self] in
        context.tokens.dialogBorder.ns.setFill()
        mark.bounds.fill()
    }

    override func canShow(_ content: ChatRow.Content) -> Bool {
        switch content {
        case .text, .thinking: true
        default: false
        }
    }

    override func show(_ content: ChatRow.Content) {
        let tokens = context.tokens, layout = context.layout
        switch content {
        case .text(let text):
            isThinking = false
            piece.text = ChatStyle.text(text, font: Fonts.chatText(layout), color: tokens.text.ns, pitch: layout.textPitch)
        case .thinking(let text):
            isThinking = true
            piece.text = ChatStyle.text(
                text, font: Fonts.chatThinking, color: tokens.secondary.ns, pitch: Metrics.Chat.Activity.thinkingPitch
            )
        default: break
        }
        piece.view.setAccessibilityLabel(isThinking ? "O que o agente pensa" : "Resposta")
        piece.view.selectedTextAttributes = [.backgroundColor: tokens.terminalSelection.ns]
        mark.isHidden = !isThinking
        mark.needsDisplay = true
    }

    private var textX: CGFloat { isThinking ? Metrics.Chat.Activity.thinkingText : 0 }

    override func height(forWidth width: CGFloat) -> CGFloat { piece.height(forWidth: width - textX) }

    override func layout() {
        super.layout()
        typealias A = Metrics.Chat.Activity
        mark.frame = CGRect(x: A.thinkingX, y: 0, width: A.thinkingLine, height: bounds.height)
        piece.frame = CGRect(x: textX, y: 0, width: bounds.width - textX, height: bounds.height)
    }
}

/// Code that the agent wrote. Its lines break where they have to, and nothing of it is out of sight.
final class ChatCodeRow: ChatRowView {
    private let face: SurfaceView
    private let title: TextLabel
    private let copyButton: ChatIconButton
    private let piece: ChatTextPiece
    private let more: TextLabel
    private var code: ChatCode?

    override init(_ context: ChatContext) {
        face = SurfaceView(.field, radius: Metrics.Chat.Code.radius, theme: context.theme)
        title = TextLabel(font: Fonts.chatCodeTitle, color: context.tokens.secondary.ns)
        copyButton = ChatIconButton(.copy, size: Metrics.Chat.Code.buttonIcon, label: "Copiar código", theme: context.theme)
        piece = ChatTextPiece(clipboard: context.clipboard)
        more = TextLabel(font: Fonts.caption, color: context.tokens.secondary.ns)
        super.init(context)
        for view in [face, title, piece, more, copyButton] { addSubview(view) }
        copyButton.onClick = { [weak self] in
            guard let self, let code else { return }
            self.context.clipboard.text = code.text
        }
    }

    override var stops: [NSView] { [copyButton] }

    override func canShow(_ content: ChatRow.Content) -> Bool { if case .code = content { true } else { false } }

    override func show(_ content: ChatRow.Content) {
        guard case .code(let code) = content else { return }
        self.code = code
        let tokens = context.tokens
        face.theme = context.theme
        copyButton.apply(context.theme)
        title.color = tokens.secondary.ns
        title.text = code.language
        title.isHidden = code.language.isEmpty
        more.color = tokens.secondary.ns
        more.text = code.hiddenLines == 0
            ? "" : "\(ChatTexts.count(code.hiddenLines, "linha não aparece", "linhas não aparecem")) aqui. Copie para ver tudo."
        more.isHidden = code.hiddenLines == 0
        piece.text = ChatStyle.text(
            code.shown, font: Fonts.chatCode, color: tokens.text.ns, pitch: Metrics.Chat.Code.pitch, byLetter: true
        )
        piece.view.selectedTextAttributes = [.backgroundColor: tokens.terminalSelection.ns]
        piece.view.setAccessibilityLabel(code.language.isEmpty ? "Código" : "Código, \(code.language)")
    }

    private func textHeight(_ width: CGFloat) -> CGFloat { piece.height(forWidth: width - Metrics.Chat.Code.paddingX * 2) }
    private var moreHeight: CGFloat { more.isHidden ? 0 : Metrics.Chat.Code.moreGap + more.lineHeight }

    override func height(forWidth width: CGFloat) -> CGFloat {
        typealias C = Metrics.Chat.Code
        return C.paddingY * 2 + C.header + textHeight(width) + moreHeight
    }

    override func layout() {
        super.layout()
        typealias C = Metrics.Chat.Code
        face.frame = bounds
        let width = bounds.width - C.paddingX * 2, middle = C.paddingY + C.header / 2 - C.paddingY / 2
        title.place(x: C.paddingX, midY: middle, width: max(0, width - C.button))
        copyButton.frame = CGRect(
            x: bounds.width - C.paddingX - C.button + (C.button - C.buttonIcon) / 2, y: middle - C.button / 2, width: C.button,
            height: C.button
        )
        piece.frame = CGRect(x: C.paddingX, y: C.paddingY + C.header, width: width, height: textHeight(bounds.width))
        more.frame = CGRect(x: C.paddingX, y: piece.frame.maxY + C.moreGap, width: width, height: more.lineHeight)
    }
}

/// A file that the agent changed.
final class ChatChangeRow: ChatRowView {
    private let face: SurfaceView
    private let icon: ChatIconView
    private let name: TextLabel
    private let added: TextLabel
    private let removed: TextLabel

    override init(_ context: ChatContext) {
        let tokens = context.tokens
        face = SurfaceView(.key, radius: Metrics.Chat.Change.radius, theme: context.theme)
        icon = ChatIconView(.file, color: tokens.blue.ns)
        name = TextLabel(font: Fonts.chatChange, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        added = TextLabel(font: Fonts.chatCount, color: tokens.success.ns)
        removed = TextLabel(font: Fonts.chatCount, color: tokens.error.ns)
        super.init(context)
        for view in [face, icon, name, added, removed] {
            addSubview(view)
            view.setAccessibilityElement(false)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    override func canShow(_ content: ChatRow.Content) -> Bool { if case .item(.change) = content { true } else { false } }

    override func show(_ content: ChatRow.Content) {
        guard case .item(.change(let change)) = content else { return }
        let tokens = context.tokens
        face.theme = context.theme
        icon.color = tokens.blue.ns
        name.color = tokens.text.ns
        added.color = tokens.success.ns
        removed.color = tokens.error.ns
        name.text = ChatPlainText.line(change.name)
        added.text = change.added.map { "+\($0)" } ?? ""
        removed.text = change.removed.map { "−\($0)" } ?? ""
        toolTip = ChatPlainText.line(change.path)
        setAccessibilityValue(ChatTexts.change(change))
    }

    override func height(forWidth width: CGFloat) -> CGFloat { Metrics.Chat.Change.height }

    override func layout() {
        super.layout()
        typealias C = Metrics.Chat.Change
        let counts = [added, removed].filter { !$0.text.isEmpty }
        let after = counts.reduce(0) { $0 + C.gap + $1.naturalWidth }
        let start = C.paddingX + C.icon + C.gap, room = max(0, bounds.width - start - after - C.paddingX)
        icon.frame = CGRect(x: C.paddingX, y: bounds.midY - C.icon / 2, width: C.icon, height: C.icon)
        name.place(x: start, midY: bounds.midY, width: min(name.naturalWidth, room))
        var x = name.frame.maxX
        for count in counts {
            count.place(x: x + C.gap, midY: bounds.midY, width: count.naturalWidth)
            x = count.frame.maxX
        }
        for count in [added, removed] { count.isHidden = count.text.isEmpty }
        face.frame = CGRect(x: 0, y: 0, width: x + C.paddingX, height: bounds.height)
    }
}

/// A line with an icon: something that the agent did, how an answer was stopped, or a compaction that is not over.
final class ChatLineRow: ChatRowView {
    private let icon: ChatIconView
    private let spinner: ChatSpinner
    private let piece: ChatTextPiece
    private let time: TextLabel
    private var button: ActionButton?
    private var isGoing = false

    override init(_ context: ChatContext) {
        let tokens = context.tokens
        icon = ChatIconView(.lines, color: tokens.secondary.ns)
        spinner = ChatSpinner(color: tokens.progress.ns)
        piece = ChatTextPiece(clipboard: context.clipboard)
        time = TextLabel(font: Fonts.chatActivity, color: tokens.secondary.ns)
        super.init(context)
        for view in [icon, spinner, piece, time] { addSubview(view) }
    }

    override var stops: [NSView] { [button].compactMap(\.self) }

    override func canShow(_ content: ChatRow.Content) -> Bool {
        switch content {
        case .item(.compaction(.done)): false
        case .item(.activity), .item(.stop), .item(.compaction): true
        default: false
        }
    }

    override func show(_ content: ChatRow.Content) {
        switch content {
        case .item(.activity(let line)): show(line)
        case .item(.stop(let stop)): show(stop)
        case .item(.compaction(let line)): show(line)
        default: break
        }
    }

    private func show(_ line: ChatCompactionLine) {
        let isBroken = line == .unconfirmed || line == .failed(canRetry: true) || line == .failed(canRetry: false)
        show(
            [.init(text: line.text)], icon: isBroken ? .warning : .compact, isWarning: isBroken, isGoing: line == .running, time: ""
        )
        setButton(line == .failed(canRetry: true) ? ChatTexts.retry : nil, icon: nil) { [weak self] in
            guard let self else { return }
            onAction?(.retry(item: item))
        }
    }

    private func show(_ line: ChatActivityLine) {
        let kind: ChatIcon = switch line.kind {
        case .command: .terminal
        case .read: .lines
        case .search: .find
        case .edit: .pencil
        case .tool: .tool
        case .message: .right
        case .chat: .chat
        case .subagent: .subagent
        }
        let isBroken = line.state == .failed || line.state == .unknown
        show(
            ChatTexts.activity(line), icon: isBroken ? .warning : kind, isWarning: isBroken, isGoing: line.state == .running,
            time: line.seconds.map(ChatTexts.duration) ?? ""
        )
        setButton(line.canRetry ? ChatTexts.retry : nil, icon: nil) { [weak self] in
            guard let self else { return }
            onAction?(.retry(item: item))
        }
    }

    private func show(_ stop: ChatStop) {
        func line(_ text: String, icon: ChatIcon, isWarning: Bool = false, isGoing: Bool = false) {
            show([.init(text: text)], icon: icon, isWarning: isWarning, isGoing: isGoing, time: "")
        }
        switch stop {
        case .stopped(let message):
            line(ChatTexts.stopped, icon: .stop)
            let canEdit = message != nil && context.isIdle
            setButton(canEdit ? ChatTexts.editFromHere : nil, icon: .pencil) { [weak self] in
                if let message { self?.onAction?(.editFrom(item: message)) }
            }
        case .goingBack:
            line(ChatTexts.goingBack, icon: .retry, isGoing: true)
            setButton(nil, icon: nil) {}
        case .unconfirmed, .didNotGoBack:
            line(stop == .unconfirmed ? ChatTexts.stopUnconfirmed : ChatTexts.didNotGoBack, icon: .warning, isWarning: true)
            setButton(ChatTexts.retry, icon: nil) { [weak self] in
                guard let self else { return }
                onAction?(.retry(item: item))
            }
        }
    }

    private func show(_ parts: [ChatTexts.Part], icon: ChatIcon, isWarning: Bool, isGoing: Bool, time: String) {
        let tokens = context.tokens, pitch = Metrics.Chat.Activity.pitch
        let text = NSMutableAttributedString()
        for part in parts {
            text.append(ChatStyle.text(
                part.text, font: part.isStrong ? Fonts.chatActivityStrong : Fonts.chatActivity,
                color: (part.isStrong ? tokens.text : tokens.secondary).ns, pitch: pitch
            ))
        }
        piece.text = text
        piece.view.selectedTextAttributes = [.backgroundColor: tokens.terminalSelection.ns]
        self.isGoing = isGoing
        self.icon.icon = icon
        self.icon.color = (isWarning ? tokens.warning : tokens.secondary).ns
        self.icon.isHidden = isGoing
        spinner.isHidden = !isGoing
        spinner.color = tokens.progress.ns
        self.time.text = time
        self.time.color = tokens.secondary.ns
        self.time.isHidden = time.isEmpty
    }

    /// The one that is there stays while it says the same, and with it the keyboard.
    private func setButton(_ title: String?, icon: DeskIcon?, onClick: @escaping () -> Void) {
        if button?.label.text != title {
            button?.removeFromSuperview()
            button = title.map { ActionButton($0, icon: icon, style: .notice, theme: context.theme) }
            button?.takesKeyboard = true
            if let button { addSubview(button) }
        }
        button?.apply(context.theme)
        button?.onClick = onClick
    }

    /// Of the text, and whether the button goes below it.
    private func measure(_ width: CGFloat) -> (text: CGFloat, isBelow: Bool) {
        typealias A = Metrics.Chat.Activity
        let start = A.icon + A.gap
        var room = width - start
        if !time.isHidden { room -= A.gap + time.naturalWidth }
        guard let button else { return (room, false) }
        let beside = room - A.buttonGap - button.smallWidth
        // Beside a text of one line, or below one that needs all the room.
        return piece.lineCount(forWidth: beside) > 1 ? (room, true) : (beside, false)
    }

    override func height(forWidth width: CGFloat) -> CGFloat {
        typealias A = Metrics.Chat.Activity
        let place = measure(width), text = max(A.height, piece.height(forWidth: place.text))
        guard button != nil else { return text }
        return place.isBelow ? text + A.gap + Metrics.Button.smallHeight : max(text, Metrics.Button.smallHeight)
    }

    override func layout() {
        super.layout()
        typealias A = Metrics.Chat.Activity
        let place = measure(bounds.width), height = piece.height(forWidth: place.text)
        let row = button != nil && !place.isBelow ? max(Metrics.Button.smallHeight, A.height) : A.height
        // The icon is beside the first line.
        let middle = height > A.pitch ? A.pitch / 2 : row / 2, start = A.icon + A.gap
        icon.frame = CGRect(x: 0, y: middle - A.icon / 2, width: A.icon, height: A.icon)
        spinner.frame = icon.frame
        piece.frame = CGRect(x: start, y: max(0, middle - A.pitch / 2), width: place.text, height: height)
        if !time.isHidden { time.place(x: bounds.width - time.naturalWidth, midY: middle, width: time.naturalWidth) }
        guard let button else { return }
        let end = start + piece.usedWidth(forWidth: place.text)
        button.frame = CGRect(
            x: place.isBelow ? start : end + A.buttonGap, y: place.isBelow ? piece.frame.maxY + A.gap : middle - Metrics.Button.smallHeight / 2,
            width: button.smallWidth, height: Metrics.Button.smallHeight
        )
    }
}

/// Something that the person has to know, with what can be done about it.
final class ChatNoticeRow: ChatRowView {
    private let face: SurfaceView
    private let icon: ChatIconView
    private let title: TextLabel
    private let detail: TextLabel
    private var buttons: [ActionButton] = []
    private var shown: [ChatNotice.Button] = []

    override init(_ context: ChatContext) {
        typealias N = Metrics.Chat.Notice
        face = SurfaceView(.status(.warning), radius: N.radius, theme: context.theme)
        icon = ChatIconView(.warning, color: context.tokens.warning.ns)
        title = TextLabel(font: Fonts.strongControl, color: context.tokens.warning.ns, lines: 3)
        detail = TextLabel(font: Fonts.secondaryText, color: context.tokens.text.ns, lines: 6)
        super.init(context)
        for label in [title, detail] { label.linePitch = N.linePitch }
        for view in [face, icon, title, detail] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Aviso")
    }

    override var stops: [NSView] { buttons }

    override func canShow(_ content: ChatRow.Content) -> Bool { if case .item(.notice) = content { true } else { false } }

    override func show(_ content: ChatRow.Content) {
        guard case .item(.notice(let notice)) = content else { return }
        let (status, icon): (Surface.Status, ChatIcon) = switch notice.kind {
        case .limit: (.warning, .clock)
        case .failure: (.failed, .warning)
        case .offline: (.stopped, .globe)
        case .unknown: (.warning, .warning)
        }
        let color = Surface.textColor(on: .status(status), context.theme).ns
        face.kind = .status(status)
        face.theme = context.theme
        self.icon.icon = icon
        self.icon.color = color
        title.color = color
        title.text = ChatPlainText.line(notice.title)
        detail.color = context.tokens.text.ns(Metrics.Chat.Notice.detailOpacity)
        detail.text = ChatPlainText.line(notice.detail, limit: 400)
        detail.isHidden = detail.text.isEmpty
        if notice.buttons != shown {
            shown = notice.buttons
            buttons.forEach { $0.removeFromSuperview() }
            buttons = shown.map { button in
                let view = ActionButton(ChatPlainText.line(button.title, limit: 40), style: .notice, theme: context.theme)
                view.takesKeyboard = true
                view.onClick = { [weak self] in
                    guard let self else { return }
                    onAction?(button.id == ChatNotice.Button.retry ? .retry(item: item) : .notice(item: item, button: button.id))
                }
                addSubview(view)
                return view
            }
        }
        buttons.forEach { $0.apply(context.theme) }
    }

    private struct Places {
        var text: CGFloat, title: CGFloat, detail: CGFloat
        var isBelow: Bool
    }

    private func measure(_ width: CGFloat) -> Places {
        typealias N = Metrics.Chat.Notice
        let all = max(0, width - N.leading - N.icon - N.gap - N.trailing)
        let taken = buttons.isEmpty ? 0 : N.gap + NexoUI.width(of: buttons, gap: N.buttonGap)
        // Beside the buttons while each text still fits in one line there.
        let isBelow = taken > 0 && max(title.naturalWidth, detail.isHidden ? 0 : detail.naturalWidth) > all - taken
        let text = isBelow ? all : all - taken
        return Places(
            text: text, title: title.height(forWidth: text),
            detail: detail.isHidden ? 0 : N.lineGap + detail.height(forWidth: text), isBelow: isBelow
        )
    }

    override func height(forWidth width: CGFloat) -> CGFloat {
        typealias N = Metrics.Chat.Notice
        let places = measure(width), text = places.title + places.detail, button = Metrics.Button.smallHeight
        let row = max(N.icon, text, buttons.isEmpty || places.isBelow ? 0 : button)
        return N.paddingY * 2 + row + (places.isBelow ? N.rowGap + button : 0)
    }

    override func layout() {
        super.layout()
        typealias N = Metrics.Chat.Notice
        face.frame = bounds
        let places = measure(bounds.width), button = Metrics.Button.smallHeight
        let row = bounds.height - N.paddingY * 2 - (places.isBelow ? N.rowGap + button : 0), middle = N.paddingY + row / 2
        icon.frame = CGRect(x: N.leading, y: middle - N.icon / 2, width: N.icon, height: N.icon)
        let start = N.leading + N.icon + N.gap, top = middle - (places.title + places.detail) / 2
        title.frame = CGRect(x: start, y: top, width: places.text, height: places.title)
        detail.frame = CGRect(
            x: start, y: title.frame.maxY + N.lineGap, width: places.text, height: max(0, places.detail - N.lineGap)
        )
        _ = placeAtEnd(
            buttons, right: bounds.width - N.trailing, midY: places.isBelow ? bounds.height - N.paddingY - button / 2 : middle,
            gap: N.buttonGap
        )
    }
}
