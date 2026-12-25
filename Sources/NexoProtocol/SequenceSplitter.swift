import Foundation

/// Splits the output of a terminal into text and whole escape sequences.
///
/// Whatever arrives halfway is held until complete. So between two delivered pieces it is always safe
/// to take a snapshot: whoever attaches there does not get the end of a sequence without its start.
public struct SequenceSplitter: Sendable {
    public enum Piece {
        /// Text and simple controls, with whole UTF-8 characters.
        case text(ArraySlice<UInt8>)
        /// The whole sequence, from `ESC [` to the final byte. The modes that change the number of columns are left out.
        case csi(ArraySlice<UInt8>)
        /// Only the content, and the terminator used: BEL or ST.
        case osc(ArraySlice<UInt8>, terminator: [UInt8])
        /// A short sequence such as `ESC 7`, or a `DCS $ q` query with its terminator. No other DCS is delivered.
        case other(ArraySlice<UInt8>)
    }

    public static let bel: [UInt8] = [0x07]
    public static let st: [UInt8] = [esc, 0x5C]

    private static let esc: UInt8 = 0x1B
    /// Color queries and changes are short. Anything longer is an image or clipboard data, and is discarded.
    private static let limit = 4096
    /// DCS, SOS, OSC, PM and APC in their 8-bit form.
    private static let stringOpeners: Set<UInt8> = [0x90, 0x98, 0x9D, 0x9E, 0x9F]

    private enum State {
        case text, escape, short, csi, string
    }

    private var state = State.text
    private var held: [UInt8] = []
    private var overflowed = false
    /// An ESC inside a string may still be the start of the ST.
    private var escInString = false

    public init() {}

    public mutating func split(_ bytes: some Collection<UInt8>, _ deliver: (Piece) -> Void) {
        let input = Array(bytes)
        var textStart = 0
        var i = 0

        while i < input.count {
            if state == .text {
                while i < input.count, input[i] != Self.esc { i += 1 }
                deliverText(input[textStart..<i], atEnd: i == input.count, deliver)
                guard i < input.count else { return }
                if let end = Self.endOfPlainCSI(in: input, from: i) {
                    deliver(.csi(input[i..<end]))
                    i = end
                } else {
                    held = [Self.esc]
                    state = .escape
                    i += 1
                }
            } else {
                // What interrupts a sequence is read again: an ESC starts another one, a byte outside ASCII is text.
                if consume(input[i], deliver) { i += 1 }
            }
            textStart = i
        }
    }

    private mutating func deliverText(_ fragment: ArraySlice<UInt8>, atEnd: Bool, _ deliver: (Piece) -> Void) {
        var text = held.isEmpty ? fragment : (held + fragment)[...]
        held = []
        if atEnd {
            let incomplete = Self.incompleteTail(text)
            held = Array(text.suffix(incomplete))
            text = text.dropLast(incomplete)
        }
        if !text.isEmpty { deliver(.text(text)) }
    }

    /// Where the CSI that starts here ends, when it is whole and `consume` would deliver it as it is. Colored output is
    /// made of these. Anything else, such as a control in the middle or a mode to remove, gives `nil` and goes byte by byte.
    private static func endOfPlainCSI(in input: [UInt8], from start: Int) -> Int? {
        let body = start + 2
        guard body < input.count, input[start + 1] == UInt8(ascii: "[") else { return nil }
        var i = body
        while i < input.count, (0x20...0x3F).contains(input[i]) { i += 1 }
        guard i < input.count, (0x40...0x7E).contains(input[i]), i - start <= limit else { return nil }
        let setsMode = input[i] == UInt8(ascii: "h") || input[i] == UInt8(ascii: "l")
        return setsMode && input[body] == UInt8(ascii: "?") ? nil : i + 1
    }

    /// How many bytes at the end are the start of a UTF-8 character still incomplete.
    private static func incompleteTail(_ text: ArraySlice<UInt8>) -> Int {
        for distance in 1...3 where distance <= text.count {
            let byte = text[text.endIndex - distance]
            if byte & 0xC0 == 0x80 { continue }
            let size = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return size > distance ? distance : 0
        }
        return 0
    }

    /// Returns false when the byte has to be read again in the new state.
    private mutating func consume(_ byte: UInt8, _ deliver: (Piece) -> Void) -> Bool {
        if state == .string { return consumeString(byte, deliver) }

        // An ESC interrupts the current sequence and starts another. CAN and SUB only cancel it.
        if byte == Self.esc {
            held = [Self.esc]
            state = .escape
            return true
        }
        if byte == 0x18 || byte == 0x1A {
            reset()
            return true
        }
        // Controls inside a sequence take effect right away, as in the DEC terminal.
        if byte < 0x20 {
            deliver(.text([byte]))
            return true
        }
        // DEL has no effect inside a sequence. Delivered, it would leave the engine waiting for the rest.
        if byte == 0x7F { return true }
        // No sequence has bytes outside ASCII, and to the engine some of them open a string that was not filtered here.
        if byte >= 0x80 {
            reset()
            guard Self.stringOpeners.contains(byte) else { return false }
            discardString()
            return true
        }

        held.append(byte)
        switch state {
        case .escape:
            switch byte {
            case UInt8(ascii: "["):
                state = .csi
            case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"):
                state = .string
            case 0x20...0x2F:
                state = .short
            default:
                deliver(.other(held[...]))
                reset()
            }
        case .short where byte >= 0x30:
            deliver(.other(held[...]))
            reset()
        case .csi where (0x40...0x7E).contains(byte):
            if let sequence = Self.withoutColumnModes(held) { deliver(.csi(sequence[...])) }
            reset()
        default:
            if held.count > Self.limit { reset() }
        }
        return true
    }

    /// DECCOLM, for 132 or 80 columns, and the mode that allows it.
    private static let columnModes: Set = [3, 40]

    /// The size of a terminal belongs to the person: a program that changed it would leave the service, the window and the
    /// PTY each with its own. The other modes of the same sequence stay, and `nil` means that none is left.
    private static func withoutColumnModes(_ csi: [UInt8]) -> [UInt8]? {
        let start = 3, parameters = csi.dropFirst(start).dropLast()
        guard csi.last == UInt8(ascii: "h") || csi.last == UInt8(ascii: "l"), csi.count > start, csi[2] == UInt8(ascii: "?")
        else { return csi }
        // To the engine, a colon separates modes as much as a semicolon.
        let modes = parameters.split(omittingEmptySubsequences: false) { $0 == UInt8(ascii: ";") || $0 == UInt8(ascii: ":") }
        let kept = modes.filter { !columnModes.contains(Int(String(decoding: $0, as: UTF8.self)) ?? 0) }
        if kept.count == modes.count { return csi }
        return kept.isEmpty ? nil : csi.prefix(start) + kept.joined(separator: [UInt8(ascii: ";")]) + csi.suffix(1)
    }

    private mutating func consumeString(_ byte: UInt8, _ deliver: (Piece) -> Void) -> Bool {
        if escInString {
            guard byte == UInt8(ascii: "\\") else {
                reset()
                held = [Self.esc]
                state = .escape
                return false
            }
            deliverString(Self.st, deliver)
            return true
        }
        switch byte {
        case Self.esc:
            escInString = true
        case 0x07 where held[1] == UInt8(ascii: "]"):
            deliverString(Self.bel, deliver)
        case 0x18, 0x1A:
            reset()
        case 0x80...0x9F where held[1] == UInt8(ascii: "P"):
            // The engine would leave the DCS here, and what follows could open another string.
            discardString()
        default:
            if held.count < Self.limit {
                held.append(byte)
            } else {
                overflowed = true
            }
        }
        return true
    }

    /// Skips to the next BEL or ST without delivering anything.
    private mutating func discardString() {
        state = .string
        held = [Self.esc, UInt8(ascii: "]")]
        overflowed = true
    }

    private mutating func deliverString(_ terminator: [UInt8], _ deliver: (Piece) -> Void) {
        if !overflowed {
            switch held[1] {
            case UInt8(ascii: "]"):
                deliver(.osc(held[2...], terminator: terminator))
            case UInt8(ascii: "P") where Self.isStateQuery(held[2...]):
                deliver(.other((held + terminator)[...]))
            case UInt8(ascii: "P"):
                // Images take the engine a long time, `+ q` promises keys Nexo does not send, and at some bytes the engine
                // leaves the DCS and prints the rest as text, past `CellTextLimit`.
                break
            default:
                // SOS, PM and APC only let the program ask something of the application, such as reading an image file.
                break
            }
        }
        reset()
    }

    /// DECRQSS, `DCS $ q` with the name of what is asked, which has one or two characters. The only DCS Nexo answers.
    private static func isStateQuery(_ content: ArraySlice<UInt8>) -> Bool {
        content.starts(with: "$q".utf8) && content.count <= 16 && content.allSatisfy { (0x20...0x7E).contains($0) }
    }

    private mutating func reset() {
        state = .text
        held = []
        overflowed = false
        escInString = false
    }
}
