import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// The chats through the whole service, by the socket of a window.
@Suite(.timeLimit(.minutes(2))) struct ChatServiceTests {
    private func core(
        _ chats: ChatDesk?, idleTimeout: Duration = .seconds(60), quietLimit: Duration = .milliseconds(50),
        onFinish: @escaping @Sendable () -> Void = {}
    ) -> ServiceCore {
        let factory = Factory()
        return ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: idleTimeout,
            timing: .init(quietLimit: quietLimit, quietCheck: .milliseconds(20)), onFinish: onFinish, power: FakePower(),
            opener: { _, folder, _, queue throws(NexoError) in factory.create(queue, folder: folder) },
            inspectFolder: { await inspector(nil).inspect($0, $1) }, chats: chats
        )
    }

    private func isCompleted(_ event: Event) -> Bool {
        if case .chatUpdate(let update) = event, case .turn(let turn) = update.change { turn.state == .completed } else { false }
    }

    @Test func `a service that keeps nothing has no chats`() async throws {
        let (client, _) = try window(core(nil))
        #expect(try await client.chat(.list(project: nil, after: nil)) == .refused(.serviceUnavailable))
    }

    @Test func `a turn goes on without the window, and the next one reads how it ended`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), core = core(scene.desk)
        let (first, serving) = try windowToClose(core)
        guard case .snapshot = try await first.chat(.attach(chat)) else { return #expect(Bool(false)) }
        guard case .sent(let receipt) = try await first.chat(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(await waitUntil { scene.runtime.clis.first?.prompts.count == 1 })
        first.close()
        await serving.value
        let cli = try #require(scene.runtime.clis.first)
        #expect(!cli.hasEnded)
        cli.accept()

        let (second, inbox) = try window(core)
        guard case .snapshot(let snapshot) = try await second.chat(.attach(chat)) else { return #expect(Bool(false)) }
        #expect(snapshot.turn?.id == receipt.turnID && snapshot.turn?.state != .completed)
        cli.complete()
        #expect(await waitUntil { await inbox.events.contains(where: isCompleted) })
    }

    @Test func `a chat that works holds the service, and one that ended does not`() async throws {
        let finished = Flag(), scene = try ChatScene(), chat = try await scene.chat()
        let core = core(scene.desk, idleTimeout: .milliseconds(100)) { finished.set() }
        let (_, cli) = try await scene.send("Hello", to: chat)
        await core.start()
        try await Task.sleep(for: .milliseconds(400))
        #expect(!finished.isSet)
        cli.accept()
        cli.complete()
        #expect(await waitUntil { finished.isSet })
        #expect(cli.hasEnded)
    }
}
