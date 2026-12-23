import AppKit
import NexoProtocol

/// What the program asked of the terminal that changes the keyboard or the drawing.
struct ScreenModes: Equatable {
    enum CursorShape {
        case bar, block, underline
    }

    var cursorVisible = true
    /// A steady bar, as in the design. The program may change it.
    var cursorShape = CursorShape.bar
    var applicationArrows = false
    var bracketedPaste = false

    /// The cursor, which the engine does not report. The other modes come from the engine.
    mutating func observe(_ csi: ArraySlice<UInt8>) {
        let body = String(decoding: csi.dropFirst(2), as: UTF8.self)
        if body.hasSuffix(" q") {
            cursorShape = switch Int(body.dropLast(2)) ?? 0 {
            case 1, 2: .block
            case 3, 4: .underline
            default: .bar
            }
        } else if body.hasPrefix("?"), let final = body.last, final == "h" || final == "l" {
            if body.dropFirst().dropLast().split(separator: ";").contains("25") { cursorVisible = final == "h" }
        }
    }
}

/// Turns keys into bytes. What is not here is text and goes through the macOS input method, which resolves accents.
enum TerminalKeyboard {
    static func bytes(for event: NSEvent, modes: ScreenModes) -> Data? {
        let modifiers = event.modifierFlags.intersection([.shift, .option, .control, .command])
        guard !modifiers.contains(.command), let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else {
            return nil
        }
        if let special = special(Int(scalar.value), modifiers, modes) { return Data(special.utf8) }
        if modifiers.contains(.control) { return control(event, scalar) }
        return nil
    }

    private static func special(_ scalar: Int, _ modifiers: NSEvent.ModifierFlags, _ modes: ScreenModes) -> String? {
        // xterm encoding: 1 + shift + 2 × option + 4 × control.
        let extra = 1 + (modifiers.contains(.shift) ? 1 : 0) + (modifiers.contains(.option) ? 2 : 0)
            + (modifiers.contains(.control) ? 4 : 0)

        func cursor(_ final: String) -> String {
            if extra > 1 { return "\u{1B}[1;\(extra)\(final)" }
            return (modes.applicationArrows ? "\u{1B}O" : "\u{1B}[") + final
        }
        func numbered(_ number: Int) -> String {
            extra > 1 ? "\u{1B}[\(number);\(extra)~" : "\u{1B}[\(number)~"
        }
        func function(_ final: String) -> String {
            extra > 1 ? "\u{1B}[1;\(extra)\(final)" : "\u{1B}O\(final)"
        }

        switch scalar {
        case NSUpArrowFunctionKey: return cursor("A")
        case NSDownArrowFunctionKey: return cursor("B")
        // Option with the side arrows moves by a word, as in Apple's Terminal.
        case NSRightArrowFunctionKey: return modifiers == .option ? "\u{1B}f" : cursor("C")
        case NSLeftArrowFunctionKey: return modifiers == .option ? "\u{1B}b" : cursor("D")
        case NSHomeFunctionKey: return cursor("H")
        case NSEndFunctionKey: return cursor("F")
        case NSDeleteFunctionKey: return numbered(3)
        case NSPageUpFunctionKey: return numbered(5)
        case NSPageDownFunctionKey: return numbered(6)
        case NSF1FunctionKey: return function("P")
        case NSF2FunctionKey: return function("Q")
        case NSF3FunctionKey: return function("R")
        case NSF4FunctionKey: return function("S")
        case NSF5FunctionKey: return numbered(15)
        case NSF6FunctionKey...NSF10FunctionKey: return numbered(17 + scalar - NSF6FunctionKey)
        case NSF11FunctionKey: return numbered(23)
        case NSF12FunctionKey: return numbered(24)
        case 0x1B: return "\u{1B}"
        case 0x0D: return "\r"
        // The Enter of the numeric keypad.
        case 0x03 where !modifiers.contains(.control): return "\r"
        case 0x09: return "\t"
        case NSBackTabCharacter: return "\u{1B}[Z"
        case NSDeleteCharacter, NSBackspaceCharacter: return modifiers.contains(.control) ? "\u{08}" : "\u{7F}"
        default: return nil
        }
    }

    private static func control(_ event: NSEvent, _ scalar: Unicode.Scalar) -> Data? {
        // macOS already translates Ctrl+letter. The others are those the terminal knows and macOS does not translate.
        if let translated = event.characters?.unicodeScalars.first, translated.value < 0x20 {
            return Data([UInt8(translated.value)])
        }
        switch scalar {
        case " ", "@", "2": return Data([0x00])
        case "/", "-", "_": return Data([0x1F])
        case "6", "^": return Data([0x1E])
        default: return nil
        }
    }

    /// Pasted text never carries keys: an ESC or a Ctrl+C hidden in it could end the paste, and the rest would turn into
    /// a command. Of the control characters, only tab and the line break are text.
    static func paste(_ text: String, modes: ScreenModes) -> Data {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        let sanitized = String(lines.unicodeScalars.filter {
            $0 == "\t" || $0 == "\r" || $0.properties.generalCategory != .control
        })
        return Data((modes.bracketedPaste ? "\u{1B}[200~\(sanitized)\u{1B}[201~" : sanitized).utf8)
    }
}
