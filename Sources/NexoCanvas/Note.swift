import Foundation

/// What the person wrote on the canvas. It is one text whatever its kind, so going from one kind to another loses nothing.
/// The first line is the title, and in a list of tasks each one of the others is a task.
public struct Note: Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case text, tasks, reminder
    }

    /// In UTF-8.
    public static let byteLimit = 256 * 1024

    public let id: UUID
    public var kind: Kind
    public private(set) var text: String
    /// The lines of `text` that are done, also while it does not show as a list. Never the title.
    public private(set) var done: Set<Int>
    public var reminder: NoteReminder?

    public init(id: UUID, kind: Kind = .text, text: String = "", done: Set<Int> = [], reminder: NoteReminder? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.done = done
        self.reminder = reminder
        if !done.isEmpty { self.done = Self.tasks(done, in: lines) }
    }

    /// With nothing to keep.
    public var isBlank: Bool { text.allSatisfy(\.isWhitespace) && reminder == nil }

    /// Always one line, without what surrounds it. Empty when nothing was written there. It is as the person wrote it: whoever
    /// shows it out of the note cleans it, as any other name.
    public var title: String { text.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces) }

    /// There is always the one of the title.
    public var lines: [Substring] { text.split(separator: "\n", omittingEmptySubsequences: false) }

    // MARK: Writing

    /// These letters took the place of `range`, in UTF-16, of the text that was there.
    public struct Edit: Equatable, Sendable {
        public let range: NSRange
        public let letters: String

        public init(_ range: NSRange, _ letters: String) {
            self.range = range
            self.letters = letters
        }
    }

    /// A line that did not change keeps its mark, wherever it is now, and one that was rewritten keeps it too. In one that was
    /// emptied the next thing written is another task. Only `edits`, all of them of the text before, tell apart two lines that
    /// say the same. Without them, or if they lead to something else, the two texts are compared.
    public mutating func write(_ new: String, edits: [Edit] = []) {
        guard new != text else { return }
        defer { text = new }
        guard !done.isEmpty else { return }
        done = Self.tasks(moved(by: edits, to: new) ?? compared(with: new), in: Self.lines(of: new))
    }

    private struct Line {
        var text: Substring
        var isDone = false
    }

    private func moved(by edits: [Edit], to new: String) -> Set<Int>? {
        guard !edits.isEmpty else { return nil }
        var result: [Line] = [], starts: [Int] = [], length = 0
        for (i, line) in lines.enumerated() {
            result.append(Line(text: line, isDone: done.contains(i)))
            starts.append(length)
            length += line.utf16.count + 1
        }
        func line(at place: Int) -> Int {
            var low = 0, high = starts.count
            while low + 1 < high {
                let middle = (low + high) / 2
                if starts[middle] <= place { low = middle } else { high = middle }
            }
            return low
        }
        // From the end, so that the places of the ones to come stay where they are.
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            let start = edit.range.location
            guard (0..<length).contains(start), (0..<length - start).contains(edit.range.length) else { return nil }
            let end = start + edit.range.length
            let first = line(at: start), last = line(at: end)
            guard last < result.count else { return nil }
            let head = Substring(result[first].text.utf16.prefix(start - starts[first]))
            let tail = Substring(result[last].text.utf16.dropFirst(end - starts[last]))
            result.replaceSubrange(first...last, with: Self.lines(
                of: edit.letters, after: head, before: tail, wasDone: (result[first].isDone, result[last].isDone),
                inOneLine: first == last
            ))
        }
        guard result.map(\.text).joined(separator: "\n") == new else { return nil }
        return Set(result.indices.filter { result[$0].isDone })
    }

    /// The lines where these letters went, with what was left of the first and of the last one that they touched. A mark goes
    /// with what was left of its line, and in two lines that became one the first says.
    private static func lines(
        of letters: String, after head: Substring, before tail: Substring, wasDone: (first: Bool, last: Bool), inOneLine: Bool
    ) -> [Line] {
        var new = lines(of: letters).map { Line(text: $0) }
        let end = new.count - 1, hasHead = !head.allSatisfy(\.isWhitespace), hasTail = !tail.allSatisfy(\.isWhitespace)
        if inOneLine, end == 0 || hasHead {
            new[0].isDone = wasDone.first
        } else {
            if hasTail { new[end].isDone = wasDone.last }
            if hasHead { new[0].isDone = wasDone.first }
        }
        new[0].text = head + new[0].text
        new[end].text += tail
        return new
    }

    private func compared(with new: String) -> Set<Int> {
        let before = Array(lines.dropFirst()), after = Array(Self.lines(of: new).dropFirst())
        let shortest = min(before.count, after.count)
        var start = 0, end = 0
        while start < shortest, before[start] == after[start] { start += 1 }
        while end < shortest - start, before[before.count - 1 - end] == after[after.count - 1 - end] { end += 1 }
        let shift = after.count - before.count, lastRewritten = after.count - end
        // Counting from the title, which is line 0.
        return Set(done.compactMap { line in
            let i = line - 1
            if i < start { return line }
            if i >= before.count - end { return line + shift }
            return i < lastRewritten ? line : nil
        })
    }

    private static func lines(of text: String) -> [Substring] { text.split(separator: "\n", omittingEmptySubsequences: false) }

    /// Whether the text may become this one: growing past the limit it may not, and nothing is ever cut.
    public func accepts(_ new: String) -> Bool { new.utf8.count <= max(Self.byteLimit, text.utf8.count) }

    // MARK: Tasks

    /// An empty line is not a task yet.
    public func isTask(_ line: Int) -> Bool {
        !Self.tasks([line], in: lines).isEmpty
    }

    private static func tasks(_ marks: Set<Int>, in lines: [Substring]) -> Set<Int> {
        marks.filter { $0 > 0 && $0 < lines.count && !lines[$0].allSatisfy(\.isWhitespace) }
    }

    /// `true` if it was there to be marked.
    @discardableResult
    public mutating func setDone(_ isDone: Bool, line: Int) -> Bool {
        guard isTask(line) else { return false }
        if isDone { done.insert(line) } else { done.remove(line) }
        return true
    }

    /// The marks as they were, for who takes a change back.
    public mutating func restoreDone(_ marks: Set<Int>) { done = Self.tasks(marks, in: lines) }

    public var progress: (done: Int, total: Int) {
        var count = (done: 0, total: 0)
        for (i, line) in lines.enumerated() where i > 0 && !line.allSatisfy(\.isWhitespace) {
            count.total += 1
            if done.contains(i) { count.done += 1 }
        }
        return count
    }

    // MARK: Text from outside

    /// Only letters and lines. What is pasted may bring other line endings, and characters that show nothing.
    public static func clean(_ text: String) -> String {
        let lines = text.replacing("\r\n", with: "\n")
        var result = String.UnicodeScalarView()
        for scalar in lines.unicodeScalars {
            switch scalar {
            case "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}": result.append("\n")
            case "\n", "\t": result.append(scalar)
            // Where a picture would go.
            case "\u{FFFC}", "\u{FEFF}": break
            default: if scalar.properties.generalCategory != .control { result.append(scalar) }
            }
        }
        return String(result)
    }
}

/// An address somebody wrote in a note. Only of the web, and only when the text is all there is to know about where it goes.
public struct NoteLink: Equatable, Sendable {
    public let range: Range<String.Index>
    public let url: URL

    /// In UTF-8. Nobody reads one longer than this, to know where it goes.
    static let byteLimit = 8 * 1024

    /// Goes through the text once, whatever is in it: this runs with each letter that the person writes.
    public static func all(in text: String) -> [NoteLink] {
        guard text.contains("://") else { return [] }
        let scalars = text.unicodeScalars
        var links: [NoteLink] = [], place = scalars.startIndex
        // One of these changes how all that comes after it in the line reads.
        var isLineClear = true
        while place < scalars.endIndex {
            guard let address = afterScheme(in: scalars[place...]) else {
                let scalar = scalars[place]
                if scalar == "\n" { isLineClear = true } else if isUnseen(scalar) { isLineClear = false }
                scalars.formIndex(after: &place)
                continue
            }
            let start = place
            place = scalars[address...].firstIndex(where: endsAddress) ?? scalars.endIndex
            isLineClear = isLineClear && !scalars[start..<place].contains(where: isUnseen)
            if isLineClear, let link = link(in: text, start..<place) { links.append(link) }
        }
        return links
    }

    /// It takes no place, or changes the direction of the others. A tab is a space, and the sign that makes an emoji of a letter
    /// is part of it.
    private static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\t" || scalar == "\u{FE0F}" { return false }
        return [.format, .control].contains(scalar.properties.generalCategory) || scalar.properties.isDefaultIgnorableCodePoint
    }

    /// Letters that are read from the right, which move the rest of an address around.
    private static func isFromRight(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }

    private static func afterScheme(in text: Substring.UnicodeScalarView) -> String.Index? {
        var rest = text
        for letter in "http".unicodeScalars where rest.popFirst()?.properties.lowercaseMapping != String(letter) { return nil }
        if rest.first == "s" || rest.first == "S" { rest.removeFirst() }
        for sign in "://".unicodeScalars where rest.popFirst() != sign { return nil }
        return rest.startIndex
    }

    private static func endsAddress(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || ["<", ">", "\"", "“", "”"].contains(scalar)
    }

    private static func link(in text: String, _ whole: Range<String.Index>) -> NoteLink? {
        let scalars = text.unicodeScalars, opens = scalars[whole].contains("(")
        var end = whole.upperBound
        // A sentence may end right after it.
        while end > whole.lowerBound {
            let last = scalars.index(before: end), sign = scalars[last]
            guard ".,;:!?'…".unicodeScalars.contains(sign) || (sign == ")" && !opens) else { break }
            end = last
        }
        let range = whole.lowerBound..<end, address = String(scalars[range])
        guard address.utf8.count <= byteLimit,
              !address.unicodeScalars.contains(where: { isFromRight($0) || $0 == "\u{FE0F}" }),
              let url = URL(string: address), let host = url.host(), !host.isEmpty,
              // What comes before an @ looks like the site, and is not.
              url.user() == nil, url.password() == nil
        else { return nil }
        return NoteLink(range: range, url: url)
    }
}
