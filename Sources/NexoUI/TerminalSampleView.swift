import AppKit
import NexoCanvas
import NexoProtocol

/// A small terminal, as the new one will look. It is only a drawing: nothing runs in it.
final class TerminalSampleView: NSView {
    struct Sample: Equatable {
        var name: String
        /// With `~` in place of the home folder.
        var folder: String
        var command: String
        var style: TerminalAppearance?
    }

    var sample: Sample { didSet { if sample != oldValue { show() } } }
    let name: TextLabel
    /// The folder and the command, what an agent says when it opens, and the folder again.
    let prompt, command, sign, greeting, end: TextLabel
    private var windowTheme: Theme
    private static let mark = "✻"
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(_ sample: Sample, theme: Theme) {
        self.sample = sample
        windowTheme = theme
        let palette = TerminalPalette.of(theme), font = Fonts.terminal
        func label(_ text: String = "", _ font: NSFont) -> TextLabel { TextLabel(text, font: font, color: palette.text.ns) }
        name = label(sample.name, Fonts.sampleTitle)
        prompt = label(sample.folder, font)
        command = label(sample.command, font)
        sign = label(Self.mark, font)
        greeting = label("Pronto para começar", font)
        end = label(sample.folder, font)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Prévia do terminal")
        addSubview(face)
        for label in lines + [name] {
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        show()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var lines: [TextLabel] { [prompt, command, sign, greeting, end] }
    private var preset: TerminalPreset { .opened(by: sample.command) }
    private var letters: TerminalLetters { TerminalLetters(sample.style) }
    /// Of what is over the terminal.
    var theme: Theme { sample.style.theme(over: windowTheme) }
    var background: ColorValue { TerminalPalette.of(windowTheme, sample.style).background }

    func apply(_ theme: Theme) {
        windowTheme = theme
        show()
    }

    private func show() {
        let palette = TerminalPalette.of(windowTheme, sample.style), tokens = Tokens.of(theme), font = Fonts.terminal(for: letters)
        name.text = sample.name
        name.color = palette.text.ns
        command.text = sample.command
        for line in lines {
            line.font = font
            line.color = palette.text.ns
        }
        prompt.color = tokens.success.ns
        sign.color = tokens.blue.ns
        end.color = tokens.secondary.ns
        // Only the shell is there, and it says nothing.
        for line in [sign, greeting, end] { line.isHidden = preset == .shell }
        setAccessibilityValue([sample.name, sample.command].filter { !$0.isEmpty }.joined(separator: ", "))
        face.needsDisplay = true
        needsLayout = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var iconFrame: CGRect {
        typealias O = Metrics.OpenTerminal
        return CGRect(x: O.sampleMargin.width, y: O.sampleMargin.height, width: O.sampleIcon, height: O.sampleIcon)
    }

    private func drawFace() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        Surface.sample(background, theme).draw(in: bounds, radius: Metrics.OpenTerminal.sampleRadius, context: context)
        preset.drawIcon(in: iconFrame, theme: theme)
    }

    override func layout() {
        super.layout()
        typealias O = Metrics.OpenTerminal
        face.frame = bounds
        let x = O.sampleMargin.width, end = bounds.width - x, icon = iconFrame
        let nameX = icon.maxX + O.sampleIconGap
        name.place(x: nameX, midY: icon.midY, width: max(0, end - nameX))
        let pitch = letters.lineHeight, first = icon.maxY + O.sampleIconGap + pitch / 2
        /// Two texts in one line, a space apart. The first one gives way.
        func place(_ start: TextLabel, _ whole: String, _ rest: TextLabel, midY: CGFloat) {
            let space = TerminalScreenView.cell(of: letters).width, room = max(0, end - x)
            let kept = rest.text.isEmpty ? 0 : min(rest.naturalWidth + space, room / 2)
            start.text = fitMiddle(whole, width: room - kept, font: start.font)
            start.place(x: x, midY: midY, width: start.naturalWidth)
            let restX = start.frame.maxX + space
            rest.place(x: restX, midY: midY, width: max(0, end - restX))
        }
        place(prompt, sample.folder, command, midY: first)
        place(sign, Self.mark, greeting, midY: first + pitch * 2)
        self.end.text = fitMiddle(sample.folder, width: max(0, end - x), font: self.end.font)
        self.end.place(x: x, midY: first + pitch + pitch * 2, width: max(0, end - x))
    }
}
