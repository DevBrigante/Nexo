import AppKit
import NexoCanvas
import NexoProtocol

extension TerminalBackgroundChoice {
    /// The color of the terminal, from side to side and down to its footer.
    var color: ColorValue {
        switch self {
        case .navy: ColorValue(0x16223F)
        case .forest: ColorValue(0x10291F)
        case .plum: ColorValue(0x2D1B2B)
        case .brown: ColorValue(0x30230F)
        case .snow: ColorValue(0xF7F8FB)
        }
    }

    /// The one whose letters, icons and colors are read on it, whatever the theme of the window.
    var theme: Theme { self == .snow ? .light : .dark }

    /// Of the whole frame. Its header starts a little lighter, as in the other frames, and ends in the color of the terminal.
    func frameFill(inFocus: Bool, plain: Bool) -> Surface.Fill {
        let base = AlphaColor(color: color, alpha: 1)
        guard !plain else { return .solid(base) }
        let light: CGFloat = theme == .light ? 1 : inFocus ? 0.05 : 0.03
        return .linear(SurfaceGradient(180, [(base.mixed(with: AlphaColor(0xFFFFFF), light), 0), (base, 1)], leadLimit: Surface.frameHeader))
    }
}

extension TerminalAppearance? {
    /// What is drawn over the terminal has the colors of this theme.
    func theme(over theme: Theme) -> Theme { self?.background?.theme ?? theme }
}

extension TerminalPalette {
    static func of(_ theme: Theme, _ style: TerminalAppearance?) -> Palette {
        var palette = of(style.theme(over: theme))
        if let background = style?.background { palette.background = background.color }
        return palette
    }
}

/// The letters of one terminal. Those of the others are `standard`.
struct TerminalLetters: Hashable, Sendable {
    let font: TerminalFontChoice
    let size: CGFloat

    static let standard = TerminalLetters(nil)
    private static let standardSize: CGFloat = 13.5

    init(_ style: TerminalAppearance?) {
        self.init(font: style?.fontName ?? .geistMono, size: style?.fontSize.map { CGFloat($0) } ?? Self.standardSize)
    }

    init(font: TerminalFontChoice, size: CGFloat) {
        self.font = font
        self.size = size
    }

    /// From one line to the next, in whole points, with the room the standard ones have.
    var lineHeight: CGFloat { (size * Metrics.Terminal.lineHeight / Self.standardSize).rounded() }
}

extension TerminalPreset {
    /// As the person knows it.
    var title: String {
        switch self {
        case .claudeCode: Agent.claudeCode.displayName
        case .codex: Agent.codex.displayName
        case .antigravity: Agent.antigravity.displayName
        case .openCode: Agent.openCode.displayName
        case .shell: "Só o shell"
        }
    }
}

extension TerminalBackgroundChoice {
    /// To VoiceOver, and under the pointer.
    var title: String {
        switch self {
        case .navy: "Azul"
        case .forest: "Verde"
        case .plum: "Ameixa"
        case .brown: "Marrom"
        case .snow: "Claro"
        }
    }

    /// Of the background without a choice.
    static let themeTitle = "Do tema"
}

extension TerminalFontChoice {
    /// As the person knows it.
    var title: String {
        switch self {
        case .geistMono: "Geist Mono"
        case .sfMono: "SF Mono"
        case .menlo: "Menlo"
        case .jetBrainsMono: "JetBrains Mono"
        }
    }
}
