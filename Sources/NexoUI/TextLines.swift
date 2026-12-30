import Foundation

/// Where each line of a text starts, in the units AppKit counts in. The first one is line 0, as in `Note`.
struct TextLines: Equatable {
    private let starts: [Int]
    private let length: Int

    init(_ text: String) {
        var starts = [0], place = 0
        for unit in text.utf16 {
            place += 1
            if unit == 0x0A { starts.append(place) }
        }
        self.starts = starts
        length = place
    }

    var count: Int { starts.count }

    /// The one that has this place.
    func line(at place: Int) -> Int {
        var low = 0, high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= place { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// With the break at its end, when it has one.
    func range(of line: Int) -> NSRange {
        let end = line + 1 < starts.count ? starts[line + 1] : length
        return NSRange(location: starts[line], length: end - starts[line])
    }

    /// The whole lines that this touches, and one more to each side: a break that came or went also changes its neighbors.
    func around(_ range: NSRange) -> ClosedRange<Int> {
        let first = line(at: min(range.location, length)), last = line(at: min(NSMaxRange(range), length))
        return max(0, first - 1)...min(starts.count - 1, last + 1)
    }

    func range(of lines: ClosedRange<Int>) -> NSRange {
        let start = range(of: lines.lowerBound).location
        return NSRange(location: start, length: NSMaxRange(range(of: lines.upperBound)) - start)
    }
}
