import AppKit
import NexoCanvas
@testable import NexoUI
import SwiftUI
import Testing

/// What VoiceOver finds in a view, at any depth.
@MainActor
private func elements(in view: NSView) -> [any NSAccessibilityProtocol] {
    func inside(_ element: any NSAccessibilityProtocol, _ depth: Int) -> [any NSAccessibilityProtocol] {
        guard depth < 30 else { return [] }
        let children = (element.accessibilityChildren() ?? []).compactMap { $0 as? any NSAccessibilityProtocol }
        return children + children.flatMap { inside($0, depth + 1) }
    }
    return inside(view, 0)
}

/// SwiftUI may build this tree only while something like VoiceOver is on. Without it there is nothing to look at here.
@MainActor
private func tellsWhatIsSelected() async -> Bool {
    let scene = Scene(), probe = NSHostingView(rootView: Button("probe") {}.accessibilityAddTraits(.isSelected))
    scene.canvas.addSubview(probe)
    probe.frame = scene.canvas.bounds
    return await waitUntil(.seconds(5)) {
        scene.window.layoutIfNeeded()
        return elements(in: probe).contains { $0.isAccessibilitySelected() }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PanelAccessibilityTests {
    @Test(.enabled("SwiftUI does not tell what is selected in a window of the tests") { await tellsWhatIsSelected() })
    func `only the selected row says that it is selected`() async throws {
        let scene = Scene(), projects = ["a", "b", "c"].map { Workspace(id: UUID(), folder: "/tmp/" + $0) }
        let panel = WorkspacePanelHostView(model: WorkspacePanelModel(
            theme: .light, list: WorkspaceList(projects), activeID: projects[0].id, home: "/tmp",
            onSelect: { _ in }, onOpenFolder: {}, onClose: {}
        ))
        scene.canvas.show(panel: panel)
        /// The first letter of the label is the name of the project.
        func selected() -> [String] {
            scene.window.layoutIfNeeded()
            return elements(in: panel).filter { $0.isAccessibilitySelected() }
                .compactMap { $0.accessibilityLabel().map { String($0.prefix(1)) } }
        }
        #expect(await waitUntil(.seconds(10)) { Set(selected()) == ["a"] })
        panel.model.moveSelection(delta: 1)
        #expect(await waitUntil(.seconds(10)) { Set(selected()) == ["b"] })
        panel.model.query = "zzz"
        #expect(await waitUntil(.seconds(10)) { selected().isEmpty })
    }
}
