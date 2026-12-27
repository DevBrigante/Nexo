/// Keeps the text of a single terminal cell small.
///
/// Marks such as accents join the character before the cursor, and the engine accepts them without end, keeping a copy
/// of every step: a few KB of output would take GBs and hold the service. What counts is the size the cell has in the
/// engine, and not how many marks went by, because the cursor can come back to the same cell in many ways.
public struct CellTextLimit: Sendable {
    /// In Unicode scalars. The longest emoji and the most accented scripts take about ten.
    public static let limit = 32

    private enum State {
        case unknown
        /// The cell before the cursor has at most this many.
        case atMost(Int)
        /// Only text that starts another cell passes.
        case full
    }

    private var state = State.unknown

    public init() {}

    /// Something other than text reached the engine: the cursor may be on another cell.
    public mutating func cursorMayHaveMoved() {
        state = .unknown
    }

    /// Delivers the text without what does not fit in its cell. `cellSize` measures the cell before the cursor, always
    /// after everything before that point was delivered.
    ///
    /// After a full cell, everything outside ASCII is lost up to the next ASCII character, control or sequence: only
    /// the engine knows whether a character joins the previous one.
    public mutating func pass(
        _ text: ArraySlice<UInt8>, cellSize: () -> Int, deliver: (ArraySlice<UInt8>) -> Void
    ) {
        var start = text.startIndex
        var i = start
        func deliverPending() {
            if start < i { deliver(text[start..<i]) }
            start = i
        }

        while i < text.endIndex {
            if text[i] < 0x80 {
                while i < text.endIndex, text[i] < 0x80 { i += 1 }
                // ASCII always starts a cell. A control may move the cursor.
                let last = text[i - 1]
                state = last < 0x20 || last == 0x7F ? .unknown : .atMost(1)
                continue
            }
            if needsMeasure {
                deliverPending()
                let size = cellSize()
                state = size < Self.limit ? .atMost(size) : .full
            }
            let end = Self.endOfCharacter(in: text, from: i)
            if case .atMost(let size) = state {
                state = .atMost(size + 1)
                i = end
            } else {
                deliverPending()
                i = end
                start = end
            }
        }
        deliverPending()
    }

    private var needsMeasure: Bool {
        switch state {
        case .unknown: true
        case .atMost(let size): size >= Self.limit
        case .full: false
        }
    }

    /// Broken UTF-8 counts by the piece, which is never more than what the engine makes of it.
    private static func endOfCharacter(in text: ArraySlice<UInt8>, from start: Int) -> Int {
        let lead = text[start]
        let size = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
        var end = start + 1
        while end < text.endIndex, end - start < size, text[end] & 0xC0 == 0x80 { end += 1 }
        return end
    }

    /// The size of the cell the next mark would join: the last one written, or its first half if it is wide. With a
    /// pending wrap that is the cell under the cursor, and otherwise the one before it.
    ///
    /// `pendingWrap` is slow to find out, and is asked only when the answer changes something.
    public static func cellSize(
        cursor: Int, columns: Int, isSecondHalf: (Int) -> Bool, size: (Int) -> Int, pendingWrap: () -> Bool
    ) -> Int {
        func measure(_ column: Int) -> Int {
            guard column >= 0, columns > 0 else { return 0 }
            var column = min(column, columns - 1)
            while column > 0, isSecondHalf(column) { column -= 1 }
            return size(column)
        }
        let before = measure(cursor - 1), under = measure(cursor)
        guard max(before, under) >= limit else { return max(before, under) }
        return pendingWrap() ? under : before
    }
}

public extension ArraySlice<UInt8> {
    /// How output goes to the engine: when it ends in a character of several bytes, the last byte goes on its own.
    ///
    /// The engine has a shortcut for a character on its own, and there it does not notice that the cursor stopped after
    /// it. An emoji cut between two of its parts would stay in two cells.
    var piecesForEngine: [ArraySlice<UInt8>] {
        guard count > 1, let last, last >= 0x80 else { return [self] }
        return [dropLast(), suffix(1)]
    }
}
