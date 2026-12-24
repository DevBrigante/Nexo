import Foundation

/// The colors in effect in a terminal: the theme palette plus what the program redefined with OSC 4, 10, 11 and 12.
///
/// The service uses this to answer queries, and the window, to draw. Both read the same sequences.
public struct TerminalColors: Sendable {
    public private(set) var palette: Palette
    /// Goes up when a program really changes a color. Comparing it costs the same however many colors are redefined,
    /// and a program may send thousands of sequences at once.
    public private(set) var changeCount = 0
    private var overrides: [Target: ColorValue] = [:]

    private enum Target: Hashable {
        case text, background, cursor
        case index(UInt8)
    }

    public init(palette: Palette) {
        self.palette = palette
    }

    public var text: ColorValue { color(.text) }
    public var background: ColorValue { color(.background) }
    public var cursor: ColorValue { color(.cursor) }
    public func index(_ code: UInt8) -> ColorValue { color(.index(code)) }

    /// A color set by a program lasts until the next theme change. Every window that connects reports the theme, and
    /// the same one again is not a change.
    public mutating func apply(_ updated: Palette) {
        guard updated != palette else { return }
        palette = updated
        overrides = [:]
    }

    /// Applies the content of a color OSC and returns the content of the responses, one per query.
    /// Any other OSC (title, clipboard, links, notifications) is ignored.
    public mutating func interpret(osc content: ArraySlice<UInt8>) -> [String] {
        let parts = String(decoding: content, as: UTF8.self)
            .split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let code = Int(parts[0]) else { return [] }
        let data = parts.dropFirst()

        switch code {
        case 4:
            var responses: [String] = []
            for pair in stride(from: data.startIndex, to: data.endIndex - 1, by: 2) {
                guard let index = UInt8(data[pair]) else { continue }
                if let response = queryOrSet(.index(index), data[pair + 1]) {
                    responses.append("4;\(index);\(response)")
                }
            }
            return responses
        case 10...12:
            // Each extra value applies to the next code: "10;?;?" queries the text and the background.
            let targets: [Target] = [.text, .background, .cursor]
            return zip(code...12, data).compactMap { code, value in
                queryOrSet(targets[code - 10], value).map { "\(code);\($0)" }
            }
        case 104:
            if data.allSatisfy(\.isEmpty) {
                for target in overrides.keys {
                    if case .index = target { override(target, nil) }
                }
            }
            for index in data.compactMap({ UInt8($0) }) { override(.index(index), nil) }
        case 110: override(.text, nil)
        case 111: override(.background, nil)
        case 112: override(.cursor, nil)
        default: break
        }
        return []
    }

    /// The OSCs that recreate, in a new terminal with the same palette, what the program redefined.
    public var overrideSequences: Data {
        var output = Data()
        for (target, color) in overrides {
            let code = switch target {
            case .text: "10"
            case .background: "11"
            case .cursor: "12"
            case .index(let index): "4;\(index)"
            }
            output += Data("\u{1B}]\(code);\(Self.format(color))\u{1B}\\".utf8)
        }
        return output
    }

    private mutating func queryOrSet(_ target: Target, _ value: String) -> String? {
        if value == "?" { return Self.format(color(target)) }
        if let updated = Self.parse(value) { override(target, updated) }
        return nil
    }

    /// `nil` gives the color back to the theme.
    private mutating func override(_ target: Target, _ color: ColorValue?) {
        guard overrides[target] != color else { return }
        overrides[target] = color
        changeCount += 1
    }

    private func color(_ target: Target) -> ColorValue {
        if let color = overrides[target] { return color }
        switch target {
        case .text: return palette.text
        case .background: return palette.background
        case .cursor: return palette.cursor
        case .index(let code): return Self.defaultColor(code, palette)
        }
    }

    /// 0 to 15 belong to the theme; 16 to 231, the 6×6×6 cube; 232 to 255, the xterm grays.
    private static func defaultColor(_ code: UInt8, _ palette: Palette) -> ColorValue {
        let code = Int(code)
        if code < 16 { return palette.ansi[code] }
        if code >= 232 {
            let gray = UInt8(8 + (code - 232) * 10)
            return ColorValue(r: gray, g: gray, b: gray)
        }
        func level(_ n: Int) -> UInt8 { n == 0 ? 0 : UInt8(55 + n * 40) }
        let cube = code - 16
        return ColorValue(r: level(cube / 36), g: level(cube / 6 % 6), b: level(cube % 6))
    }

    private static func format(_ color: ColorValue) -> String {
        "rgb:" + [color.r, color.g, color.b].map { String(format: "%02x%02x", $0, $0) }.joined(separator: "/")
    }

    /// Reads `rgb:h/h/h`, with one to four digits per channel, or `#rgb`, `#rrggbb`, `#rrrgggbbb` and `#rrrrggggbbbb`.
    private static func parse(_ text: String) -> ColorValue? {
        let channels: [Substring]
        if text.hasPrefix("rgb:") {
            channels = text.dropFirst(4).split(separator: "/", omittingEmptySubsequences: false)
        } else if text.hasPrefix("#"), (text.count - 1) % 3 == 0 {
            let digits = text.dropFirst()
            let size = digits.count / 3
            channels = (0..<3).map { digits.dropFirst($0 * size).prefix(size) }
        } else {
            return nil
        }
        guard channels.count == 3 else { return nil }
        let values = channels.compactMap { channel -> UInt8? in
            guard (1...4).contains(channel.count), channel.allSatisfy(\.isHexDigit),
                  let value = Int(channel, radix: 16) else { return nil }
            return UInt8(value * 255 / ((1 << (4 * channel.count)) - 1))
        }
        guard values.count == 3 else { return nil }
        return ColorValue(r: values[0], g: values[1], b: values[2])
    }
}
