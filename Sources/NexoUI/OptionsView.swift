import AppKit
import NexoCanvas
import NexoProtocol

/// Options side by side, where one is always chosen. Tab gets to all of them as one, and the arrows go from one to the next.
final class OptionsView: NSView {
    enum Widths {
        /// Of the text of each one.
        case natural
        /// All the same, from side to side.
        case equal
        /// As wide as they are tall.
        case square
    }

    let options: [OptionView]
    private(set) var chosen: Int
    /// The person chose another one.
    var onChoose: ((Int) -> Void)?
    var gap: CGFloat { didSet { if gap != oldValue { needsLayout = true } } }
    private let widths: Widths
    private let padding: CGFloat
    /// What they are in, when they are on something of their own.
    private let well: SurfaceView?

    init(_ options: [OptionView], chosen: Int = 0, label: String, widths: Widths, gap: CGFloat, padding: CGFloat = 0, well: SurfaceView? = nil) {
        self.options = options
        self.chosen = chosen
        self.widths = widths
        self.gap = gap
        self.padding = padding
        self.well = well
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        if let well { addSubview(well) }
        for (index, option) in options.enumerated() {
            option.isChosen = index == chosen
            option.onClick = { [weak self] in self?.pick(index) }
            addSubview(option)
        }
    }

    /// One word each, in a bar.
    static func segments(_ titles: [String], chosen: Int = 0, label: String, theme: Theme) -> OptionsView {
        typealias C = Metrics.Choice
        return OptionsView(
            titles.map { SegmentOption($0, theme: theme) }, chosen: chosen, label: label, widths: .natural, gap: C.segmentsGap,
            padding: C.segmentsPadding, well: SurfaceView(.well, theme: theme)
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Without telling `onChoose`.
    func show(chosen index: Int) {
        guard index != chosen, options.indices.contains(index) else { return }
        options[chosen].isChosen = false
        options[chosen].hasKeyboard = false
        chosen = index
        options[index].isChosen = true
        options[index].hasKeyboard = window?.firstResponder === self
    }

    private func pick(_ index: Int) {
        guard index != chosen else { return }
        show(chosen: index)
        onChoose?(index)
    }

    func apply(_ theme: Theme) {
        well?.theme = theme
        options.forEach { $0.apply(theme) }
    }

    override var isFlipped: Bool { true }

    var naturalWidth: CGFloat {
        options.reduce(padding * 2 + gap * CGFloat(options.count - 1)) { $0 + $1.naturalWidth }
    }

    override func layout() {
        super.layout()
        well?.frame = bounds
        let height = max(0, bounds.height - padding * 2), count = CGFloat(options.count)
        let equal = max(0, (bounds.width - padding * 2 - gap * (count - 1)) / count)
        var x = padding
        for option in options {
            let width = switch widths {
            case .natural: option.naturalWidth
            case .equal: equal
            case .square: height
            }
            option.frame = CGRect(x: x, y: padding, width: width, height: height)
            x += width + gap
        }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        options[chosen].hasKeyboard = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        options[chosen].hasKeyboard = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        let last = options.count - 1
        switch event.charactersIgnoringModifiers {
        case Direction.left.key, Direction.up.key: pick(max(chosen - 1, 0))
        case Direction.right.key, Direction.down.key: pick(min(chosen + 1, last))
        // It is chosen already.
        case " ": break
        default: super.keyDown(with: event)
        }
    }
}

/// One of the options of an `OptionsView`, which says whether it is the chosen one.
class OptionView: Clickable {
    fileprivate(set) var isChosen = false {
        didSet {
            setAccessibilityValue(NSNumber(value: isChosen))
            if isChosen != oldValue { showLook() }
        }
    }
    fileprivate(set) var hasKeyboard = false { didSet { focusRing.isHidden = !hasKeyboard } }
    private(set) var tokens: Tokens
    let focusRing: LayeredFocusOutline
    var naturalWidth: CGFloat { 0 }

    /// `gap` is from the option to the ring of the keyboard.
    init(_ label: String, radius: CGFloat? = nil, gap: CGFloat = 0, theme: Theme) {
        tokens = .of(theme)
        focusRing = LayeredFocusOutline(color: tokens.accent.ns, radius: radius, gap: gap)
        super.init(label: label)
        setAccessibilityRole(.radioButton)
        setAccessibilityValue(NSNumber(value: false))
        focusRing.isHidden = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusRing.color = tokens.accent.ns
        showLook()
    }

    func showLook() {}
    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }

    override func layout() {
        super.layout()
        focusRing.surround(bounds)
    }
}

/// A word in a bar. The chosen one is raised.
final class SegmentOption: OptionView {
    let label: TextLabel
    private let face: SurfaceView

    init(_ text: String, theme: Theme) {
        label = TextLabel(text, font: Fonts.control, color: Tokens.of(theme).secondary.ns, centered: true)
        // The option says it.
        label.setAccessibilityElement(false)
        face = SurfaceView(.raised, theme: theme)
        super.init(text, theme: theme)
        focusRing.install(in: self, around: face)
        addSubview(label)
        showLook()
    }

    override var naturalWidth: CGFloat { label.naturalWidth + Metrics.Choice.segmentPadding * 2 }

    override func showLook() {
        face.isHidden = !isChosen
        face.theme = tokens.theme
        face.state = look
        label.color = (isChosen || look != .normal ? tokens.text : tokens.secondary).ns
    }

    override func layout() {
        super.layout()
        face.frame = bounds
        label.place(x: 0, midY: bounds.midY, width: bounds.width)
    }
}

/// What may open in a new terminal, with its icon. The chosen one is raised, and has a ring.
final class PresetOption: OptionView {
    let preset: TerminalPreset
    let label: TextLabel
    var shape = Metrics.OpenTerminal.regular {
        didSet {
            guard shape != oldValue else { return }
            label.font = Fonts.option(isCompact: shape.isTitleBeside)
            focusRing.radius = shape.optionRadius
            chosenRing.radius = shape.optionRadius
            face.radius = shape.optionRadius
            needsLayout = true
        }
    }
    private let chosenRing: LayeredFocusOutline
    private let face: SurfaceView
    private lazy var icon = FaceView { [unowned self] in drawIcon() }

    init(_ preset: TerminalPreset, theme: Theme) {
        self.preset = preset
        let tokens = Tokens.of(theme), radius = Metrics.OpenTerminal.regular.optionRadius
        label = TextLabel(preset.title, font: Fonts.option(isCompact: false), color: tokens.text.ns, centered: true)
        label.setAccessibilityElement(false)
        chosenRing = LayeredFocusOutline(color: tokens.accent.ns, radius: radius)
        face = SurfaceView(.subtle, radius: radius, theme: theme)
        super.init(preset.title, radius: radius, gap: Metrics.focus + Metrics.OpenTerminal.focusGap, theme: theme)
        chosenRing.install(in: self, around: face)
        // The selected face also casts its shadow as far as the keyboard ring.
        focusRing.install(in: self)
        for view in [icon, label] { addSubview(view) }
        showLook()
    }

    override func showLook() {
        chosenRing.isHidden = !isChosen
        chosenRing.color = tokens.accent.ns
        face.theme = tokens.theme
        face.kind = isChosen ? .raised : .subtle
        face.state = look
        label.color = tokens.text.ns
        icon.needsDisplay = true
    }

    private func drawIcon() { preset.drawIcon(in: icon.bounds, theme: tokens.theme) }

    override func layout() {
        super.layout()
        chosenRing.surround(bounds)
        face.frame = bounds
        let side = shape.optionIcon
        icon.frame = CGRect(x: ((bounds.width - side) / 2).rounded(), y: shape.optionTop, width: side, height: side)
        let top = icon.frame.maxY + shape.optionIconGap, bottom = bounds.height - shape.optionBottom
        label.place(x: 0, midY: (top + bottom) / 2, width: bounds.width)
    }
}

/// The color of a terminal. The chosen one has a ring around it.
final class SwatchOption: OptionView {
    /// `nil` is the one of the theme.
    let background: TerminalBackgroundChoice?
    private let chosenRing: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(_ background: TerminalBackgroundChoice?, theme: Theme) {
        typealias O = Metrics.OpenTerminal
        self.background = background
        chosenRing = FocusOutline(color: Tokens.of(theme).accent.ns, gap: O.swatchRingGap)
        super.init(
            background?.title ?? TerminalBackgroundChoice.themeTitle, gap: O.swatchRingGap + Metrics.focus + O.focusGap, theme: theme
        )
        toolTip = background?.title ?? TerminalBackgroundChoice.themeTitle
        focusRing.install(in: self)
        for view in [chosenRing, face] { addSubview(view) }
        showLook()
    }

    override func showLook() {
        chosenRing.isHidden = !isChosen
        chosenRing.color = tokens.accent.ns
        face.needsDisplay = true
    }

    private func drawFace() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let theme = tokens.theme
        var surface = if let background {
            Surface.swatch(background.color, line: background.theme == theme ? tokens.trackBorder : nil)
        } else {
            Surface.themeSwatch(line: tokens.trackBorder)
        }
        surface.overlay = Surface.pointer(look, theme)
        surface.draw(in: face.bounds, radius: face.bounds.height / 2, context: context)
    }

    override func layout() {
        super.layout()
        chosenRing.surround(bounds)
        face.frame = bounds
    }
}

/// Turns something on and off. What it is about is beside it, and also takes the click.
final class SwitchButton: Clickable {
    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            setAccessibilityValue(NSNumber(value: isOn))
            face.kind = isOn ? .switchOn : .switchOff
            needsLayout = true
        }
    }
    let label: TextLabel
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private let face: SurfaceView
    private lazy var knob = FaceView { [unowned self] in drawKnob() }

    init(_ text: String, theme: Theme) {
        tokens = .of(theme)
        label = TextLabel(text, font: Fonts.control, color: tokens.secondary.ns)
        label.setAccessibilityElement(false)
        focusOutline = FocusOutline(color: tokens.accent.ns, gap: Metrics.Button.ringGap)
        face = SurfaceView(.switchOff, theme: theme)
        super.init(label: text)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        setAccessibilityValue(NSNumber(value: false))
        focusOutline.isHidden = true
        for view in [focusOutline, face, knob, label] { addSubview(view) }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        face.theme = theme
        label.color = tokens.secondary.ns
        knob.needsDisplay = true
    }

    override func hoverChanged() { face.state = look }
    override func pressChanged() { face.state = look }
    override func enabledChanged() {
        face.isEnabled = isEnabled
        face.state = look
        knob.alphaValue = isEnabled ? 1 : Surface.disabledOpacity
    }

    var naturalWidth: CGFloat { Metrics.Choice.toggle.width + Metrics.OpenTerminal.switchGap + label.naturalWidth }

    private func drawKnob() {
        tokens.primaryButtonText.ns.setFill()
        NSBezierPath(ovalIn: knob.bounds).fill()
    }

    override func layout() {
        super.layout()
        typealias C = Metrics.Choice
        face.frame = CGRect(origin: CGPoint(x: 0, y: ((bounds.height - C.toggle.height) / 2).rounded()), size: C.toggle)
        focusOutline.surround(face.frame)
        let x = isOn ? C.toggle.width - C.knobInset - C.knob : C.knobInset
        knob.frame = CGRect(x: x, y: face.frame.minY + C.knobInset, width: C.knob, height: C.knob)
        let textX = C.toggle.width + Metrics.OpenTerminal.switchGap
        label.place(x: textX, midY: bounds.midY, width: max(0, bounds.width - textX), isExact: true)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { isEnabled }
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
        guard event.charactersIgnoringModifiers == " " else { return super.keyDown(with: event) }
        // Held down, it would go on and off.
        if !event.isARepeat, isEnabled { onClick?() }
    }
}
