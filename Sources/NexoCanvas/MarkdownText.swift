import Foundation

/// The text of a file, to read and write as lines, and how its bytes are around that. What the person does not change goes
/// back as it was: the mark at the start, how each line ends, and any letter that Nexo would write in another way.
public struct MarkdownText: Equatable, Sendable {
    /// What fits in a file that Nexo changes, in bytes.
    public static let byteLimit = 1024 * 1024

    /// With `\n` between the lines, whatever the file has there.
    public private(set) var text: String
    private var hasMark = false
    private var ends = Ends.all(.lf)

    private enum End: Equatable, Sendable {
        case lf, crlf, cr

        var bytes: [UInt8] {
            switch self {
            case .lf: [0x0A]
            case .crlf: [0x0D, 0x0A]
            case .cr: [0x0D]
            }
        }
    }

    private enum Ends: Equatable, Sendable {
        case all(End)
        /// Of each break in the text.
        case each([End])
    }

    private static let mark: [UInt8] = [0xEF, 0xBB, 0xBF]

    public init(_ text: String) { self.text = text }

    /// `nil` when it is not text in UTF-8. Something with a zero in it is of a program, and not of who writes.
    public init?(_ data: Data) {
        guard !data.contains(0) else { return nil }
        hasMark = data.starts(with: Self.mark)
        var bytes: [UInt8] = [], ends: [End] = []
        bytes.reserveCapacity(data.count)
        var isAfterCR = false
        for byte in data.dropFirst(hasMark ? Self.mark.count : 0) {
            if byte == 0x0A, isAfterCR {
                ends[ends.count - 1] = .crlf
            } else if byte == 0x0A || byte == 0x0D {
                ends.append(byte == 0x0A ? .lf : .cr)
                bytes.append(0x0A)
            } else {
                bytes.append(byte)
            }
            isAfterCR = byte == 0x0D
        }
        guard let text = String(validating: bytes, as: UTF8.self) else { return nil }
        self.text = text
        self.ends = Self.shortest(ends, or: .lf)
    }

    public var data: Data {
        var data = Data(hasMark ? Self.mark : [])
        data.reserveCapacity(byteCount)
        if ends == .all(.lf) {
            data.append(contentsOf: text.utf8)
        } else {
            var line = 0
            for byte in text.utf8 {
                guard byte == 0x0A else {
                    data.append(byte)
                    continue
                }
                data.append(contentsOf: end(line).bytes)
                line += 1
            }
        }
        return data
    }

    public var byteCount: Int {
        let extra = switch ends {
        case .all(.crlf): text.utf8.count { $0 == 0x0A }
        case .all: 0
        case .each(let ends): ends.count { $0 == .crlf }
        }
        return (hasMark ? Self.mark.count : 0) + text.utf8.count + extra
    }

    /// The bytes are what counts: two letters that look the same may not be, and with a single line it does not matter how one
    /// would end.
    public static func == (a: Self, b: Self) -> Bool {
        a.hasMark == b.hasMark && a.text.utf8.elementsEqual(b.text.utf8) && (a.ends == b.ends || !a.text.utf8.contains(0x0A))
    }

    // MARK: Writing

    /// Growing past the limit it may not, and nothing is ever cut.
    public func accepts(_ new: String) -> Bool {
        var after = self
        after.write(new)
        return after.byteCount <= max(Self.byteLimit, byteCount)
    }

    /// `edits` are all of the text before. Without them, or if they lead to something else, the two texts are compared. A new
    /// line ends as the one it came out of.
    public mutating func write(_ new: String, edits: [Note.Edit] = []) {
        defer { text = new }
        guard case .each(let old) = ends else { return }
        let count = new.utf8.count { $0 == 0x0A }
        let moved = moved(old, by: edits)
        let after = moved?.count == count ? moved ?? [] : compared(old, with: new)
        ends = Self.shortest(Self.apart(after, in: new), or: old.first ?? .lf)
    }

    /// With nothing left in the line between them, a CR and an LF would be read as a single break, and that line would be gone.
    private static func apart(_ ends: [End], in text: String) -> [End] {
        var ends = ends, line = 0, isEmpty = false
        for byte in text.utf8 {
            if byte == 0x0A {
                if isEmpty, ends[line] == .lf, ends[line - 1] == .cr { ends[line - 1] = .crlf }
                line += 1
            }
            isEmpty = byte == 0x0A
        }
        return ends
    }

    private func moved(_ old: [End], by edits: [Note.Edit]) -> [End]? {
        guard !edits.isEmpty else { return nil }
        var breaks: [Int] = [], length = 0
        for unit in text.utf16 {
            if unit == 0x0A { breaks.append(length) }
            length += 1
        }
        /// How many breaks come before this place.
        func count(before place: Int) -> Int {
            var low = 0, high = breaks.count
            while low < high {
                let middle = (low + high) / 2
                if breaks[middle] < place { low = middle + 1 } else { high = middle }
            }
            return low
        }
        var result = old
        // From the end, so that the places of the ones to come stay where they are.
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            let start = edit.range.location
            guard (0...length).contains(start), (0...length - start).contains(edit.range.length) else { return nil }
            Self.replace(
                count(before: start)..<count(before: start + edit.range.length), of: &result,
                with: edit.letters.utf8.count { $0 == 0x0A }
            )
        }
        return result
    }

    private func compared(_ old: [End], with new: String) -> [End] {
        let before = text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false)
        let after = new.utf8.split(separator: 0x0A, omittingEmptySubsequences: false)
        let shortest = min(before.count, after.count) - 1
        var start = 0, end = 0
        while start < shortest, before[start].elementsEqual(after[start]) { start += 1 }
        while end < shortest - start, before[before.count - 1 - end].elementsEqual(after[after.count - 1 - end]) { end += 1 }
        var result = old
        Self.replace(start..<old.count - end, of: &result, with: after.count - 1 - end - start)
        return result
    }

    private static func replace(_ range: Range<Int>, of ends: inout [End], with count: Int) {
        // The ones that were there are of the lines that were rewritten.
        let kept = ends[range].prefix(count)
        let last = kept.last ?? (range.upperBound < ends.count ? ends[range.upperBound] : ends.last ?? .lf)
        ends.replaceSubrange(range, with: kept + Array(repeating: last, count: count - kept.count))
    }

    private func end(_ line: Int) -> End {
        switch ends {
        case .all(let end): end
        case .each(let ends): ends[line]
        }
    }

    private static func shortest(_ ends: [End], or other: End) -> Ends {
        let first = ends.first ?? other
        return ends.allSatisfy { $0 == first } ? .all(first) : .each(ends)
    }
}

// MARK: From a note

extension MarkdownText {
    /// What a note of the canvas is as a file. The reminder is not text, and stays in the note.
    public init(_ note: Note) {
        guard note.kind == .tasks else {
            self.init(note.text)
            return
        }
        let lines = note.lines.enumerated().map { i, line in
            note.isTask(i) ? "- [\(note.done.contains(i) ? "x" : " ")] \(line)" : String(line)
        }
        self.init(lines.joined(separator: "\n"))
    }
}
