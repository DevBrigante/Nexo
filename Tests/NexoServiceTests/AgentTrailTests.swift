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
        trail.note(seen, at: date.addingTimeInterval(Double(seconds)), start + .seconds(second + seconds))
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
        func trail(_ agent: Agent, _ reading: AgentTrail.Reading?, for seconds: Int) -> AgentTrail {
            var trail = AgentTrail()
            add(.claudeCode, 1, at: -100, found(1), to: &trail)
            add(agent, 2, at: 0, for: seconds, reading, to: &trail)
            return trail
        }
        func refusal(_ reading: AgentTrail.Reading?, for seconds: Int = 60) -> AgentFailure? {
            self.refusal(trail(.codex, reading, for: seconds))
        }
        let unknown = AgentFailure(.conversationUnknown, agent: .codex)
        #expect(refusal(nil) == unknown && refusal(.nothing) == unknown && refusal(.doubtful) == unknown)
        // A doubt is one, however short.
        #expect(refusal(nil, for: 4) == nil && refusal(nil, for: 5) == unknown && refusal(.doubtful, for: 1) == unknown)
        #expect(refusal(found(2)) == nil)
        // As `codex --version`, and then as one where there was time to say something. Claude Code tells of its own.
        #expect(trail(.codex, nil, for: 1).unfollowed(before: []).isEmpty)
        for seconds in [2, 4] { #expect(trail(.codex, nil, for: seconds).unfollowed(before: []).map(\.later) == [[]]) }
        #expect(trail(.claudeCode, nil, for: 4).unfollowed(before: []).isEmpty && self.refusal(trail(.claudeCode, nil, for: 4)) == nil)
    }

    /// Nobody looks right when it starts, and it may leave right after someone did.
    @Test func `how long a plain Codex was there counts from the start of its process`() {
        func isCommand(since second: Int64) -> Bool {
            var trail = AgentTrail()
            let seen = SeenAgent(agent: .codex, run: ProcessRun(pid: 2, seconds: 1_800_000_000 + second, microseconds: 0))
            trail.note(seen, at: day, start)
            return trail.unfollowed(before: []).isEmpty && refusal(trail) == nil
        }
        #expect(isCommand(since: 0) && isCommand(since: -1) && !isCommand(since: -2) && !isCommand(since: -6))
        // The clock was set back in between.
        #expect(!isCommand(since: 600))
    }

    /// Claude Code is suspended, and `fg` brings it back after the plain Codex.
    @Test func `the time of a plain Codex ends when it left, whoever comes after it`() throws {
        var trail = AgentTrail()
        func at(_ second: Int) -> Date { day.addingTimeInterval(Double(second)) }
        let plain = SeenAgent(agent: .codex, run: ProcessRun(pid: 2, seconds: 1_800_000_030, microseconds: 0))
        add(.claudeCode, 1, at: 10, for: 10, found(1), to: &trail)
        trail.see(nil, at: at(20), start + .seconds(20)) { _ in true }
        for second in [30, 40] { trail.note(plain, at: at(second), start + .seconds(second)) }
        leave(&trail, at: 40)
        add(.claudeCode, 1, at: 50, for: 10, nil, to: &trail)
        add(.codex, 3, at: 70, found(2), to: &trail)
        let passage = try #require(trail.unfollowed(before: [run(9)]).first)
        #expect(passage.began == at(30) && passage.ended == at(40) && passage.later.map(\.id) == [id(2)])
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
        trail.see(nil, at: day.addingTimeInterval(61), start + .seconds(61)) { _ in true }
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

    @Test func `with the clock set meanwhile, nobody tells whose the time was, and that holds nothing back`() throws {
        var trail = AgentTrail()
        let seen = SeenAgent(agent: .codex, run: run(1))
        trail.note(seen, at: day, start)
        trail.note(seen, at: day, start + .seconds(60))
        trail.see(nil, at: day, start + .seconds(60)) { _ in true }
        trail.note(SeenAgent(agent: .codex, run: run(2)), at: day.addingTimeInterval(-600), start + .seconds(100))
        trail.know(found(1), of: run(2))
        #expect(try trail.conversations(before: [run(9)]).map(\.id) == [id(1)])
        #expect(trail.unfollowed(before: [run(9)]).map(\.later) == [[]])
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
        hear(1, hasStarted: false, by: hook(25), at: 25.5, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
    }

    @Test func `two that started at the same moment are a doubt, until a later one`() throws {
        var trail = AgentTrail()
        let agent = SeenAgent(agent: .antigravity, run: run(1)), unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        hear(1, by: hook(10), at: 11, from: agent, &trail)
        hear(1, by: hook(10), at: 11, from: agent, &trail)
        #expect(refusal(trail) == nil)
        hear(2, by: hook(10), at: 11, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        // Neither the same again nor an older one settles it.
        hear(1, by: hook(10), at: 12, from: agent, &trail)
        hear(1, by: hook(9), at: 12, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        // This one has its place in the order, and is the first that does.
        hear(2, by: hook(12), at: 13, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        hear(2, by: hook(14), at: 15, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
    }

    /// With nothing else to send, an Antigravity that is a doubt is one too.
    private func refusal(_ trail: AgentTrail) -> AgentFailure? {
        guard trail.silent(before: []).isEmpty else { return AgentFailure(.conversationUnknown, agent: .antigravity) }
        do throws(AgentFailure) { _ = try trail.conversations(before: []) } catch { return error }
        return nil
    }

    /// The clock goes from 100 to 90. Whichever comes first, by their times the one of before would be the last.
    @Test func `with the clock set back a hook is a doubt, until one that can only be later`() throws {
        let agent = SeenAgent(agent: .antigravity, run: run(1)), unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        func hear(
            _ number: Int, hasStarted: Bool = true, by hook: ProcessRun, at second: Double, uptime: Double, _ trail: inout AgentTrail
        ) {
            trail.hear(id(number), hasStarted: hasStarted, by: hook, from: agent, at: day.addingTimeInterval(second), start + .seconds(uptime))
        }
        var trail = AgentTrail()
        trail.note(agent, at: day.addingTimeInterval(99), start + .seconds(99))
        hear(2, by: hook(90), at: 90.5, uptime: 101.5, &trail)
        #expect(refusal(trail) == unknown)
        hear(1, by: hook(100), at: 102, uptime: 113, &trail)
        #expect(refusal(trail) == unknown)
        hear(2, by: hook(103), at: 104, uptime: 115, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])

        // Nobody looked at the clock before: the first one that comes is of the future.
        trail = AgentTrail()
        hear(1, by: hook(100), at: 91, uptime: 102, &trail)
        #expect(refusal(trail) == unknown)
        hear(2, by: hook(95), at: 96, uptime: 107, &trail)
        #expect(refusal(trail) == unknown)
        hear(2, by: hook(101), at: 102, uptime: 113, &trail)
        #expect(refusal(trail) == nil)

        // A start says where it is, and the end of a turn of the one before does not take that back.
        trail = AgentTrail()
        hear(1, by: hook(100), at: 101, uptime: 101, &trail)
        hear(2, hasStarted: false, by: hook(90), at: 91, uptime: 102, &trail)
        #expect(refusal(trail) == unknown)
        hear(1, by: hook(103), at: 104, uptime: 115, &trail)
        #expect(refusal(trail) == unknown)
        hear(2, by: hook(105), at: 106, uptime: 117, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])

        // The one that it was already in is no news. One that goes on, or goes ahead, is no trouble.
        trail = AgentTrail()
        hear(1, by: hook(100), at: 101, uptime: 101, &trail)
        hear(1, by: hook(90), at: 91, uptime: 102, &trail)
        #expect(refusal(trail) == nil)
        trail = AgentTrail()
        hear(1, by: hook(100), at: 101, uptime: 101, &trail)
        hear(2, hasStarted: false, by: hook(4000), at: 4001, uptime: 102, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
    }

    @Test func `one that nobody listened to is a doubt, when it is another, and only a later one ends it`() throws {
        let agent = SeenAgent(agent: .antigravity, run: run(1)), unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        func miss(_ number: Int, by hook: ProcessRun, at second: Double, _ trail: inout AgentTrail) {
            trail.hear(
                id(number), hasStarted: true, by: hook, isListening: false, from: agent, at: day.addingTimeInterval(second),
                start + .seconds(second)
            )
        }
        var trail = AgentTrail()
        hear(1, by: hook(1), at: 2, from: agent, &trail)
        miss(1, by: hook(3), at: 4, &trail)
        #expect(refusal(trail) == nil)
        miss(2, by: hook(10), at: 11, &trail)
        #expect(refusal(trail) == unknown)
        // The end of a turn of before, which comes late.
        hear(1, by: hook(5), at: 12, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        hear(2, by: hook(13), at: 14, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(2)])
        // One from before the last one that was heard says nothing.
        miss(1, by: hook(12), at: 15, &trail)
        #expect(refusal(trail) == nil)

        // Before anyone saw the agent.
        trail = AgentTrail()
        miss(2, by: hook(10), at: 11, &trail)
        #expect(refusal(trail) == unknown)
        hear(1, by: hook(5), at: 12, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        hear(1, by: hook(13), at: 14, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
    }

    @Test func `an Antigravity that says no conversation is for the disk to tell, with the time it was there`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        add(.antigravity, 2, at: 100, nil, to: &trail)
        // Neither a refusal nor a gap.
        #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
        #expect(trail.silent(before: []) == [SilentSession(run: run(2), began: day, ended: nil, seen: day.addingTimeInterval(100))])
        #expect(trail.silent(before: [run(2)]).isEmpty)
        // The first look that finds it gone, and not one that only finds another in front.
        func see(_ number: Int?, at second: Int, isAlive: Bool, _ trail: inout AgentTrail) {
            trail.see(number.map(run), at: day.addingTimeInterval(Double(second)), start + .seconds(second)) { _ in isAlive }
        }
        see(2, at: 165, isAlive: false, &trail)
        see(3, at: 168, isAlive: true, &trail)
        #expect(trail.silent(before: []).map(\.ended) == [nil])
        see(nil, at: 170, isAlive: false, &trail)
        see(3, at: 180, isAlive: false, &trail)
        #expect(trail.silent(before: []).map(\.ended) == [day.addingTimeInterval(170)])

        // However short it was, and whatever else is known of it, only the disk tells. One in doubt does not go as if it were sure.
        var talking = trail, doubtful = trail, short = AgentTrail()
        talking.heard(from: run(2))
        doubtful.know(found(2), of: run(2))
        #expect(doubtful.silent(before: []).isEmpty)
        doubtful.know(.doubtful, of: run(2))
        add(.claudeCode, 1, at: 0, found(1), to: &short)
        add(.antigravity, 2, at: 100, for: 0, nil, to: &short)
        for var trail in [talking, doubtful, short] {
            for left in trail.leftAgents() where left.conversation != nil { trail.settle(left, .file(mark(10))) }
            #expect(trail.silent(before: []).map(\.run) == [run(2)])
            #expect(try trail.conversations(before: []).map(\.id) == [id(1)])
        }
    }

    @Test func `a conversation in doubt counts as one that changed, except for who is in it`() throws {
        var trail = AgentTrail()
        add(.antigravity, 1, at: 0, found(1), to: &trail)
        leave(&trail, at: 61)
        // Seen as a conversation that is known, and then it is a doubt.
        trail.settle(try #require(trail.leftAgents().first), .file(mark(10)))
        #expect(try trail.conversations(before: []).map(\.end) == [.at(mark(10))] && trail.leftAgents(again: true).isEmpty)
        hear(2, by: hook(60), at: 62, from: SeenAgent(agent: .antigravity, run: run(1)), &trail)
        let left = try #require(trail.leftAgents().first)
        #expect(left.conversation == nil)
        trail.settle(left, .silent([]))
        #expect(trail.silent(before: []).map(\.doubtful) == [id(1)])
        var own = trail
        add(.antigravity, 3, at: 100, found(1), to: &own)
        #expect(own.silent(before: [run(3)]).isEmpty)
        // It was in that one after all.
        hear(1, by: hook(61), at: 63, from: SeenAgent(agent: .antigravity, run: run(1)), &trail)
        #expect(trail.silent(before: []).isEmpty && trail.leftAgents().map(\.conversation?.id) == [id(1)])
        // Without anything said in it, only the disk counts.
        trail = AgentTrail()
        add(.antigravity, 1, at: 0, found(1, hasStarted: false), to: &trail)
        trail.know(.doubtful, of: run(1))
        #expect(trail.silent(before: []).map(\.doubtful) == [nil])
    }

    /// It may be in another one by now, and the one that it left would be in no text.
    @Test(arguments: [Agent.antigravity, .claudeCode])
    func `whoever asks in doubt about its own conversation does not take an earlier one out`(agent: Agent) throws {
        var trail = AgentTrail()
        add(agent, 1, at: 0, found(1), to: &trail)
        add(agent, 2, at: 100, found(3), to: &trail)
        add(agent, 4, at: 200, found(1), to: &trail)
        #expect(try trail.conversations(before: [run(4)]).map(\.id) == [id(3)])
        trail.know(.doubtful, of: run(4))
        let doubtful = trail
        #expect(throws: AgentFailure(.conversationUnknown, agent: agent)) { try doubtful.conversations(before: [run(4)]) }
        trail.know(found(2), of: run(4))
        #expect(try trail.conversations(before: [run(4)]).map(\.id) == [id(1), id(3)])
        // With none of the earlier ones in play there is nothing to refuse.
        trail.know(.doubtful, of: run(4))
        #expect(try trail.conversations(before: [run(4)]).map(\.id) == [id(1), id(3)])
    }

    // MARK: What there was when it left

    private func leave(_ trail: inout AgentTrail, at second: Int) {
        trail.see(nil, at: day.addingTimeInterval(Double(second)), start + .seconds(second)) { _ in false }
    }

    private func mark(_ size: off_t) -> SessionMark {
        var info = stat()
        info.st_size = size
        return SessionMark(info)
    }

    /// There is no file: its server says when each turn began.
    @Test func `a conversation of Codex goes up to when it left, and with the clock set back nobody can tell`() throws {
        var trail = AgentTrail()
        add(.codex, 1, at: 0, found(1), to: &trail)
        #expect(try trail.conversations(before: []).map(\.end) == [.open])
        leave(&trail, at: 61)
        #expect(trail.leftAgents().isEmpty)
        #expect(try trail.conversations(before: []).map(\.end) == [.before(day.addingTimeInterval(61))])
        // Someone else may have gone on with it at a time that had already been.
        var late = trail
        late.see(nil, at: day.addingTimeInterval(30), start + .seconds(100)) { _ in false }
        #expect(refusal(late) == AgentFailure(.conversationUnreadable, agent: .codex))
        // It came back in the same terminal, and is there.
        add(.codex, 2, at: 100, found(1), to: &trail)
        #expect(try trail.conversations(before: []).map(\.end) == [.open])
    }

    @Test func `nobody tells apart what two Codexes said in the same conversation at the same time`() throws {
        var trail = AgentTrail(), next = AgentTrail(), later = AgentTrail()
        add(.codex, 1, at: 0, found(1), to: &trail)
        leave(&trail, at: 61)
        func neighbor(_ second: Int, _ trail: inout AgentTrail) throws -> ConversationUse {
            let run = ProcessRun(pid: 7, seconds: 1_800_000_000 + Int64(second), microseconds: 0), date = day.addingTimeInterval(Double(second))
            trail.note(SeenAgent(agent: .codex, run: run), at: date, start + .seconds(second))
            trail.know(found(1), of: run, at: date)
            return try #require(trail.use(of: run))
        }
        #expect(try !trail.share(neighbor(70, &later)))
        #expect(refusal(trail) == nil)
        #expect(try trail.share(neighbor(50, &next)))
        #expect(refusal(trail) == AgentFailure(.conversationUnreadable, agent: .codex))
        // Alone in it again: what was said meanwhile is still of the two.
        add(.codex, 2, at: 100, found(1), to: &trail)
        #expect(refusal(trail) == AgentFailure(.conversationUnreadable, agent: .codex))
        leave(&trail, at: 161)
        #expect(refusal(trail) == AgentFailure(.conversationUnreadable, agent: .codex))
    }

    /// Its agent goes to another one, or nobody knows where it is, and the person goes back to it alone.
    @Test(arguments: [Agent.antigravity, .codex], [true, false])
    func `a conversation that two terminals had at once does not go anymore, wherever its agent went`(agent: Agent, isDoubt: Bool) {
        var trail = AgentTrail()
        add(agent, 1, at: 0, found(1), to: &trail)
        let isShared = trail.share(ConversationUse(agent: agent, id: id(1), from: day.addingTimeInterval(30), to: nil))
        trail.know(isDoubt ? .doubtful : found(2), of: run(1))
        add(agent, 2, at: 100, found(1), to: &trail)
        let shared = trail
        #expect(isShared)
        #expect(throws: AgentFailure(.conversationUnreadable, agent: agent)) { try shared.conversations(before: []) }
        // The same id in another agent is another conversation.
        var other = AgentTrail()
        add(.claudeCode, 3, at: 0, found(1), to: &other)
        other.share(id(1), of: run(3))
        add(agent, 4, at: 100, found(1), to: &other)
        #expect(refusal(other) == AgentFailure(.conversationUnreadable, agent: .claudeCode))
    }

    @Test func `where Codex keeps its conversations is asked once, and goes with the time that nobody followed`() {
        var trail = AgentTrail()
        add(.codex, 1, at: 0, nil, to: &trail)
        add(.claudeCode, 2, at: 100, found(2), to: &trail)
        #expect(trail.needsHome(of: run(1)) && !trail.needsHome(of: run(2)) && !trail.needsHome(of: run(3)))
        trail.knowHome("/homes/a", of: run(1))
        trail.knowHome(nil, of: run(1))
        #expect(!trail.needsHome(of: run(1)))
        add(.codex, 3, at: 200, found(1), to: &trail)
        #expect(trail.unfollowed(before: [run(9)]).map(\.home) == ["/homes/a"])
    }

    @Test func `a conversation goes up to where it was when its agent left, and without that it does not go`() throws {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, found(1), to: &trail)
        #expect(try trail.conversations(before: []).map(\.end) == [.open])
        #expect(trail.leftAgents().isEmpty)
        leave(&trail, at: 61)
        let unreadable = AgentFailure(.conversationUnreadable, agent: .claudeCode)
        #expect(refusal(trail) == unreadable)
        // Each one is looked at once, until someone asks.
        let left = trail.leftAgents()
        #expect(left.map(\.conversation?.id) == [id(1)] && left.map(\.gone) == [day.addingTimeInterval(61)])
        #expect(trail.leftAgents().isEmpty && trail.leftAgents(again: true) == left && refusal(trail) == unreadable)
        trail.settle(left[0], .file(mark(10)))
        #expect(try trail.conversations(before: []).map(\.end) == [.at(mark(10))])
        #expect(trail.leftAgents(again: true).isEmpty)

        // In the same terminal again, it goes up to the end of the last time.
        add(.claudeCode, 2, at: 100, found(1), to: &trail)
        #expect(try trail.conversations(before: []).map(\.end) == [.open])
        leave(&trail, at: 161)
        trail.settle(try #require(trail.leftAgents().first), .file(mark(20)))
        #expect(try trail.conversations(before: []).map(\.end) == [.at(mark(20))])

        // What was seen of one conversation says nothing of another that its hook said late.
        let agent = SeenAgent(agent: .antigravity, run: run(3))
        hear(3, by: hook(200), at: 201, from: agent, &trail)
        leave(&trail, at: 210)
        let old = try #require(trail.leftAgents().first)
        hear(4, hasStarted: false, by: hook(209), at: 211, from: agent, &trail)
        trail.settle(old, .file(mark(30)))
        #expect(refusal(trail) == AgentFailure(.conversationUnreadable, agent: .antigravity))
        #expect(trail.leftAgents().map(\.conversation?.id) == [id(4)])
    }

    @Test func `the same conversation in two terminals at once does not go from either, and one after the other it does`() {
        func use(_ from: Int, _ to: Int?) -> ConversationUse {
            ConversationUse(
                agent: .claudeCode, id: id(1), from: day.addingTimeInterval(Double(from)),
                to: to.map { day.addingTimeInterval(Double($0)) }
            )
        }
        func isShared(_ use: ConversationUse, leaving second: Int?) -> Bool {
            var trail = AgentTrail()
            add(.claudeCode, 1, at: 0, found(1), to: &trail)
            if let second {
                leave(&trail, at: second)
                for left in trail.leftAgents() { trail.settle(left, .file(mark(10))) }
            }
            let isShared = trail.share(use)
            #expect(refusal(trail) == (isShared ? AgentFailure(.conversationUnreadable, agent: .claudeCode) : nil))
            return isShared
        }
        #expect(isShared(use(50, nil), leaving: nil) && isShared(use(50, 55), leaving: nil))
        // It was opened before anyone saw that this one had left.
        #expect(isShared(use(60, nil), leaving: 61) && !isShared(use(62, nil), leaving: 61))
        // This process started at 0.
        #expect(!isShared(use(-20, -10), leaving: nil) && isShared(use(-20, 10), leaving: 61))
        var other = use(50, nil)
        other = ConversationUse(agent: .antigravity, id: other.id, from: other.from, to: other.to)
        #expect(!isShared(other, leaving: nil))
    }

    @Test func `one goes to another conversation after it was last seen in the one before`() {
        var trail = AgentTrail()
        add(.claudeCode, 1, at: 0, nil, to: &trail)
        trail.know(found(1), of: run(1), at: day.addingTimeInterval(10))
        #expect(trail.use(of: run(1))?.from == day)
        trail.know(found(1), of: run(1), at: day.addingTimeInterval(20))
        trail.know(found(2), of: run(1), at: day.addingTimeInterval(30))
        #expect(trail.use(of: run(1))?.from == day.addingTimeInterval(20))
        // Antigravity says it as the first thing is sent. If only the end of the turn got here, it began some time before.
        let agent = SeenAgent(agent: .antigravity, run: run(2))
        hear(1, hasStarted: false, by: hook(100), at: 101, from: agent, &trail)
        #expect(trail.use(of: run(2))?.from == day.addingTimeInterval(100))
        hear(2, by: hook(200), at: 201, from: agent, &trail)
        #expect(trail.use(of: run(2))?.from == day.addingTimeInterval(100))
        hear(3, hasStarted: false, by: hook(300), at: 301, from: agent, &trail)
        #expect(trail.use(of: run(2))?.from == day.addingTimeInterval(300))
    }

    @Test func `an Antigravity that was seen to have had nothing is not a doubt anymore`() throws {
        func trace(_ number: Int) -> AntigravitySession.Trace { .init(id: id(number), born: day, changed: day.addingTimeInterval(150)) }
        var trail = AgentTrail()
        add(.antigravity, 2, at: 100, nil, to: &trail)
        leave(&trail, at: 161)
        let left = try #require(trail.leftAgents().first)
        #expect(left.conversation == nil && left.began == day && left.gone == day.addingTimeInterval(161))
        var changed = trail
        trail.settle(left, .silent([]))
        #expect(trail.silent(before: []).isEmpty && refusal(trail) == nil)
        changed.settle(left, .silent([trace(5)]))
        #expect(changed.silent(before: []).map(\.traces) == [[trace(5)]])
        // With the clock set back, its times tell nothing, but for when it was seen.
        trail = AgentTrail()
        add(.antigravity, 2, at: 100, nil, to: &trail)
        trail.see(nil, at: day.addingTimeInterval(20), start + .seconds(161)) { _ in false }
        #expect(trail.leftAgents().map(\.gone) == [.distantFuture])
        #expect(trail.silent(before: []).map(\.began) == [.distantPast] && trail.silent(before: []).map(\.seen) == [day.addingTimeInterval(100)])
    }

    @Test func `what an Antigravity already has in its own conversation is no doubt to it`() throws {
        func trace(_ number: Int, _ second: Double) -> AntigravitySession.Trace {
            .init(id: id(number), born: day, changed: day.addingTimeInterval(second))
        }
        var trail = AgentTrail()
        add(.antigravity, 2, at: 100, nil, to: &trail)
        leave(&trail, at: 161)
        trail.settle(try #require(trail.leftAgents().first), .silent([trace(1, 150), trace(2, 160)]))
        let next = ProcessRun(pid: 3, seconds: run(3).seconds + 200, microseconds: 0)
        func silent(_ agent: Agent, in number: Int, isDoubtful: Bool = false, before trail: AgentTrail) -> [SilentSession] {
            var trail = trail
            trail.note(SeenAgent(agent: agent, run: next), at: day.addingTimeInterval(200), start + .seconds(200))
            trail.know(found(number), of: next)
            if isDoubtful { trail.know(.doubtful, of: next) }
            return trail.silent(before: [next])
        }
        #expect(silent(.antigravity, in: 1, before: trail).map(\.traces) == [[trace(2, 160)]])
        #expect(silent(.antigravity, in: 1, isDoubtful: true, before: trail).map(\.traces?.count) == [2])
        for agent in [Agent.codex, .claudeCode] {
            #expect(silent(agent, in: 1, before: trail).map(\.traces?.count) == [2])
        }
        trail = AgentTrail()
        add(.antigravity, 2, at: 100, nil, to: &trail)
        leave(&trail, at: 161)
        trail.settle(try #require(trail.leftAgents().first), .silent([trace(1, 150)]))
        #expect(silent(.antigravity, in: 1, before: trail).isEmpty)
        // Something came to it after this one was there.
        trail.settle(LeftAgent(run: run(2), conversation: nil, began: day, gone: day), .silent([trace(1, 201)]))
        #expect(silent(.antigravity, in: 1, before: trail).map(\.traces) == [[trace(1, 201)]])
    }

    /// The person goes to another one, and only then the turn of the one before ends.
    @Test func `the end of a turn of another conversation is a doubt, until the next one tells`() throws {
        let agent = SeenAgent(agent: .antigravity, run: run(1)), unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        func started(isListening: Bool = true) -> AgentTrail {
            var trail = AgentTrail()
            hear(1, hasStarted: false, by: hook(10), at: 11, from: agent, &trail)
            trail.hear(
                id(2), hasStarted: false, by: hook(20), isListening: isListening, from: agent, at: day.addingTimeInterval(21), start + .seconds(21)
            )
            return trail
        }
        for isListening in [true, false] {
            var trail = started(isListening: isListening)
            #expect(refusal(trail) == (isListening ? nil : unknown))
            hear(1, by: hook(30), at: 31, from: agent, &trail)
            #expect(refusal(trail) == unknown)
            var gone = trail
            leave(&gone, at: 35)
            for left in gone.leftAgents() { gone.settle(left, .silent([.init(id: id(1), born: day, changed: day.addingTimeInterval(30))])) }
            #expect(refusal(gone) == unknown)
            // It was in the new one all along.
            var stayed = trail
            hear(2, by: hook(40), at: 41, from: agent, &stayed)
            #expect(try stayed.conversations(before: []).map(\.id) == [id(2)] && stayed.use(of: run(1))?.from == day.addingTimeInterval(20))
            hear(1, by: hook(50), at: 51, from: agent, &stayed)
            #expect(refusal(stayed) == unknown)
            // Or it went back.
            hear(1, by: hook(40), at: 41, from: agent, &trail)
            #expect(try trail.conversations(before: []).map(\.id) == [id(1)] && trail.use(of: run(1))?.from == day.addingTimeInterval(20))
        }
        // The two may also get here in the other order.
        var late = AgentTrail()
        hear(1, by: hook(10), at: 11, from: agent, &late)
        hear(1, by: hook(30), at: 31, from: agent, &late)
        hear(2, hasStarted: false, by: hook(29), at: 32, from: agent, &late)
        #expect(refusal(late) == unknown)
        hear(2, by: hook(40), at: 41, from: agent, &late)
        #expect(try late.conversations(before: []).map(\.id) == [id(2)])
        // One that another start already left behind is no news.
        hear(3, hasStarted: false, by: hook(50), at: 51, from: agent, &late)
        hear(1, hasStarted: false, by: hook(49), at: 52, from: agent, &late)
        #expect(try late.conversations(before: []).map(\.id) == [id(3)])
        // Without the first hook of the new one, it takes one more turn. Two others are no better than one.
        var trail = AgentTrail()
        hear(1, by: hook(10), at: 11, from: agent, &trail)
        #expect(refusal(trail) == nil)
        hear(2, by: hook(20), at: 21, from: agent, &trail)
        hear(3, by: hook(30), at: 31, from: agent, &trail)
        #expect(refusal(trail) == unknown)
        hear(3, by: hook(40), at: 41, from: agent, &trail)
        #expect(try trail.conversations(before: []).map(\.id) == [id(3)] && trail.use(of: run(1))?.from == day.addingTimeInterval(20))
    }

    /// Less than what the two clocks are apart by themselves.
    @Test func `with the clock set back a little, a hook is a doubt too`() throws {
        let agent = SeenAgent(agent: .antigravity, run: run(1)), unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        func hook(at second: Double) -> ProcessRun {
            ProcessRun(pid: 5000, seconds: 1_800_000_000 + Int64(second), microseconds: Int32((second - second.rounded(.down)) * 1_000_000))
        }
        for back in [0, 0.5] {
            var trail = AgentTrail()
            func hear(_ number: Int, at second: Double) {
                trail.hear(
                    id(number), hasStarted: false, by: hook(at: second - back), from: agent, at: day.addingTimeInterval(second + 0.05 - back),
                    start + .milliseconds(Int(second * 1000) + 50)
                )
            }
            trail.note(agent, at: day.addingTimeInterval(100), start + .seconds(100))
            hear(1, at: 100.25)
            #expect(refusal(trail) == (back == 0 ? nil : unknown))
        }
    }

    @Test func `one that speaks from the background does not go to the end`() throws {
        var trail = AgentTrail()
        add(.antigravity, 1, at: 0, found(1), to: &trail)
        add(.claudeCode, 2, at: 100, found(2), to: &trail)
        hear(3, hasStarted: false, by: hook(200), at: 200, from: SeenAgent(agent: .antigravity, run: run(1)), &trail)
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
