import Foundation
import NexoProtocol

/// The places in conflict of one file, found by the marks that Git left in it.
///
/// What is in the file may look like a mark, so nothing is taken for one because of how it looks: with a side chosen, line by
/// line, the parts have to give every byte of what Git itself gives with that side. Otherwise there are no regions.
struct ConflictRegions {
    /// Lines of the file with the marks.
    enum Part: Equatable {
        case common(Range<Int>)
        case conflict(target: Range<Int>, source: Range<Int>)
    }

    private let marked: FileLines
    private let target: FileLines
    private let source: FileLines
    let parts: [Part]

    /// `nil` when it is not a text within `ConflictLimits`, or when the parts are not certain. `target` and `source` are what
    /// Git gives with each side, and the commits are how it calls them in the marks.
    init?(marked: Data, target: Data, source: Data, targetCommit: String, sourceCommit: String) {
        guard let target = FileLines(text: target), let source = FileLines(text: source) else { return nil }
        let marked = FileLines(marked), start = Array(targetCommit.utf8), end = Array(sourceCommit.utf8)
        // What is written would have a mark of this same merge.
        for side in [target, source] {
            guard !side.lines.indices.contains(where: { side.mark("<", start, $0) != nil || side.mark(">", end, $0) != nil })
            else { return nil }
        }
        // Of the lines looked at more than once, that only a file made for it has.
        var budget = 8 * ConflictLimits.textLines
        var parts: [Part] = [], i = 0, t = 0, s = 0
        while i < marked.lines.count {
            guard let size = marked.mark("<", start, i) else {
                guard marked.isEqual(i, target, t), marked.isEqual(i, source, s) else { return nil }
                if case .common(let lines)? = parts.last, lines.upperBound == i {
                    parts[parts.count - 1] = .common(lines.lowerBound..<(i + 1))
                } else {
                    parts.append(.common(i..<(i + 1)))
                }
                (i, t, s) = (i + 1, t + 1, s + 1)
                continue
            }
            guard let last = marked.lines.indices[(i + 1)...].first(where: { marked.mark(">", end, $0) == size }) else { return nil }
            var middle: Int?
            for j in (i + 1)..<last where marked.isMiddle(j, size) {
                guard marked.areEqual((i + 1)..<j, target, t, &budget), marked.areEqual((j + 1)..<last, source, s, &budget) else { continue }
                // Two ways of telling the sides, and Git does not say which one is it.
                guard middle == nil else { return nil }
                middle = j
            }
            guard budget > 0, let middle else { return nil }
            parts.append(.conflict(target: (i + 1)..<middle, source: (middle + 1)..<last))
            (i, t, s) = (last + 1, t + middle - i - 1, s + last - middle - 1)
        }
        guard t == target.lines.count, s == source.lines.count, parts.contains(where: { if case .conflict = $0 { true } else { false } })
        else { return nil }
        self.marked = marked
        self.target = target
        self.source = source
        self.parts = parts
    }

    /// `nil` when it does not fit in an answer.
    var text: ConflictText? {
        let segments = parts.map { part -> ConflictSegment in
            switch part {
            case .common(let lines): return .common(marked.shown(lines))
            case .conflict(let target, let source):
                let sides = (marked.shown(target), marked.shown(source))
                // The person would see the same thing twice.
                guard sides.0 == sides.1, !marked.areSame(target, source) else { return .conflict(target: sides.0, source: sides.1) }
                return .conflict(target: marked.shown(target, everything: true), source: marked.shown(source, everything: true))
            }
        }
        let text = ConflictText(
            segments: segments, targetEndsWithoutNewline: target.endsWithoutNewline, sourceEndsWithoutNewline: source.endsWithoutNewline
        )
        return text.isWithinLimits ? text : nil
    }

    /// Of a file that one of the sides took away, and the other left like this.
    static func text(ofDeletion kind: ConflictFile.Kind, left: Data) -> ConflictText? {
        guard let left = FileLines(text: left) else { return nil }
        let lines = left.shown(0..<left.lines.count), isOfTarget = kind == .deletedInSource
        let text = ConflictText(
            segments: [.conflict(target: isOfTarget ? lines : [], source: isOfTarget ? [] : lines)],
            targetEndsWithoutNewline: isOfTarget && left.endsWithoutNewline,
            sourceEndsWithoutNewline: !isOfTarget && left.endsWithoutNewline
        )
        return text.isWithinLimits ? text : nil
    }
}

/// The bytes of a file by lines, each one with its line break.
private struct FileLines {
    private static let newline = UInt8(ascii: "\n"), carriage = UInt8(ascii: "\r")

    let bytes: [UInt8]
    let lines: [Range<Int>]

    init(_ data: Data) {
        let bytes = Array(data)
        var lines: [Range<Int>] = []
        bytes.withUnsafeBufferPointer { all in
            var start = 0
            while start < all.count {
                let left = all.count - start, found = memchr(all.baseAddress! + start, Int32(Self.newline), left)
                let end = found.map { all.baseAddress!.distance(to: $0.assumingMemoryBound(to: UInt8.self)) + 1 } ?? all.count
                lines.append(start..<end)
                start = end
            }
        }
        (self.bytes, self.lines) = (bytes, lines)
    }

    /// Of one that a person may read, and that is within `ConflictLimits`.
    init?(text data: Data) {
        guard data.count <= ConflictLimits.versionBytes, !data.contains(0), String(validating: data, as: UTF8.self) != nil else { return nil }
        self.init(data)
        guard lines.count <= ConflictLimits.versionLines else { return nil }
    }

    var endsWithoutNewline: Bool { !bytes.isEmpty && bytes.last != Self.newline }

    private func content(_ i: Int) -> Range<Int> {
        var line = lines[i]
        if !line.isEmpty, bytes[line.upperBound - 1] == Self.newline { line = line.lowerBound..<(line.upperBound - 1) }
        return line
    }

    // MARK: Marks

    /// The size of the mark. After it comes the name of the side, and the one of the file when the sides call it by two.
    func mark(_ sign: Unicode.Scalar, _ name: [UInt8], _ i: Int) -> Int? {
        let line = lines[i], sign = UInt8(ascii: sign)
        guard bytes[line.lowerBound] == sign else { return nil }
        let rest = bytes[line].drop { $0 == sign }, size = rest.startIndex - line.lowerBound
        guard rest.first == UInt8(ascii: " "), rest.dropFirst().starts(with: name), let next = rest.dropFirst(name.count + 1).first,
              [Self.newline, Self.carriage, UInt8(ascii: ":")].contains(next) else { return nil }
        return size
    }

    func isMiddle(_ i: Int, _ size: Int) -> Bool {
        let line = lines[i]
        guard bytes[line.lowerBound] == UInt8(ascii: "="), 1...2 ~= line.count - size else { return false }
        let end = bytes[(line.lowerBound + size)...].prefix(line.count - size)
        return bytes[line].prefix(size).allSatisfy { $0 == UInt8(ascii: "=") }
            && (end.elementsEqual([Self.newline]) || end.elementsEqual([Self.carriage, Self.newline]))
    }

    // MARK: Comparing

    func isEqual(_ i: Int, _ other: FileLines, _ j: Int) -> Bool {
        j < other.lines.count && isEqual(lines[i], other, other.lines[j])
    }

    private func isEqual(_ one: Range<Int>, _ other: FileLines, _ two: Range<Int>) -> Bool {
        guard one.count == two.count else { return false }
        return bytes.withUnsafeBufferPointer { a in
            other.bytes.withUnsafeBufferPointer { b in
                one.isEmpty || memcmp(a.baseAddress! + one.lowerBound, b.baseAddress! + two.lowerBound, one.count) == 0
            }
        }
    }

    /// Whether these lines are the ones of a side from `start` on. Git needs the mark after them in a line of its own: to the
    /// last one of a file that ends in the middle of a line, and only to that, it adds a line break.
    func areEqual(_ range: Range<Int>, _ side: FileLines, _ start: Int, _ budget: inout Int) -> Bool {
        guard start + range.count <= side.lines.count else { return false }
        for (i, j) in zip(range, start...) {
            budget -= 1
            guard budget > 0 else { return false }
            if isEqual(i, side, j) { continue }
            guard j == side.lines.count - 1, side.endsWithoutNewline else { return false }
            let line = lines[i], end = side.lines[j]
            let added: [UInt8] = line.count == end.count + 1 ? [Self.newline] : [Self.carriage, Self.newline]
            guard line.count == end.count + added.count, bytes[line].suffix(added.count).elementsEqual(added),
                  isEqual(line.lowerBound..<(line.upperBound - added.count), side, end) else { return false }
        }
        return true
    }

    func areSame(_ one: Range<Int>, _ two: Range<Int>) -> Bool {
        one.count == two.count && zip(one, two).allSatisfy { isEqual(lines[$0], self, lines[$1]) }
    }

    // MARK: Showing

    /// Without the line breaks, and as `DiffLine`. With `everything`, what is not seen in a line gets a sign in its place.
    func shown(_ range: Range<Int>, everything: Bool = false) -> [String] {
        range.map { i in
            var line = bytes[content(i)]
            if !everything, line.last == Self.carriage { line = line.dropLast() }
            // Most of them, and the rest takes much longer.
            if line.allSatisfy({ 0x20...0x7E ~= $0 }) { return String(decoding: line, as: UTF8.self) }
            let text = String(decoding: line, as: UTF8.self)
            guard everything else { return WorktreeComparison.sanitizeLine(text, maxLength: .max).text }
            var signs = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                switch scalar.properties.generalCategory {
                // Unicode has a picture for each of the first ones.
                case .control where scalar.value < 0x20: signs.append(Unicode.Scalar(0x2400 + scalar.value) ?? "\u{FFFD}")
                case .control, .format, .lineSeparator, .paragraphSeparator: signs.append("\u{FFFD}")
                default: signs.append(scalar)
                }
            }
            return String(signs)
        }
    }
}
