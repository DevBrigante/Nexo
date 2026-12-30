import CoreGraphics
import Foundation

/// One step of the history: only places and sizes, so that no step can open or close anything.
public struct LayoutChange: Equatable, Sendable {
    public enum Kind: Sendable { case move, resize, align, distribute }

    public let kind: Kind
    /// Of the elements that changed, and no other.
    public private(set) var before, after: [UUID: CGRect]

    init(kind: Kind, before: [UUID: CGRect], after: [UUID: CGRect]) {
        self.kind = kind
        self.before = before
        self.after = after
    }

    var inverted: LayoutChange { LayoutChange(kind: kind, before: after, after: before) }

    /// `nil` when it was only about this element.
    func without(_ element: UUID) -> LayoutChange? {
        var rest = self
        rest.before[element] = nil
        rest.after[element] = nil
        return rest.after.isEmpty ? nil : rest
    }
}

struct LayoutHistory {
    static let limit = 100

    /// Both have the next one to take at the end, as it was made.
    private(set) var done: [LayoutChange] = []
    private(set) var undone: [LayoutChange] = []
    /// The last one was a press of an arrow, and another one goes on from it.
    private var isNudging = false

    mutating func add(_ change: LayoutChange, isNudge: Bool = false) {
        defer { isNudging = isNudge }
        if isNudge, isNudging, let last = done.last, Set(last.after.keys) == Set(change.after.keys) {
            done[done.count - 1] = LayoutChange(kind: last.kind, before: last.before, after: change.after)
            return
        }
        done.append(change)
        if done.count > Self.limit { done.removeFirst() }
        undone = []
    }

    /// The step back.
    mutating func undo() -> LayoutChange? {
        isNudging = false
        guard let change = done.popLast() else { return nil }
        undone.append(change)
        return change.inverted
    }

    mutating func redo() -> LayoutChange? {
        isNudging = false
        guard let change = undone.popLast() else { return nil }
        done.append(change)
        return change
    }

    /// The element is gone, and nothing here brings it back.
    mutating func forget(_ element: UUID) {
        done = done.compactMap { $0.without(element) }
        undone = undone.compactMap { $0.without(element) }
    }
}
