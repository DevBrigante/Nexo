import AppKit

/// Who gets a gesture.
enum ScrollTarget: Equatable {
    case canvas
    /// What is in this element of the canvas.
    case element(UUID)
    /// The panel, the welcome screen or the reading of a folder.
    case card(NSView)
}

/// Keeps one gesture with whoever had it at the start, up to the end of the inertia, wherever the pointer goes.
struct ScrollGesture {
    private(set) var target: ScrollTarget?
    /// A common wheel does not tell where a gesture starts, only when each step came. `nil` after an event with phases.
    private var lastStep: TimeInterval?

    /// `pick` runs only at the start. `nil` is nobody.
    mutating func target(for gesture: PointerGesture, pick: () -> ScrollTarget?) -> ScrollTarget? {
        let starts: Bool
        if gesture.phase.isEmpty, gesture.momentum.isEmpty {
            starts = lastStep.map { gesture.time - $0 >= Metrics.wheelPause } ?? true
            lastStep = gesture.time
        } else {
            // Two fingers that only rest already belong to the next gesture, and a list wants to know of them.
            starts = !gesture.phase.isDisjoint(with: [.began, .mayBegin])
            lastStep = nil
        }
        if starts { target = pick() }
        return target
    }

    /// What is left of the gesture goes to nobody.
    mutating func cancel() { target = nil }
}
