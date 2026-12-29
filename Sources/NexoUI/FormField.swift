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
    var isWrong = false {
        didSet { if isWrong != oldValue { face.needsDisplay = true } }
    }
    private let placeholder: String
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawField(bounds, isWrong: isWrong, tokens) }

    init(label: String, placeholder: String = "", button: IconButton? = nil, theme: Theme) {
        self.placeholder = placeholder
        self.button = button
        tokens = .of(theme)
        focusOutline = FocusOutline(color: tokens.blue.ns, radius: Metrics.WorktreeForm.fieldRadius)
        super.init(frame: .zero)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = Fonts.fieldText
        field.delegate = self
        field.setAccessibilityLabel(label)
        field.onFocus = { [weak self] in self?.focusOutline.isHidden = !$0 }
        focusOutline.isHidden = true
        for view in [focusOutline, face, field] + [button].compactMap(\.self) { addSubview(view) }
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
        focusOutline.color = tokens.blue.ns
        button?.apply(theme)
        face.needsDisplay = true
        showColors()
    }

    private func showColors() {
        field.textColor = tokens.text.ns
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder, attributes: [.font: Fonts.fieldText, .foregroundColor: tokens.secondary.ns]
        )
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias F = Metrics.WorktreeForm
        focusOutline.surround(bounds)
        face.frame = bounds
        let x = F.fieldInset - F.fieldPadding, height = field.intrinsicContentSize.height
        let end = button == nil ? bounds.width - x : F.iconX - F.fieldInset
        field.frame = CGRect(x: x, y: ((bounds.height - height) / 2).rounded(.down), width: max(0, end - x), height: height)
        button?.frame = CGRect(
            x: F.iconX + F.icon / 2 - bounds.height / 2, y: 0, width: bounds.height, height: bounds.height
        )
    }

    /// A click anywhere in the box is for the text.
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }

    // MARK: Keyboard

    func controlTextDidChange(_ notification: Notification) { onChange?(field.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            // Held down, it may be the one that brought the form here.
            if NSApplication.shared.currentEvent?.isRepeatedKey != true { onConfirm?() }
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
        didSet { if isWrong != oldValue { face.needsDisplay = true } }
    }
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(label: String, theme: Theme) {
        tokens = .of(theme)
        value = TextLabel(font: Fonts.fieldText, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        focusOutline = FocusOutline(color: tokens.blue.ns, radius: Metrics.WorktreeForm.fieldRadius)
        super.init(label: label)
        setAccessibilityRole(.popUpButton)
        // The field says it.
        value.setAccessibilityElement(false)
        focusOutline.isHidden = true
        for view in [focusOutline, face, value] { addSubview(view) }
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
        focusOutline.color = tokens.blue.ns
        face.needsDisplay = true
    }

    override func layout() {
        super.layout()
        typealias F = Metrics.WorktreeForm
        focusOutline.surround(bounds)
        face.frame = bounds
        value.place(x: F.fieldInset, midY: bounds.midY, width: max(0, F.iconX - F.fieldInset * 2))
    }

    private func drawFace() {
        typealias F = Metrics.WorktreeForm
        drawField(bounds, isWrong: isWrong, tokens)
        Icon.down.draw(
            in: CGRect(x: F.iconX, y: (bounds.height - F.icon) / 2, width: F.icon, height: F.icon), color: tokens.frameIcons.ns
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
        case " ", Direction.down.key: onClick?()
        default: super.keyDown(with: event)
        }
    }
}

extension NSEvent {
    /// `isARepeat` is only for keys, and AppKit does not take the question about anything else.
    var isRepeatedKey: Bool { type == .keyDown && isARepeat }
}

extension NSTextView {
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

private extension NSView {
    func drawField(_ rect: CGRect, isWrong: Bool, _ tokens: Tokens) {
        drawCard(
            rect, radius: Metrics.WorktreeForm.fieldRadius, background: tokens.fieldBackground.ns,
            border: (isWrong ? tokens.error : tokens.fieldBorder).ns
        )
    }
}
