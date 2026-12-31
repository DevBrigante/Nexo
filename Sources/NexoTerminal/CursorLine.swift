import SwiftTerm

/// What the service and the window need from the engine in the same way, so both copies of a terminal stay equal.
extension Terminal {
    /// The line is full, and the next character wraps first. SwiftTerm keeps this in an internal field, and the cursor
    /// position is the same with or without it.
    public var pendingWrap: Bool { bufferField("pendingWrap") ?? false }

    /// The line at the top of the screen, whatever part of the history is in view, for `getScrollInvariantLine`.
    public var screenTop: Int { buffer.totalLinesTrimmed + (bufferField("_yBase") ?? buffer.yDisp) }

    /// Something was written, even if the cursor is back in the first cell. For a terminal that has just opened.
    public var hasOutput: Bool {
        getCursorLocation() != (0, 0) || screenTop > 0 || firstBlankRow(after: screenTop) > 0
    }

    private func bufferField<Value>(_ name: String) -> Value? {
        Mirror(reflecting: buffer).descendant(name) as? Value
    }

    /// Wraps all the text to this width, and takes away the rows that a lower height no longer has. More rows are left for a
    /// `resize` right after.
    ///
    /// The width comes first, because it changes how many rows the text takes. `resize` drops the rows below the cursor before
    /// it wraps, whatever they have.
    public func changeWidth(columns: Int, rows: Int) {
        guard columns != cols, !isCurrentBufferAlternate else { return }
        wrapCursorLine(columns: columns)
        guard rows < self.rows else { return }
        resize(cols: columns, rows: self.rows)
        removeRows(downTo: rows)
    }

    /// On its own, `resize` cuts the line of the cursor, because a line editor writes it again. The text of a program that
    /// only waits would be lost. Here the cursor stays on a blank line meanwhile, and then goes back to the same character.
    ///
    /// Where the program does edit the line, `resize` is right: to write it again, it goes up as many rows as there were.
    /// Bracketed paste tells them apart: zsh, fish and the current bash ask for it only while someone edits the line.
    private func wrapCursorLine(columns: Int) {
        guard !bracketedPasteMode else { return }
        let cursor = screenTop + buffer.y
        var start = cursor
        while line(start)?.isWrapped == true, line(start - 1) != nil { start -= 1 }
        let before = paragraph(from: start), lengths = Self.lengths(before)
        guard let first = before.first, before.count > 1 || first.getTrimmedLength() > columns else { return }
        // In characters of the paragraph, as if it were a single line.
        var place = lengths[..<(cursor - start)].reduce(0, +) + buffer.x + (pendingWrap ? 1 : 0)

        var blank = firstBlankRow(after: start + before.count)
        let rows = rows, needsRow = blank == rows
        if needsRow {
            // With the cursor at the top, the new row comes in below, and not from the history. A single row is also the
            // last one, so it takes two.
            if rows == 1 { resize(cols: cols, rows: 2) }
            buffer.y = 0
            resize(cols: cols, rows: self.rows + 1)
            blank = self.rows - 1
        }
        buffer.y = blank
        let isNarrower = columns < cols, firstShown = line(screenTop)
        resize(cols: columns, rows: self.rows)
        if isNarrower, !needsRow, buffer.y == rows - 1, line(screenTop) !== firstShown,
            !buffer.hasSavedPosition || buffer.savedY < rows - 1 {
            // Text went up to the history while the cursor held the last row, which is free again. It is not when a program
            // saved the position there.
            bringHistoryDown(1)
        }

        // The engine moves the lines, and the first one of a paragraph is still the same object.
        let top = screenTop
        var found = top + self.rows - 1
        while let line = line(found), line !== first { found -= 1 }
        if line(found) == nil {
            // The history had no room for the start of the paragraph.
            found = buffer.totalLinesTrimmed
            place -= lengths.reduce(0, +) - Self.lengths(paragraph(from: found)).reduce(0, +)
        }
        place = max(place, 0)
        let after = Self.lengths(paragraph(from: found))
        for length in after.dropLast() {
            guard place >= length else { break }
            place -= length
            found += 1
        }
        // The paragraph may start in the history, and its text moves between rows. The cursor only leaves the screen when no
        // blank row is left for its line.
        bringHistoryDown(min(screenTop - found, rows - firstBlankRow(after: screenTop)))
        buffer.y = min(max(found - screenTop, 0), self.rows - 1)
        buffer.x = min(place, columns - 1)
        if place >= columns { fillLastColumn() }
        if needsRow { removeRows(downTo: rows) }
    }

    /// Fewer rows drop those below the cursor, whatever they have. Text there goes up to the history instead.
    private func removeRows(downTo rows: Int) {
        let row = buffer.y, end = firstBlankRow(after: screenTop)
        guard end > rows, row < end - 1 else { return resize(cols: cols, rows: rows) }
        let wraps = pendingWrap
        buffer.y = end - 1
        resize(cols: cols, rows: rows)
        buffer.y = max(row - (end - rows), 0)
        if wraps { fillLastColumn() }
    }

    private func line(_ index: Int) -> BufferLine? { getScrollInvariantLine(row: index) }

    /// The lines from here on that the engine wrapped by itself.
    private func paragraph(from start: Int) -> [BufferLine] {
        guard let first = line(start) else { return [] }
        return [first] + (start + 1..<screenTop + rows).lazy.map { self.line($0) }.prefix { $0?.isWrapped == true }.compactMap(\.self)
    }

    /// How much of the text is in each line, as the engine counts it to wrap: a wide character that did not fit in the last
    /// column leaves it empty, with or without a background.
    private static func lengths(_ paragraph: [BufferLine]) -> [Int] {
        paragraph.indices.map { index in
            let line = paragraph[index], last = line.count - 1
            guard index < paragraph.count - 1 else { return line.getTrimmedLength() }
            let isLeftEmpty = line[last].getCharacter() == "\0" && line.getWidth(index: last) == 1
            return isLeftEmpty && paragraph[index + 1].getWidth(index: 0) == 2 ? last : line.count
        }
    }

    /// The first row with nothing else until the end of the screen, or `rows` when there is none.
    private func firstBlankRow(after end: Int) -> Int {
        var row = rows
        while screenTop + row > end, line(screenTop + row - 1)?.hasAnyContent() == false { row -= 1 }
        return row
    }

    /// The last lines of the history take the place of as many blank rows at the end of the screen. One row less drops a blank
    /// one, and one more, with the cursor at the end, brings a line back.
    private func bringHistoryDown(_ count: Int) {
        let rows = rows, fewer = max(rows - count, 1)
        guard fewer < rows else { return }
        buffer.y = 0
        resize(cols: cols, rows: fewer)
        buffer.y = fewer - 1
        resize(cols: cols, rows: rows)
    }

    /// Only writing there makes the wrap pending. What was in the cells comes back.
    private func fillLastColumn() {
        guard let line = line(screenTop + buffer.y) else { return }
        let cells = (max(line.count - 2, 0)..<line.count).map { ($0, line[$0]) }
        feed(text: " ")
        for (column, cell) in cells { line[column] = cell }
    }
}
