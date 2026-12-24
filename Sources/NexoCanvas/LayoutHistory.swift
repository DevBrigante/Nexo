import CoreGraphics
import Foundation

/// One step of the history: only places and sizes, so that no step can open or close a terminal.
public struct LayoutChange: Equatable, Sendable {
    public enum Kind: Sendable { case move, resize, align, distribute }

    public let kind: Kind
    /// Of the terminals that changed, and no other.
    public private(set) var before, after: [UUID: CGRect]

    init(kind: Kind, before: [UUID: CGRect], after: [UUID: CGRect]) {
        self.kind = kind
        self.before = before
        self.after = after
    }

    var inverted: LayoutChange { LayoutChange(kind: kind, before: after, after: before) }

    /// `nil` when it was only about this terminal.
    func without(_ terminal: UUID) -> LayoutChange? {
        var rest = self
        rest.before[terminal] = nil
        rest.after[terminal] = nil
        return rest.after.isEmpty ? nil : rest
    }
}

struct LayoutHistory {
    static let limit = 100

    /// Both have the next one to take at the end, as it was made.
    private(set) var done: [LayoutChange] = []
    private(set) var undone: [LayoutChange] = []

    mutating func add(_ change: LayoutChange) {
        done.append(change)
        if done.count > Self.limit { done.removeFirst() }
        undone = []
    }

    /// The step back.
    mutating func undo() -> LayoutChange? {
        guard let change = done.popLast() else { return nil }
        undone.append(change)
        return change.inverted
    }

    mutating func redo() -> LayoutChange? {
        guard let change = undone.popLast() else { return nil }
        done.append(change)
        return change
    }

    /// The terminal closed, and nothing brings it back.
    mutating func forget(_ terminal: UUID) {
        done = done.compactMap { $0.without(terminal) }
        undone = undone.compactMap { $0.without(terminal) }
    }
}
