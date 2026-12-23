import Foundation

/// Splits the output of a terminal into text and whole escape sequences.
///
/// Whatever arrives halfway is held until complete. So between two delivered pieces it is always safe
/// to take a snapshot: whoever attaches there does not get the end of a sequence without its start.
public struct SequenceSplitter: Sendable {
    public enum Piece {
        /// Text and simple controls, with whole UTF-8 characters.
        case text(ArraySlice<UInt8>)
        /// The whole sequence, from `ESC [` to the final byte.
        case csi(ArraySlice<UInt8>)
        /// Only the content, and the terminator used: BEL or ST.
        case osc(ArraySlice<UInt8>, terminator: [UInt8])
        /// DCS with its terminator, or a short sequence such as `ESC 7`.
        case other(ArraySlice<UInt8>)
    }

    public static let bel: [UInt8] = [0x07]
    public static let st: [UInt8] = [esc, 0x5C]

    private static let esc: UInt8 = 0x1B
    /// Color queries and changes are short. Anything longer is an image or clipboard data, and is discarded.
    private static let limit = 4096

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
        let input = ContiguousArray(bytes)
        var textStart = 0
        var i = 0

        while i < input.count {
            if state == .text {
                while i < input.count, input[i] != Self.esc { i += 1 }
                deliverText(input[textStart..<i], atEnd: i == input.count, deliver)
                guard i < input.count else { return }
                held = [Self.esc]
                state = .escape
                i += 1
            } else {
                // An ESC inside a string that was not an ST is read again, as the start of another sequence.
                if consume(input[i], deliver) { i += 1 }
            }
            textStart = i
        }
    }

    private mutating func deliverText(_ fragment: ArraySlice<UInt8>, atEnd: Bool, _ deliver: (Piece) -> Void) {
        var text = held + fragment
        held = []
        if atEnd {
            let incomplete = Self.incompleteTail(text)
            held = Array(text.suffix(incomplete))
            text.removeLast(incomplete)
        }
        if !text.isEmpty { deliver(.text(text[...])) }
    }

    /// How many bytes at the end are the start of a UTF-8 character still incomplete.
    private static func incompleteTail(_ text: [UInt8]) -> Int {
        for distance in 1...3 where distance <= text.count {
            let byte = text[text.count - distance]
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
            deliver(.csi(held[...]))
            reset()
        default:
            if held.count > Self.limit { reset() }
        }
        return true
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
        default:
            if held.count < Self.limit {
                held.append(byte)
            } else {
                overflowed = true
            }
        }
        return true
    }

    private mutating func deliverString(_ terminator: [UInt8], _ deliver: (Piece) -> Void) {
        if !overflowed {
            switch held[1] {
            case UInt8(ascii: "]"):
                deliver(.osc(held[2...], terminator: terminator))
            case UInt8(ascii: "P"):
                deliver(.other((held + terminator)[...]))
            default:
                // SOS, PM and APC only let the program ask something of the application, such as reading an image file.
                break
            }
        }
        reset()
    }

    private mutating func reset() {
        state = .text
        held = []
        overflowed = false
        escInString = false
    }
}
