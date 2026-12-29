import Foundation
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

/// What an answer says and what the events right behind it say, about the same terminal.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct AnswerOrderTests {
    private let service = ScriptedService()

    @Test(arguments: [true, false])
    func `an event right behind the list is newer than it`(hasEnded: Bool) async throws {
        let idle = TerminalState(
            id: TerminalID(), project: Scene.project, pid: 1, folder: Scene.home, branch: nil, shell: "zsh", agent: nil,
            program: nil, grid: Grid(columns: 62, rows: 13)
        )
        var changed = idle
        changed.program = "npm"
        let busy = changed
        service.script.withLock { $0.terminals = [idle] }
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        let connection = scene.controller.connection
        try #require(connection.terminals == [idle])

        service.script.withLock { $0.behindList = [hasEnded ? .ended(idle.id) : .changed(busy)] }
        await connection.refreshTerminals { true }
        // Its answer comes after the event.
        let client = try #require(connection.client)
        _ = try await client.request(.clock, as: Int.self)
        #expect(connection.terminals == (hasEnded ? [] : [busy]))
    }

    /// Out of view nothing else asks the service about it, and it would count as open for as long as the window lives.
    @Test(arguments: [true, false])
    func `a terminal that exits right behind its opening leaves nothing`(isInView: Bool) async throws {
        let other = Workspace(id: UUID(), folder: "/private/tmp/other")
        let scene = Scene(
            projects: [Workspace(id: Scene.project, folder: Scene.home), other], connect: service.connect
        )
        await scene.controller.start()
        service.script.withLock {
            $0.holdsOpening = true
            $0.exitsAtOnce = true
        }
        scene.drawArea()
        try #require(await waitUntil { service.script.withLock { $0.isOpening } })
        if !isInView {
            await scene.controller.enter(other.id)
            try #require(scene.controller.document.id == other.id)
        }
        service.script.withLock { $0.holdsOpening = false }
        try #require(await waitUntil { !service.script.withLock { $0.isOpening } })

        let connection = scene.controller.connection
        let client = try #require(connection.client)
        _ = try await client.request(.clock, as: Int.self)
        #expect(connection.terminals.isEmpty && scene.canvas.frameViews.isEmpty)
        scene.controller.shutDown()
        switch scene.layoutFile.read() {
        case .missing: break
        case .current(let document): #expect(document.nodes.isEmpty)
        default: Issue.record("the layout is damaged")
        }
    }
}
