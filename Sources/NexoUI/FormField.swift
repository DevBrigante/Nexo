import AppKit
import NexoCanvas

/// One line of text to write. What surrounds it is in `FormField`.
final class InputField: NSTextField {
    var onFocus: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { onFocus?(true) }
        return took
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocus?(false)
    }
}

/// The box of a text field, with a button at the end when there is another way to fill it.
final class FormField: NSView, NSTextFieldDelegate {
    let field = InputField()
    let button: IconButton?
    var onChange: ((String) -> Void)?
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTab: ((Int) -> Void)?
    /// It took the keyboard, or lost it.
    var onFocusChange: (() -> Void)?
    var isWrong = false {
        didSet { showWrong() }
    }
    private let placeholder: String
    private let font: NSFont
    private var tokens: Tokens
    private let focusOutline: LayeredFocusOutline
    private let face: SurfaceView

    init(label: String, placeholder: String = "", font: NSFont = Fonts.fieldText, button: IconButton? = nil, theme: Theme) {
        self.font = font
        self.placeholder = placeholder
        self.button = button
        tokens = .of(theme)
        focusOutline = LayeredFocusOutline(color: tokens.accent.ns)
        face = SurfaceView(.field, theme: theme)
        super.init(frame: .zero)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = font
        field.delegate = self
        field.setAccessibilityLabel(label)
        field.onFocus = { [weak self] in
            self?.focusOutline.isHidden = !$0
            self?.onFocusChange?()
        }
        focusOutline.isHidden = true
        focusOutline.install(in: self, around: face)
        for view in [field] as [NSView] + [button].compactMap(\.self) { addSubview(view) }
        showColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// What is being typed stays as it is.
    var text: String {
        get { field.stringValue }
        set {
            let editor = field.currentEditor() as? NSTextView
            if field.stringValue != newValue, editor?.hasMarkedText() != true { field.stringValue = newValue }
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        button?.apply(theme)
        face.theme = theme
        showWrong()
        showColors()
    }

    private func showWrong() { face.warningRing = isWrong ? tokens.error : nil }

    /// What is in it can still be read, and nothing else.
    var isLocked = false {
        didSet {
            guard isLocked != oldValue else { return }
            field.isEditable = !isLocked
            field.isSelectable = !isLocked
            showColors()
        }
    }

    private func showColors() {
        field.textColor = (isLocked ? tokens.secondary : tokens.text).ns
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder, attributes: [.font: font, .foregroundColor: tokens.secondary.ns]
        )
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias F = Metrics.WorktreeForm
        focusOutline.surround(bounds)
        face.frame = bounds
        let x = F.fieldInset - F.fieldPadding, height = field.intrinsicContentSize.height
        let end = button == nil ? bounds.width - x : bounds.width - F.iconInset - F.fieldInset
        field.frame = CGRect(x: x, y: ((bounds.height - height) / 2).rounded(.down), width: max(0, end - x), height: height)
        // As large as fits, around the icon.
        let icon = CGPoint(x: bounds.width - F.iconInset + F.icon / 2, y: F.iconY + F.icon / 2), reach = bounds.height - icon.y
        button?.frame = CGRect(x: icon.x - reach, y: icon.y - reach, width: reach * 2, height: reach * 2)
    }

    /// A click anywhere in the box is for the text.
    override func mouseDown(with event: NSEvent) { if !isLocked { window?.makeFirstResponder(field) } }

    // MARK: Keyboard

    func controlTextDidChange(_ notification: Notification) { onChange?(field.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): onConfirm?()
        case #selector(NSResponder.cancelOperation(_:)): onCancel?()
        case #selector(NSResponder.insertTab(_:)): onTab?(1)
        case #selector(NSResponder.insertBacktab(_:)): onTab?(-1)
        // The button does not take the keyboard, and this is what it does.
        case #selector(NSResponder.moveDown(_:)) where button != nil: button?.onClick?()
        default: return false
        }
        return true
    }

    /// The shortcuts of a text. Returns whether this was one of them.
    func edit(_ event: NSEvent, clipboard: any Clipboard) -> Bool {
        guard let editor = field.currentEditor() as? NSTextView, window?.firstResponder === editor,
              editor.edit(event, clipboard: clipboard) else { return false }
        // The field does not tell of what is undone.
        onChange?(editor.string)
        return true
    }
}

/// A field whose value comes from a list.
final class ChoiceField: Clickable {
    let value: TextLabel
    var isWrong = false {
        didSet { showWrong() }
    }
    private var tokens: Tokens
    private let focusOutline: LayeredFocusOutline
    private let face: SurfaceView
    private lazy var arrow = FaceView { [unowned self] in drawArrow() }

    init(label: String, theme: Theme) {
        tokens = .of(theme)
        value = TextLabel(font: Fonts.fieldText, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        focusOutline = LayeredFocusOutline(color: tokens.accent.ns)
        face = SurfaceView(.field, theme: theme)
        super.init(label: label)
        setAccessibilityRole(.popUpButton)
        // The field says it.
        value.setAccessibilityElement(false)
        focusOutline.isHidden = true
        focusOutline.install(in: self, around: face)
        for view in [arrow, value] { addSubview(view) }
    }

    var text: String {
        get { value.text }
        set {
            value.text = newValue
            setAccessibilityValue(newValue)
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        value.color = tokens.text.ns
        focusOutline.color = tokens.accent.ns
        face.theme = theme
        arrow.needsDisplay = true
        showWrong()
    }

    private func showWrong() { face.warningRing = isWrong ? tokens.error : nil }

    override func hoverChanged() { face.state = look }
    override func pressChanged() { face.state = look }

    override func layout() {
        super.layout()
        typealias F = Metrics.WorktreeForm
        focusOutline.surround(bounds)
        face.frame = bounds
        arrow.frame = bounds
        value.place(x: F.fieldInset, midY: bounds.midY, width: max(0, bounds.width - F.iconInset - F.fieldInset * 2))
    }

    private func drawArrow() {
        typealias F = Metrics.WorktreeForm
        Icon.down.draw(
            in: CGRect(x: bounds.width - F.iconInset, y: (bounds.height - F.icon) / 2, width: F.icon, height: F.icon),
            color: tokens.frameIcons.ns
        )
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        // Held down, it would open the menu again as soon as it closes.
        case " ", Direction.down.key: if !event.isARepeat { onClick?() }
        default: super.keyDown(with: event)
        }
    }
}

/// A box to check. Its name is beside it, and is not part of it.
final class CheckBox: Clickable {
    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            setAccessibilityValue(NSNumber(value: isOn))
            needsLayout = true
            face.needsDisplay = true
        }
    }
    /// Only after Tab or Shift+Tab. It may have the keyboard before that.
    var showsFocusRing = false { didSet { showFocus() } }
    private var tokens: Tokens
    let focusOutline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(label: String, theme: Theme) {
        tokens = .of(theme)
        // The gap keeps the ring apart from a box that is as blue as it is.
        focusOutline = FocusOutline(color: tokens.accent.ns, radius: Metrics.CheckBox.radius, gap: Metrics.Button.ringGap)
        super.init(label: label)
        setAccessibilityRole(.checkBox)
        setAccessibilityValue(NSNumber(value: false))
        focusOutline.isHidden = true
        for view in [focusOutline, face] { addSubview(view) }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        face.needsDisplay = true
    }

    override func hoverChanged() { face.needsDisplay = true }
    override func pressChanged() { face.needsDisplay = true }
    override func enabledChanged() { face.alphaValue = isEnabled ? 1 : Surface.disabledOpacity }

    override func layout() {
        super.layout()
        let side = isOn ? Metrics.CheckBox.checkedSide : Metrics.CheckBox.side
        face.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        focusOutline.surround(face.frame)
    }

    private func drawFace() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let box = face.bounds, width = Metrics.Choice.checkBoxBorder
        // Its line stays whole inside the box.
        let shape = Surface.path(
            isOn ? box : box.insetBy(dx: width / 2, dy: width / 2), radius: Metrics.CheckBox.radius - (isOn ? 0 : width / 2)
        )
        if isOn {
            context.setFillColor(tokens.accent.ns.cgColor)
            context.addPath(shape)
            context.fillPath()
        }
        if let highlight = Surface.pointer(look, tokens.theme) {
            context.setFillColor(highlight.ns.cgColor)
            context.addPath(shape)
            context.fillPath()
        }
        guard !isOn else { return Icon.check.draw(in: box, color: tokens.primaryButtonText.ns) }
        context.setStrokeColor(tokens.checkBoxBorder.ns.cgColor)
        context.setLineWidth(width)
        context.addPath(shape)
        context.strokePath()
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { isEnabled }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    private var hasKeyboard = false { didSet { showFocus() } }

    private func showFocus() { focusOutline.isHidden = !hasKeyboard || !showsFocusRing }

    override func becomeFirstResponder() -> Bool {
        hasKeyboard = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        hasKeyboard = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.charactersIgnoringModifiers == " " else { return super.keyDown(with: event) }
        // Held down, it would go on and off.
        if !event.isARepeat, isEnabled { onClick?() }
    }
}

extension NSTextView {
    /// Esc with an accent pending, when the input method leaves it to the text: only the accent goes.
    func cancelComposition() {
        let nowhere = NSRange(location: NSNotFound, length: 0)
        setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: nowhere)
        unmarkText()
        inputContext?.discardMarkedText()
    }

    /// The menu does not have these for a text, and its ⌘Z is of the layout. Returns whether the event was one of them.
    func edit(_ event: NSEvent, clipboard: any Clipboard) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("a", .command): selectAll(nil)
        case ("x", .command):
            let selected = selectedRange()
            guard selected.length > 0 else { break }
            clipboard.text = (string as NSString).substring(with: selected)
            delete(nil)
        case ("z", .command): undoManager?.undo()
        case ("z", [.command, .shift]): undoManager?.redo()
        default: return false
        }
        return true
    }
}

/// What waited for its next key when Esc came, as an accent does. macOS writes it in the text before the command of the
/// key, and by then nothing tells it from the rest.
@MainActor
struct PendingAccent {
    private let place: Int
    /// The length of the text around it.
    private let rest: Int

    /// `nil` for any other key, and when nothing waits.
    init?(in responder: NSResponder?, before event: NSEvent) {
        guard event.charactersIgnoringModifiers == "\u{1B}", let editor = responder as? NSTextView, editor.hasMarkedText()
        else { return nil }
        let marked = editor.markedRange()
        place = marked.location
        rest = (editor.string as NSString).length - marked.length
    }

    func remove(from editor: NSTextView) {
        let written = (editor.string as NSString).length - rest
        guard written > 0, place <= rest else { return }
        editor.setSelectedRange(NSRange(location: place, length: written))
        editor.delete(nil)
    }
}

extension NSTextField {
    /// Whether an accent, or a word being composed, waits for its next key. Another text in the field would end it.
    var isComposing: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() == true }

    /// The field has the keyboard since just before this key, which goes on with its text instead of replacing it.
    func typeAtEnd(_ event: NSEvent) {
        goToEnd()
        currentEditor()?.keyDown(with: event)
    }

    func goToEnd() {
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
    }

    /// Whether what is typed goes to this field.
    var hasKeyboard: Bool { currentEditor().map { $0 === window?.firstResponder } ?? false }
}

extension NSEvent {
    /// Whether this key writes in a text or deletes from it. One that waits for the next, as an accent, has no characters.
    var isOfText: Bool {
        guard modifierFlags.isDisjoint(with: [.command, .control]), let characters else { return false }
        guard characters != "\u{7F}" else { return true }
        let categories = characters.unicodeScalars.map(\.properties.generalCategory)
        guard categories.allSatisfy({ ![.control, .lineSeparator, .paragraphSeparator, .privateUse].contains($0) })
        else { return false }
        // A format one joins the parts of an emoji, and alone it writes nothing.
        return categories.isEmpty || categories.contains { $0 != .format }
    }
}
