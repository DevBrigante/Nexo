import CoreGraphics

/// Where each row of a long list is. A row is only measured when it comes close to what shows. Until then it has the height
/// that rows like it have, and when the real one is known what is on the screen does not move.
struct ChatListLayout: Equatable {
    struct Row: Equatable {
        let id: ChatRow.ID
        /// Above it.
        var gap: CGFloat
        var height: CGFloat
        var isMeasured = false
    }

    private(set) var rows: [Row] = []
    /// Where each one starts, with one more for the end.
    private var tops: [CGFloat] = [0]
    let top: CGFloat
    /// Below the last one.
    var bottom: CGFloat

    init(top: CGFloat = 0, bottom: CGFloat = 0) {
        self.top = top
        self.bottom = bottom
        tops = [top]
    }

    var height: CGFloat { (tops.last ?? top) + bottom }

    func frame(_ index: Int) -> ClosedRange<CGFloat> {
        let start = tops[index] + rows[index].gap
        return start...(start + rows[index].height)
    }

    func index(of id: ChatRow.ID) -> Int? { rows.firstIndex { $0.id == id } }

    /// Puts other rows in the place of the ones it had. The ones in `keeping` did not change and keep what was measured.
    mutating func setRows(_ new: [Row], keeping: Set<ChatRow.ID>) {
        let old = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        rows = new.map { row in
            guard keeping.contains(row.id), let known = old[row.id], known.isMeasured else { return row }
            return Row(id: row.id, gap: row.gap, height: known.height, isMeasured: true)
        }
        add(from: 0)
    }

    /// At another width nothing that was measured holds. The old height is a better guess than none.
    mutating func forgetHeights() { for index in rows.indices { rows[index].isMeasured = false } }

    mutating func measure(_ heights: [(index: Int, height: CGFloat)]) {
        var first = rows.count
        for (index, height) in heights where rows.indices.contains(index) {
            rows[index].isMeasured = true
            guard rows[index].height != height else { continue }
            rows[index].height = height
            first = min(first, index)
        }
        add(from: first)
    }

    private mutating func add(from first: Int) {
        if tops.count != rows.count + 1 { tops = Array(repeating: top, count: rows.count + 1) }
        for index in first..<max(first, rows.count) { tops[index + 1] = tops[index] + rows[index].gap + rows[index].height }
    }

    /// The rows between two heights of the list.
    func rows(from start: CGFloat, to end: CGFloat) -> Range<Int> {
        guard !rows.isEmpty, end >= start else { return 0..<0 }
        // The first one that ends after `start`, and the first one that starts after `end`.
        let first = partition { tops[$0 + 1] >= start }
        let last = partition { tops[$0] > end }
        return first..<max(first, last)
    }

    private func partition(_ isPast: (Int) -> Bool) -> Int {
        var low = 0, high = rows.count
        while low < high {
            let middle = (low + high) / 2
            if isPast(middle) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    /// Something that stays in the same place of the screen while the heights above it change.
    struct Anchor: Equatable {
        let id: ChatRow.ID
        /// From the top of the row to the top of what shows.
        let distance: CGFloat
    }

    func anchor(at offset: CGFloat) -> Anchor? {
        let index = rows(from: offset, to: offset).first ?? rows.indices.last
        return index.map { Anchor(id: rows[$0].id, distance: offset - tops[$0]) }
    }

    func offset(of anchor: Anchor) -> CGFloat? { index(of: anchor.id).map { tops[$0] + anchor.distance } }
}
