import Foundation

/// What a program asked of the terminal and the engine does not tell: modes, character sets, the cursor shape, and part
/// of what a saved cursor holds.
///
/// It sees every sequence the engine sees, and gives back the ones that put another engine in the same state. It knows
/// nothing of the engine, and only the modes listed here count.
struct ModeTracker {
    /// A full-screen program works on the alternate screen. Each screen has its own saved cursor.
    enum Screen { case main, alternate }

    enum ScreenChange: Equatable {
        case enter(savesCursor: Bool)
        case leave(clears: Bool, restoresCursor: Bool)
    }

    /// The part of a saved cursor that the engine does not tell.
    struct SavedCursor: Equatable {
        fileprivate(set) var charset = Charsets.ascii
        fileprivate(set) var hasOrigin = false
        fileprivate(set) var hasMargins = false
    }

    private(set) var screen = Screen.main
    private var charsets = Charsets()
    private var cursorShape = ""
    private var isCursorHidden = false
    /// The modes that are not as in a new terminal.
    private var changed: Set<String> = []
    /// What `CSI ? s` stored, for `CSI ? r`.
    private var stored: [String: Bool] = [:]
    private var savedCursors = [Screen.main: SavedCursor(), .alternate: SavedCursor()]

    // MARK: Modes

    private static let origin = "?6", wrap = "?7", keypad = "?66", margins = "?69", insert = "4"
    /// Only the service tells the programs about the theme, so the windows do not need this one.
    private static let themeChanges = "?2031"
    /// Named as in the sequences that change them, and in the order they are restored.
    private static let modes = [
        "?1", "?5", wrap, "?41", "?45", keypad, "?67", "?1004", "?1007", "?1045", "?2004", insert, "20", themeChanges, margins, origin,
    ]
    private static let initiallyOn: Set = [wrap, "?1007"]
    private static let keptBySoftReset: Set = ["?5", "?41", "?1004", "?1007", "?2004", themeChanges]
    /// Those the engine takes in `CSI ? s` and `CSI ? r`.
    private static let storable: Set = [wrap, "?41", "?67", "?2004", themeChanges]
    private static let screenModes: Set = [47, 1047, 1049]

    var hasMargins: Bool { isOn(Self.margins) }
    var hasOrigin: Bool { isOn(Self.origin) }

    private func isOn(_ mode: String) -> Bool { Self.initiallyOn.contains(mode) != changed.contains(mode) }

    private mutating func set(_ mode: String, _ on: Bool) {
        guard Self.modes.contains(mode) else { return }
        if Self.initiallyOn.contains(mode) == on { changed.remove(mode) } else { changed.insert(mode) }
    }

    private func sequence(_ mode: String) -> String { "\u{1B}[\(mode)\(isOn(mode) ? "h" : "l")" }

    // MARK: Observing

    /// The same request in sequences that can be followed one by one: the screen modes come apart from the others, and
    /// `CSI ? r`, which depends on what was stored before, turns into the modes it brings back.
    func steps(of sequence: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
        guard let csi = CSI(sequence), csi.prefix == "?", csi.intermediates.isEmpty else { return [sequence] }
        switch csi.final {
        case "h", "l":
            guard csi.numbers.count > 1, !Self.screenModes.isDisjoint(with: csi.numbers) else { return [sequence] }
            return csi.numbers.map { Array("\u{1B}[?\($0)\(csi.final)".utf8)[...] }
        case "r":
            return csi.numbers.map { "?\($0)" }.filter(Self.storable.contains).map {
                Array("\u{1B}[\($0)\(stored[$0] ?? Self.initiallyOn.contains($0) ? "h" : "l")".utf8)[...]
            }
        default:
            return [sequence]
        }
    }

    /// `nil` when the screen in use stays the same.
    func screenChange(_ step: ArraySlice<UInt8>) -> ScreenChange? {
        guard let csi = CSI(step), csi.prefix == "?", csi.intermediates.isEmpty,
              let mode = csi.numbers.first, Self.screenModes.contains(mode) else { return nil }
        return switch (screen, csi.final) {
        case (.main, "h"): .enter(savesCursor: mode == 1049)
        case (.alternate, "l"): .leave(clears: mode != 47, restoresCursor: mode == 1049)
        default: nil
        }
    }

    mutating func observe(_ sequence: ArraySlice<UInt8>) {
        if sequence.dropFirst().first != UInt8(ascii: "[") { return observe(escape: sequence.dropFirst()) }
        guard let csi = CSI(sequence) else { return }
        switch (csi.prefix, csi.intermediates, csi.final) {
        case ("?", "", "h"), ("?", "", "l"):
            for mode in csi.numbers { observe(privateMode: mode, csi.final == "h") }
        case ("", "", "h"), ("", "", "l"):
            for mode in csi.numbers { set("\(mode)", csi.final == "h") }
        case ("?", "", "s"):
            for mode in csi.numbers.map({ "?\($0)" }) where Self.storable.contains(mode) { stored[mode] = isOn(mode) }
        case ("", "", "s"):
            // With margins, the same sequence sets them.
            if !hasMargins { saveCursor() }
        case ("", "", "u"):
            restoreCursor()
        case ("", " ", "q"):
            if let shape = csi.numbers.first, (0...6).contains(shape) { cursorShape = shape == 0 ? "" : "\u{1B}[\(shape) q" }
        case ("", "!", "p"):
            softReset()
        default:
            break
        }
    }

    private mutating func observe(privateMode mode: Int, _ on: Bool) {
        switch mode {
        case 2 where on:
            charsets = Charsets(level: charsets.level)
        case 25:
            isCursorHidden = !on
        case 1048:
            if on { saveCursor() } else { restoreCursor() }
        case 47, 1047, 1049:
            if on, mode == 1049 { saveCursor() }
            screen = on ? .alternate : .main
            if !on, mode == 1049 { restoreCursor() }
            isCursorHidden = false
        default:
            set("?\(mode)", on)
        }
    }

    private mutating func observe(escape: ArraySlice<UInt8>) {
        switch String(decoding: escape, as: UTF8.self) {
        case "7": saveCursor()
        case "8": restoreCursor()
        case "=": set(Self.keypad, true)
        case ">": set(Self.keypad, false)
        case "~": charsets.shift(to: 1)
        case "n", "}": charsets.shift(to: 2)
        case "o", "|": charsets.shift(to: 3)
        case "%G", "%@":
            charsets.shift(to: 0)
            charsets.designate(0, Charsets.ascii)
        case "c": self = ModeTracker()
        default:
            guard escape.count == 2, let designator = escape.first, let set = escape.last,
                  let index = Charsets.designators[designator], Charsets.known.contains(set) else { return }
            charsets.designate(index, set)
        }
    }

    /// Of the controls that come in the middle of the text, only SO and SI change anything here.
    mutating func observe(text: ArraySlice<UInt8>) {
        guard let shift = text.last(where: { $0 == Charsets.shiftOut || $0 == Charsets.shiftIn }) else { return }
        charsets.shift(to: shift == Charsets.shiftOut ? 1 : 0)
    }

    private mutating func softReset() {
        isCursorHidden = false
        changed.formIntersection(Self.keptBySoftReset)
        charsets.shift(to: 0)
        savedCursors[screen] = SavedCursor()
    }

    // MARK: Saved cursor

    func savedCursor(on screen: Screen) -> SavedCursor { savedCursors[screen] ?? SavedCursor() }

    private mutating func saveCursor() {
        savedCursors[screen] = SavedCursor(charset: charsets.inUse, hasOrigin: isOn(Self.origin), hasMargins: hasMargins)
    }

    private mutating func restoreCursor() {
        let saved = savedCursor(on: screen)
        charsets.inUse = saved.charset
        set(Self.origin, saved.hasOrigin)
        set(Self.margins, saved.hasMargins)
    }

    // MARK: Restoring

    /// Saves this cursor in a terminal without modes, given the sequences that place it and choose its colors, and leaves
    /// the terminal without modes again.
    static func saving(_ saved: SavedCursor, position: String, pen: String) -> String {
        let hasCharset = saved.charset != Charsets.ascii
        return position + pen
            + (hasCharset ? Charsets.designation(0, saved.charset) : "")
            + (saved.hasMargins ? "\u{1B}[\(margins)h" : "") + (saved.hasOrigin ? "\u{1B}[\(origin)h" : "")
            + "\u{1B}7"
            + (saved.hasOrigin ? "\u{1B}[\(origin)l" : "") + (saved.hasMargins ? "\u{1B}[\(margins)l" : "")
            + (hasCharset ? Charsets.designation(0, Charsets.ascii) : "")
            + (pen.isEmpty ? "" : "\u{1B}[m")
    }

    /// Puts in this state a terminal without modes that already has the saved cursors. The sequences given turn on the
    /// margins, place the cursor and choose the colors. The position comes before the modes that would change it.
    func restoring(margins: String, position: String, pen: String) -> String {
        var start = ""
        if charsets.isDetached {
            // Only restoring a cursor puts in use a set other than the one designated, so one of the two still has it.
            let isHere = savedCursor(on: screen).charset == charsets.inUse
            let (away, back) = isHere ? ("", "") : Self.detour(from: screen)
            start = charsets.sequence + away + "\u{1B}8" + back + "\u{1B}[\(Self.origin)l\u{1B}[\(Self.margins)l\u{1B}[m"
        }
        let modes = Self.modes.filter { changed.contains($0) && $0 != Self.margins && $0 != Self.themeChanges }
        return start + margins + position + pen
            + (charsets.isDetached || charsets == Charsets() ? "" : charsets.sequence)
            + cursorShape + (isCursorHidden ? "\u{1B}[?25l" : "")
            + modes.map(sequence).joined()
    }

    /// To the other screen and back, without touching what is on either.
    private static func detour(from screen: Screen) -> (away: String, back: String) {
        let enter = "\u{1B}[?47h", leave = "\u{1B}[?47l"
        return screen == .main ? (enter, leave) : (leave, enter)
    }

    /// Hands this state to the engine of a screen that is about to be used and stopped in the state `old`. The other screen
    /// of that same engine is never used, and its saved cursor serves as a scratchpad.
    func handover(to screen: Screen, from old: ModeTracker, position: String, pen: String) -> String {
        // Writing the position asks for a terminal without modes.
        var start = [Self.origin, Self.insert, Self.wrap].filter(old.changed.contains).map(ModeTracker().sequence).joined()
        if old.charsets != Charsets() { start += Charsets().sequence }
        if charsets.isDetached {
            let (away, back) = Self.detour(from: screen)
            start += away + Charsets.designation(0, charsets.inUse) + "\u{1B}7" + charsets.sequence + "\u{1B}8" + back
        }
        let changed = changed.union(old.changed)
        return start + position + pen
            + (charsets.isDetached || charsets == Charsets() ? "" : charsets.sequence)
            + (cursorShape == old.cursorShape ? "" : cursorShape.isEmpty ? "\u{1B}[0 q" : cursorShape)
            // Changing screens always shows the cursor.
            + (old.isCursorHidden ? "\u{1B}[?25h" : "")
            + (changed.isEmpty ? "" : Self.modes.filter(changed.contains).map(sequence).joined())
    }
}

/// The four character sets a program designates, and the one that turns bytes into letters or lines.
private struct Charsets: Equatable {
    static let ascii = UInt8(ascii: "B")
    static let shiftOut: UInt8 = 0x0E, shiftIn: UInt8 = 0x0F
    /// Those the engine has. It ignores the others.
    static let known = Set("02AB45CRQKY6EZ7H=".utf8)
    static let designators: [UInt8: Int] = [
        UInt8(ascii: "("): 0, UInt8(ascii: ")"): 1, UInt8(ascii: "-"): 1, UInt8(ascii: "*"): 2, UInt8(ascii: "."): 2,
        UInt8(ascii: "+"): 3, UInt8(ascii: "/"): 3,
    ]

    private var sets = Array(repeating: ascii, count: 4)
    private(set) var level = 0
    /// Restoring a cursor changes only this.
    var inUse = ascii

    init(level: Int = 0) { self.level = level }

    var isDetached: Bool { inUse != sets[level] }

    mutating func designate(_ index: Int, _ set: UInt8) {
        sets[index] = set
        if index == level { inUse = set }
    }

    mutating func shift(to level: Int) {
        self.level = level
        inUse = sets[level]
    }

    static func designation(_ index: Int, _ set: UInt8) -> String {
        "\u{1B}" + ["(", ")", "*", "+"][index] + String(UnicodeScalar(set))
    }

    var sequence: String {
        sets.indices.map { Self.designation($0, sets[$0]) }.joined() + ["\u{0F}", "\u{0E}", "\u{1B}n", "\u{1B}o"][level]
    }
}

/// The parts of a `CSI` sequence that may matter here.
private struct CSI {
    let prefix: String
    let intermediates: String
    let final: Character
    let numbers: [Int]

    /// Colors and cursor moves are most of the output, and end here.
    private static let finals = Set("hlsuqpr".utf8)
    /// The engine drops a sequence with more, and stops counting at the other.
    private static let maximumNumbers = 24, maximumNumber = 65_535

    init?(_ sequence: ArraySlice<UInt8>) {
        guard let last = sequence.last, Self.finals.contains(last), sequence.starts(with: [0x1B, UInt8(ascii: "[")]) else { return nil }
        var prefix = "", intermediates = "", numbers = [0]
        for byte in sequence.dropFirst(2).dropLast() {
            switch byte {
            case 0x30...0x39 where intermediates.isEmpty:
                numbers[numbers.count - 1] = min(numbers[numbers.count - 1] * 10 + Int(byte - 0x30), Self.maximumNumber)
            // To the engine, a colon separates as much as a semicolon, and a missing number is zero.
            case 0x3A...0x3B where intermediates.isEmpty: numbers.append(0)
            case 0x3C...0x3F where numbers == [0]: prefix.unicodeScalars.append(UnicodeScalar(byte))
            case 0x20...0x2F: intermediates.unicodeScalars.append(UnicodeScalar(byte))
            default: return nil
            }
        }
        guard numbers.count <= Self.maximumNumbers else { return nil }
        self.prefix = prefix
        self.intermediates = intermediates
        self.numbers = numbers
        final = Character(UnicodeScalar(last))
    }
}
