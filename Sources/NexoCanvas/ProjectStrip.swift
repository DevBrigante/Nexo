import Foundation

/// Which projects have their names at the top of the window.
public enum ProjectStrip {
    static let limit = 5

    /// The ones used last, by name: going from one to another moves none of them. `last` is always the last one, and gives its
    /// place to the others while it is not open.
    public static func projects(of list: [Workspace], open: UUID?, last: Workspace? = nil) -> [Workspace] {
        if let last {
            guard list.count < limit || open == last.id else { return projects(of: list, open: open) }
            return byName(Array(list.prefix(limit - 1))) + [last]
        }
        var chosen = Array(list.prefix(limit))
        if let open, !chosen.contains(where: { $0.id == open }), let project = list.first(where: { $0.id == open }) {
            chosen[chosen.count - 1] = project
        }
        return byName(chosen)
    }

    /// Always in the same order, whichever was used last.
    public static func byName(_ projects: [Workspace]) -> [Workspace] {
        projects.sorted { first, second in
            switch first.name.localizedStandardCompare(second.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            // Two folders of a list are never the same.
            case .orderedSame: first.folder < second.folder
            }
        }
    }

    /// The positions of the ones that fit side by side. The last ones leave first, and the open one never does.
    public static func fitting(_ widths: [CGFloat], open: Int?, gap: CGFloat, in width: CGFloat) -> [Int] {
        var kept = Array(widths.indices)
        while kept.reduce(-gap, { $0 + widths[$1] + gap }) > width, let last = kept.last(where: { $0 != open }) {
            kept.removeAll { $0 == last }
        }
        return kept
    }
}
