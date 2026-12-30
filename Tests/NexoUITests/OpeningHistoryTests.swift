import Foundation
import NexoProtocol
import NexoStorage
import NexoTestSupport
@testable import NexoUI
import Testing

@MainActor
@Suite struct OpeningHistoryTests {
    private let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let project = UUID()
    private let boot = UUID()
    private let clock = ManualClock()

    private func window(boot: UUID? = nil) -> OpeningHistory {
        let history = OpeningHistory(base: base, boot: boot ?? self.boot, clock: clock)
        history.read()
        return history
    }

    private func crash() {
        let history = window()
        history.begin(project)
    }

    @Test func consecutiveOpeningsAreCountedOnlyOnTheSameBootAndProject() {
        defer { try? FileManager.default.removeItem(at: base) }
        crash()
        #expect(window().question(project) == nil)
        crash()
        #expect(window(boot: UUID()).question(project) == nil)
        let next = window()
        #expect(next.question(project) == 2)
        #expect(next.question(UUID()) == nil)
        #expect(next.list == .listKeeping(projects: [project], terminals: [:]))
        next.begin(project)
        next.leave()
        #expect(window().question(project) == 2)
        next.begin(project)
        next.retry(project, including: [TerminalID()])
        #expect(window().question(project) == 3)
    }

    @Test func cleanExitAndSwitchingAreNotCrashes() {
        defer { try? FileManager.default.removeItem(at: base) }
        crash()
        let next = window()
        next.begin(project)
        next.shown(project)
        next.begin(UUID())
        #expect(next.leave())
        crash()
        #expect(window().question(project) == nil)
    }

    @Test func tenSecondsStartWhenTheProjectAppears() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let current = window()
        current.begin(project)
        clock.advance(by: .seconds(60))
        current.shown(project)
        try #require(await waitUntil { clock.waits == [.seconds(10)] })
        clock.advance(by: .seconds(9))
        let before = try Data(contentsOf: file)
        clock.advance(by: .seconds(1))
        try #require(await waitUntil { (try? Data(contentsOf: file)) != before })
        crash()
        #expect(window().question(project) == nil)
    }

    @Test func onlyRestoringTheKeptTerminalsClearsTheCount() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        crash()
        crash()
        let next = window(), id = TerminalID()
        next.begin(project)
        next.keep([id], in: project)
        next.shown(project)
        #expect(window().question(project) == 3)
        #expect(next.leave())
        let again = window()
        #expect(again.question(project) == nil)
        #expect(again.list == .listKeeping(projects: [], terminals: [project: [id]]))
        again.begin(project)
        again.retry(project, including: [id])
        #expect(again.list == .list)
        #expect(window().question(project) == 3)
        again.interrupted()
        #expect(window().kept(project) == [id])
        again.begin(project)
        again.retry(project, including: [id])
        try #require(await waitUntil { clock.waits.isEmpty })
        again.shown(project)
        try #require(await waitUntil { clock.waits == [.seconds(10)] })
        clock.advance(by: .seconds(10))
        try #require(await waitUntil { again.retrying == nil })
        #expect(window().list == .list)
        crash()
        #expect(window().question(project) == nil)
    }

    private var file: URL { base.appending(path: "openings/\(project.uuidString.lowercased()).json") }

    @Test func badOrUnreadableRecordsDoNotBlockOpening() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        crash()
        crash()
        let original = try Data(contentsOf: file)
        try #require(chmod(file.path, 0) == 0)
        let blocked = window()
        blocked.begin(project)
        #expect(blocked.list == .list)
        try #require(chmod(file.path, 0o600) == 0)
        #expect(try Data(contentsOf: file) == original)
        try Data("broken".utf8).write(to: file)
        #expect(window().list == .list)
    }

    @Test func aFullDiskCannotReplaceTheLastGoodRecord() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        crash()
        crash()
        let original = try Data(contentsOf: file)
        let next = window()
        next.write = { _, _, _ in throw POSIXError(.ENOSPC) }
        next.begin(project)
        let id = TerminalID()
        next.keep([id], in: project)
        #expect(next.kept(project) == [id])
        #expect(!next.leave())
        #expect(try Data(contentsOf: file) == original)
        #expect(window().question(project) == 2)
    }
}
