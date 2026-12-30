import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import Testing

private func run(_ number: Int) -> ProcessRun { ProcessRun(pid: pid_t(number), seconds: 1_800_000_000, microseconds: 0) }

/// The hook of Antigravity that started at this second.
private func hook(_ second: Int) -> ProcessRun { ProcessRun(pid: pid_t(5000 + second), seconds: 1_800_000_000 + Int64(second), microseconds: 0) }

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
        // Antigravity says it by itself. One that said nothing leaves nothing to send, and the work is of who was there before.
        add(.antigravity, 7, at: 600, nil, to: &trail)
        add(.codex, 8, at: 700, nil, to: &trail)
        #expect(trail.work(before: run(8)) == .claudeCode)
        add(.antigravity, 10, at: 800, found(3), to: &trail)
        add(.codex, 11, at: 900, nil, to: &trail)
        #expect(trail.work(before: run(11)) == .antigravity)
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
            add(.codex, 2, at: 100, for: seconds, reading, to: &trail)
            do throws(AgentFailure) {
                _ = try trail.conversations(before: [])
                return nil
            } catch {
                return error
            }
        }
        let unknown = AgentFailure(.conversationUnknown, agent: .codex)
        #expect(refusal(nil) == unknown && refusal(.nothing) == unknown && refusal(.doubtful) == unknown)
        // As `codex --version`. A doubt is one, however short.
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

    @Test func `a Codex that nobody followed waits for a later one that can tell, and only for that`() throws {
        var trail = AgentTrail()
        add(.codex, 1, at: 0, nil, to: &trail)
        trail.see(nil, at: day.addingTimeInterval(61))
        add(.claudeCode, 2, at: 100, found(1), to: &trail)
        let unknown = AgentFailure(.conversationUnknown, agent: .codex)
        let alone = trail
        #expect(throws: unknown) { try alone.conversations(before: [run(9)]) }
        #expect(alone.unfollowed(before: [run(9)]).isEmpty)

        add(.codex, 3, at: 200, found(2), to: &trail)
        #expect(try trail.conversations(before: [run(9)]).map(\.id) == [id(1), id(2)])
        let passage = try #require(trail.unfollowed(before: [run(9)]).first)
        #expect(passage.began == day && passage.ended == day.addingTimeInterval(61) && !passage.mayHaveHidden)
        #expect(passage.later.map(\.id) == [id(2)])
        // Also when the later one is who asks.
        #expect(try trail.conversations(before: [run(3)]).map(\.id) == [id(1)])
        #expect(trail.unfollowed(before: [run(3)]).map(\.later.count) == [1])
        // One that comes after it tells nothing of before it, and neither does one that is a doubt.
        add(.codex, 4, at: 300, nil, to: &trail)
        let last = trail
        #expect(throws: unknown) { try last.conversations(before: [run(9)]) }
        trail.know(.doubtful, of: run(3))
        #expect(trail.unfollowed(before: [run(9)]).isEmpty)
    }

    @Test func `with the clock set meanwhile, nobody tells whose the time was`() {
        var trail = AgentTrail()
        let seen = SeenAgent(agent: .codex, run: run(1))
        trail.note(seen, at: day, start)
        trail.note(seen, at: day, start + .seconds(60))
        trail.note(SeenAgent(agent: .codex, run: run(2)), at: day.addingTimeInterval(-600), start + .seconds(100))
        trail.know(found(1), of: run(2))
        let late = trail
        #expect(throws: AgentFailure(.conversationUnknown, agent: .codex)) { try late.conversations(before: [run(9)]) }
        #expect(trail.unfollowed(before: [run(9)]).isEmpty)
    }

    @Test func `a terminal tells which conversations of Codex it had, and when`() {
        var trail = AgentTrail()
        add(.codex, 1, at: 0, found(1), to: &trail)
        trail.see(nil, at: day.addingTimeInterval(61))
        add(.claudeCode, 2, at: 100, found(2), to: &trail)
        add(.codex, 3, at: 200, .doubtful, to: &trail)
        let codexes = trail.codexes(until: day.addingTimeInterval(300))
        #expect(codexes.map(\.run) == [run(1), run(3)] && codexes.map(\.conversation) == [id(1), nil])
        #expect(codexes.map(\.time.upperBound) == [day.addingTimeInterval(61), day.addingTimeInterval(300)])
        #expect(codexes.allSatisfy { $0.time.lowerBound == $0.run.start })
    }

    @Test func `the work in a conversation began with the first Codex that was in it`() {
        func past(_ number: Int, _ second: Int, _ agent: Agent = .codex) -> PastConversation {
            PastConversation(agent: agent, id: id(number), folder: nil, hasStarted: false, began: day.addingTimeInterval(Double(second)))
        }
        func passage(_ second: Int) -> UnfollowedCodex {
            UnfollowedCodex(began: day.addingTimeInterval(Double(second)), ended: day, mayHaveHidden: false, later: [])
        }
        let all = [past(1, 100), past(2, 200), past(1, 300, .claudeCode)]
        let joined = all.joining([passage(0), passage(50), passage(70)], [[id(1)], [id(1)], []])
        let began = [day, day.addingTimeInterval(200), day.addingTimeInterval(300)]
        #expect(joined.map(\.began) == began)
        #expect(joined.map(\.hasStarted) == [true, false, false])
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

    @Test func `what an agent says of itself counts before anyone sees it, and the last one counts`() throws {
        var trail = AgentTrail()
        let agent = SeenAgent(agent: .antigravity, run: run(1))
        hear(1, by: hook(0), at: 0, from: agent, &trail)
        trail.note(agent, at: day.addingTimeInterval(1), start + .seconds(1))
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
        #expect(try trail.conversations(before: []).first?.began == day)
        hear(2, hasStarted: false, by: hook(2), at: 2, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
        #expect(try trail.conversations(before: []).first?.hasStarted == false)
    }

    private func hear(
        _ number: Int, hasStarted: Bool = true, by hook: ProcessRun, at second: Double, from seen: SeenAgent, _ trail: inout AgentTrail
    ) {
        trail.hear(id(number), hasStarted: hasStarted, by: hook, from: seen, at: day.addingTimeInterval(second), start + .seconds(second))
    }

    /// The end of a turn has the last thing that the person wrote, and may take longer to get here.
    @Test func `a hook that started before the last one says nothing new, except that its conversation began`() throws {
        var trail = AgentTrail()
        let agent = SeenAgent(agent: .antigravity, run: run(1))
        hear(2, hasStarted: false, by: hook(20), at: 21, from: agent, &trail)
        hear(1, by: hook(10), at: 22, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
        #expect(try trail.conversations(before: []).first?.hasStarted == false)
        hear(2, by: hook(15), at: 23, from: agent, &trail)
        #expect(try trail.conversations(before: []).first?.hasStarted == true)
        // The late one did not become the last.
        hear(1, by: hook(18), at: 24, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
        hear(1, by: hook(25), at: 25.5, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
    }

    @Test func `two that started at the same moment are a doubt, until a later one`() throws {
        var trail = AgentTrail()
        let agent = SeenAgent(agent: .antigravity, run: run(1)), unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        func refusal(_ trail: AgentTrail) -> AgentFailure? {
            do throws(AgentFailure) { _ = try trail.conversations(before: []) } catch { return error }
            return nil
        }
        hear(1, by: hook(10), at: 11, from: agent, &trail)
        hear(1, by: hook(10), at: 11, from: agent, &trail)
        #expect(refusal(trail) == nil)
        hear(2, by: hook(10), at: 11, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        // Neither the same again nor an older one settles it.
        hear(1, by: hook(10), at: 12, from: agent, &trail)
        hear(1, by: hook(9), at: 12, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        hear(2, by: hook(12), at: 13, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
    }

    @Test func `with the clock set back the newest is the one that comes last`() throws {
        var trail = AgentTrail()
        let agent = SeenAgent(agent: .antigravity, run: run(1))
        hear(1, by: hook(3600), at: 3601, from: agent, &trail)
        hear(2, by: hook(60), at: 61, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
    }

    @Test func `one that nobody listened to is a doubt, when it is another`() throws {
        var trail = AgentTrail()
        hear(1, by: hook(1), at: 1, from: SeenAgent(agent: .antigravity, run: run(1)), &trail)
        trail.miss(id(1), from: run(1))
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
        trail.miss(id(2), from: run(1))
        let missed = trail
        #expect(throws: AgentFailure(.conversationUnknown, agent: .antigravity)) { _ = try missed.conversations(before: []) }
    }

    @Test func `an Antigravity that says no conversation is for the disk to tell, with the time it was there`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        add(.antigravity, 2, at: 100, nil, to: &trail)
        // Neither a refusal nor a gap.
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
        #expect(trail.silent(before: []) == [SilentSession(agent: .antigravity, run: run(2), began: day, ended: nil)])
        #expect(trail.silent(before: [run(2)]).isEmpty)
        // The first look without it, and not the ones after that.
        trail.see(run(2), at: day.addingTimeInterval(165))
        trail.see(nil, at: day.addingTimeInterval(170))
        trail.see(run(3), at: day.addingTimeInterval(180))
        #expect(trail.silent(before: []).map(\.ended) == [day.addingTimeInterval(170)])
        // It was only suspended.
        add(.antigravity, 2, at: 200, nil, to: &trail)
        #expect(trail.silent(before: []).map(\.ended) == [nil])

        // One that asked for something was in a conversation, one in doubt had it, and as `agy --version` there is none.
        var talking = trail, doubtful = trail, short = AgentTrail()
        talking.heard(from: run(2))
        doubtful.know(.doubtful, of: run(2))
        add(.antigravity, 2, at: 100, for: 4, nil, to: &short)
        for trail in [talking, doubtful] {
            #expect(trail.silent(before: []).isEmpty)
            #expect(throws: AgentFailure(.conversationUnknown, agent: .antigravity)) { _ = try trail.conversations(before: []) }
        }
        #expect(try short.silent(before: []).isEmpty && short.conversations(before: []).isEmpty)
    }

    @Test func `one that speaks from the background does not go to the end`() throws {
        var trail = AgentTrail()
        add(.antigravity, 1, at: 0, found(1), to: &trail)
        add(.claudeCode, 2, at: 100, found(2), to: &trail)
        hear(3, by: hook(200), at: 200, from: SeenAgent(agent: .antigravity, run: run(1)), &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(3), id(2)])
    }

    @Test func `only so many are kept, and it says that the first ones are gone`() throws {
        var trail = AgentTrail()
        for number in 1...AgentTrail.limit { add(.claudeCode, number, at: number, nil, to: &trail) }
        #expect(!trail.hasLostOldest)
        add(.claudeCode, 500, at: 500, nil, to: &trail)
        #expect(trail.hasLostOldest)
    }
}
