import Foundation

/// The backgrounds a terminal may have, besides the one of the theme. The colors themselves are of the window.
public enum TerminalBackgroundChoice: String, Codable, CaseIterable, Sendable {
    case navy, forest, plum, brown, snow
}

/// The fonts a terminal may have. The first one is the one of Nexo.
public enum TerminalFontChoice: String, Codable, CaseIterable, Sendable {
    case geistMono, sfMono, menlo, jetBrainsMono
}

/// How the person wants one terminal to look. What is `nil` follows Nexo, also when the theme changes.
public struct TerminalAppearance: Codable, Hashable, Sendable {
    /// In points. The default stands for the size of Nexo, whatever it is.
    public static let fontSizes: [Double] = [12, 13, 14, 16]
    public static let defaultFontSize: Double = 13

    public let background: TerminalBackgroundChoice?
    public let fontName: TerminalFontChoice?
    public let fontSize: Double?

    public init(background: TerminalBackgroundChoice? = nil, fontName: TerminalFontChoice? = nil, fontSize: Double? = nil) {
        self.background = background
        self.fontName = fontName == .geistMono ? nil : fontName
        self.fontSize = fontSize.flatMap { $0 != Self.defaultFontSize && Self.fontSizes.contains($0) ? $0 : nil }
    }

    /// The same as any other terminal.
    public var isDefault: Bool { self == TerminalAppearance() }

    private enum Key: String, CodingKey {
        case background, fontName, fontSize
    }

    /// Of a file that anybody may have changed: what is not one of the choices is left out, and the rest stays.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        self.init(
            background: try? container.decodeIfPresent(TerminalBackgroundChoice.self, forKey: .background),
            fontName: try? container.decodeIfPresent(TerminalFontChoice.self, forKey: .fontName),
            fontSize: try? container.decodeIfPresent(Double.self, forKey: .fontSize)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encodeIfPresent(background, forKey: .background)
        try container.encodeIfPresent(fontName, forKey: .fontName)
        try container.encodeIfPresent(fontSize, forKey: .fontSize)
    }
}
