import AppKit
import Synchronization

/// What the person asked macOS for, in Accessibility.
struct DisplayOptions: Equatable, Sendable {
    var reducesTransparency = false
    var increasesContrast = false
    var reducesMotion = false

    @MainActor static var current: DisplayOptions {
        let workspace = NSWorkspace.shared
        return DisplayOptions(
            reducesTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            increasesContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reducesMotion: workspace.accessibilityDisplayShouldReduceMotion
        )
    }

    private static let contrast = Atomic<Bool>(false)
    private static let opacity = Atomic<Bool>(false)

    /// For `Tokens`, which anyone may ask for. Both change only in `refresh`.
    static var increasesContrast: Bool { contrast.load(ordering: .relaxed) }
    static var reducesTransparency: Bool { opacity.load(ordering: .relaxed) }

    /// The window calls it when it opens and when macOS tells of a change, before it gives the theme to its views again.
    @MainActor static func refresh() {
        let options = current
        contrast.store(options.increasesContrast, ordering: .relaxed)
        opacity.store(options.reducesTransparency, ordering: .relaxed)
    }
}
