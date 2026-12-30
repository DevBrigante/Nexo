import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import Testing

private func run(_ number: Int) -> ProcessRun { ProcessRun(pid: pid_t(number), seconds: 1_800_000_000, microseconds: 0) }

/// One conversation of a test, with an id that says which one it is.
private func id(_ number: Int) -> String { "00000000-0000-0000-0000-00000000000\(number)" }

@Suite struct AgentTrailTests {
    private let start = ContinuousClock.now
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    /// An agent that ran for `seconds`, from the second `at` on.
    private func add(
        _ agent: Agent, _ number: Int, at second: Int, for seconds: Int = 60, _ reading: AgentTrail.Reading?, to trail: inout AgentTrail
    ) {
        let seen = SeenAgent(agent: agent, run: run(number)), date = day.addingTimeInterval(Double(second))
        trail.note(seen, at: date, start + .seconds(second))
        if let reading { trail.know(reading, of: seen.run) }
        trail.note(seen, at: date, start + .seconds(second + seconds))
    }

    private func found(_ number: Int, hasStarted: Bool = true) -> AgentTrail.Reading {
        .found(id: id(number), folder: "/a", hasStarted: hasStarted)
    }

    @Test func `three agents in a row add up, without the one that asks`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        add(.antigravity, 2, at: 100, found(2), to: &trail)
        add(.codex, 3, at: 200, nil, to: &trail)
        let earlier = try trail.conversations(before: [run(9), run(3)])
        #expect(earlier.map(\.id) == [id(1), id(2)] && earlier.map(\.agent) == [.claudeCode, .antigravity])
        #expect(earlier.map(\.began) == [day, day.addingTimeInterval(100)])
        #expect(try AgentTrail().conversations(before: []).isEmpty)
    }

    @Test func `a conversation that comes back counts once, where it was last used, since it first began`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        add(.claudeCode, 2, at: 100, found(2), to: &trail)
        add(.claudeCode, 3, at: 200, found(1, hasStarted: false), to: &trail)
        let earlier = try trail.conversations(before: [run(4)])
        #expect(earlier.map(\.id) == [id(2), id(1)])
        #expect(earlier[1].began == day && earlier[1].hasStarted)
    }

    @Test func `a conversation that Codex left is a doubt until the next one is known`() throws {
        var trail = AgentTrail()
        add(.codex, 1, at: 0, found(1), to: &trail)
        trail.leftConversation(of: run(1)) { $0 == id(1) }
        #expect(try trail.conversations(before: [run(9)]).map(\.id) == [id(1)])
        trail.leftConversation(of: run(1)) { $0 == id(2) }
        #expect(throws: AgentFailure(.conversationUnknown, agent: .codex)) { try trail.conversations(before: [run(9)]) }
        trail.know(found(2), of: run(1))
        #expect(try trail.conversations(before: [run(9)]).map(\.id) == [id(2)])
        // Of one that is not there, there is nothing to leave.
        trail.leftConversation(of: run(5)) { _ in false }
        #expect(try trail.conversations(before: [run(9)]).count == 1)
    }

    @Test func `there is work to go on with only after another agent did some, and for who came to stay`() {
        var trail = AgentTrail()
        add(.codex, 1, at: 0, nil, to: &trail)
        #expect(trail.work(before: run(1)) == nil)
        add(.claudeCode, 2, at: 100, found(1, hasStarted: false), to: &trail)
        add(.codex, 3, at: 200, nil, to: &trail)
        #expect(trail.work(before: run(3)) == nil)
        add(.claudeCode, 4, at: 300, found(2), to: &trail)
        // As `codex --version`.
        add(.codex, 5, at: 400, for: 1, nil, to: &trail)
        #expect(trail.work(before: run(5)) == nil)
        add(.codex, 6, at: 500, for: 2, nil, to: &trail)
        #expect(trail.work(before: run(6)) == .claudeCode && trail.work(before: run(9)) == nil)
        // Nothing tells what Antigravity did, and a while is enough.
        add(.antigravity, 7, at: 600, nil, to: &trail)
        add(.codex, 8, at: 700, nil, to: &trail)
        #expect(trail.work(before: run(8)) == .antigravity)
    }

    @Test func `whoever asks does not get its own conversation back`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        add(.claudeCode, 2, at: 100, found(1), to: &trail)
        #expect(try trail.conversations(before: [run(2)]).isEmpty)
        // The same id in another agent is another conversation.
        add(.codex, 3, at: 200, found(1), to: &trail)
        #expect(try trail.conversations(before: [run(3)]).map(\.agent) == [.claudeCode])
    }

    @Test func `only the last conversation of a process counts, and a missing file does not take it away`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        trail.know(found(2), of: run(1))
        trail.know(.nothing, of: run(1))
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
        // It was there before.
        trail.know(found(2, hasStarted: false), of: run(1))
        #expect(try trail.conversations(before: []).first?.hasStarted == true)
        // Of a process that nobody saw.
        trail.know(found(3), of: run(7))
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
    }

    @Test func `an agent whose conversation is unknown or doubtful is a refusal, and not a gap`() {
        func refusal(_ reading: AgentTrail.Reading?, for seconds: Int = 60) -> AgentFailure? {
            var trail = AgentTrail()
            add(.claudeCode, 1, at: 0, found(1), to: &trail)
            add(.antigravity, 2, at: 100, for: seconds, reading, to: &trail)
            do throws(AgentFailure) {
                _ = try trail.conversations(before: [])
                return nil
            } catch {
                return error
            }
        }
        let unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        #expect(refusal(nil) == unknown && refusal(.nothing) == unknown && refusal(.doubtful) == unknown)
        // As `agy --version`. A doubt is one, however short.
        #expect(refusal(nil, for: 4) == nil && refusal(nil, for: 5) == unknown && refusal(.doubtful, for: 1) == unknown)
        #expect(refusal(found(2)) == nil)
    }

    @Test func `an agent that asked for the earlier work had a conversation, however short`() throws {
        var trail = AgentTrail()
        add(.codex, 1, at: 0, for: 1, nil, to: &trail)
        #expect(try trail.conversations(before: []).isEmpty)
        trail.heard(from: run(1))
        let heard = trail
        #expect(throws: AgentFailure(.conversationUnknown, agent: .codex)) { _ = try heard.conversations(before: []) }
    }

    @Test func `a doubt ends with a good reading`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, .doubtful, to: &trail)
        trail.know(found(1), of: run(1))
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
    }

    @Test func `one that is back in front goes to the end, with what is known of it`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        add(.antigravity, 2, at: 100, found(2), to: &trail)
        add(.claudeCode, 1, at: 200, nil, to: &trail)
        let earlier = try trail.conversations(before: [])
        #expect(earlier.map(\.id) == [id(2), id(1)] && earlier[1].began == day)
    }

    @Test func `only so many are kept, and it says that the first ones are gone`() throws {
        var trail = AgentTrail()
        for number in 1...AgentTrail.limit { add(.claudeCode, number, at: number, nil, to: &trail) }
        #expect(!trail.hasLostOldest)
        add(.claudeCode, 500, at: 500, nil, to: &trail)
        #expect(trail.hasLostOldest)
    }
}
