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

    /// Without what surrounds it. Empty when nothing was written on the first line.
    public var title: String { String(lines[0]).trimmingCharacters(in: .whitespaces) }

    /// There is always the one of the title.
    public var lines: [Substring] { text.split(separator: "\n", omittingEmptySubsequences: false) }

    // MARK: Writing

    /// A line that did not change keeps its mark, wherever it is now, and one that was rewritten keeps it too. In one that was
    /// emptied the next thing written is another task.
    public mutating func write(_ new: String) {
        guard new != text else { return }
        defer { text = new }
        guard !done.isEmpty else { return }
        let written = Self.lines(of: new), before = Array(lines.dropFirst()), after = Array(written.dropFirst())
        let shortest = min(before.count, after.count)
        var start = 0, end = 0
        while start < shortest, before[start] == after[start] { start += 1 }
        while end < shortest - start, before[before.count - 1 - end] == after[after.count - 1 - end] { end += 1 }
        let shift = after.count - before.count, lastRewritten = after.count - end
        // Counting from the title, which is line 0.
        done = Self.tasks(Set(done.compactMap { line in
            let i = line - 1
            if i < start { return line }
            if i >= before.count - end { return line + shift }
            return i < lastRewritten ? line : nil
        }), in: written)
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
        while place < scalars.endIndex {
            guard let address = afterScheme(in: scalars[place...]) else {
                scalars.formIndex(after: &place)
                continue
            }
            let start = place
            place = scalars[address...].firstIndex(where: endsAddress) ?? scalars.endIndex
            if let link = link(in: text, start..<place) { links.append(link) }
        }
        return links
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
              // One of these changes how the rest reads.
              address.unicodeScalars.allSatisfy({ ![.format, .control].contains($0.properties.generalCategory) }),
              let url = URL(string: address), let host = url.host(), !host.isEmpty,
              // What comes before an @ looks like the site, and is not.
              url.user() == nil, url.password() == nil
        else { return nil }
        return NoteLink(range: range, url: url)
    }
}
