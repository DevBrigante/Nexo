import Foundation

/// How a line of a Markdown file looks. Its letters stay as they are in the file: nothing is hidden, opened or run.
public enum MarkdownLook: Equatable, Sendable {
    case plain, title, done

    /// `line` is a range of `text`, in UTF-16, with or without the break at its end.
    public init(of line: NSRange, in text: NSString) {
        let end = min(NSMaxRange(line), text.length)
        var place = line.location
        func take(_ letters: String) -> Bool {
            let length = (letters as NSString).length
            guard place + length <= end, text.compare(letters, options: [.caseInsensitive, .literal],
                                                      range: NSRange(location: place, length: length)) == .orderedSame
            else { return false }
            place += length
            return true
        }
        if take("# ") {
            self = .title
            return
        }
        // A task may be inside another one.
        while place < end, [0x20, 0x09].contains(text.character(at: place)) { place += 1 }
        let isItem = take("- ") || take("* ") || take("+ ")
        self = isItem && (take("[x] ") || take("[x]\n") || (take("[x]") && place == end)) ? .done : .plain
    }
}

/// The one part that is not the same in two texts, in UTF-16.
public struct TextChange: Equatable, Sendable {
    public let range: NSRange
    public let letters: String

    /// `nil` when they have the same letters. Two ways of writing the same accent are not the same.
    public init?(from old: String, to new: String) {
        let before = Array(old.utf16), after = Array(new.utf16), shortest = min(before.count, after.count)
        var start = 0, end = 0
        while start < shortest, before[start] == after[start] { start += 1 }
        guard start < before.count || start < after.count else { return nil }
        // No letter is cut in two.
        if start > 0, UTF16.isLeadSurrogate(before[start - 1]) { start -= 1 }
        while end < shortest - start, before[before.count - 1 - end] == after[after.count - 1 - end] { end += 1 }
        if end > 0, UTF16.isTrailSurrogate(before[before.count - end]) { end -= 1 }
        range = NSRange(location: start, length: before.count - start - end)
        letters = String(decoding: after[start..<after.count - end], as: UTF16.self)
    }

    /// Where this place of the old text is in the new one.
    public func moved(_ place: Int) -> Int {
        let length = letters.utf16.count
        if place <= range.location { return place }
        return place >= NSMaxRange(range) ? place + length - range.length : min(place, range.location + length)
    }
}

/// The lines of two texts that the other one does not have, for who compares them. Each text is by itself, and nothing is
/// joined.
public enum LineDifference {
    /// With more than this it would take too long, and only what comes before and after the changes is told apart.
    private static let most = 2000

    public static func between(_ a: String, _ b: String) -> (a: Set<Int>, b: Set<Int>) {
        let before = a.utf8.split(separator: 0x0A, omittingEmptySubsequences: false).map(Array.init)
        let after = b.utf8.split(separator: 0x0A, omittingEmptySubsequences: false).map(Array.init)
        let shortest = min(before.count, after.count)
        var start = 0, end = 0
        while start < shortest, before[start] == after[start] { start += 1 }
        while end < shortest - start, before[before.count - 1 - end] == after[after.count - 1 - end] { end += 1 }
        let old = start..<before.count - end, new = start..<after.count - end
        guard old.count <= most, new.count <= most else { return (Set(old), Set(new)) }
        var removed: Set<Int> = [], added: Set<Int> = []
        for change in after[new].difference(from: before[old]) {
            switch change {
            case .remove(let offset, _, _): removed.insert(start + offset)
            case .insert(let offset, _, _): added.insert(start + offset)
            }
        }
        return (removed, added)
    }
}
