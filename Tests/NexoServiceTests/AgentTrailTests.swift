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
        trail.see(nil, at: day.addingTimeInterval(61), start + .seconds(61)) { _ in false }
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

    private func refusal(_ trail: AgentTrail) -> AgentFailure? {
        do throws(AgentFailure) { _ = try trail.conversations(before: []) } catch { return error }
        return nil
    }

    /// The clock goes from 100 to 90. Whichever comes first, by their times the one of before would be the last.
    @Test func `with the clock set back a hook is a doubt, until one that can only be later`() throws {
        let agent = SeenAgent(agent: .antigravity, run: run(1)), unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        func hear(
            _ number: Int, by hook: ProcessRun, at second: Double, uptime: Double, _ trail: inout AgentTrail
        ) {
            trail.hear(id(number), hasStarted: true, by: hook, from: agent, at: day.addingTimeInterval(second), start + .seconds(uptime))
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

        // The one that it was already in is no news. One that goes on, or goes ahead, is no trouble.
        trail = AgentTrail()
        hear(1, by: hook(100), at: 101, uptime: 101, &trail)
        hear(1, by: hook(90), at: 91, uptime: 102, &trail)
        #expect(refusal(trail) == nil)
        trail = AgentTrail()
        hear(1, by: hook(100), at: 101, uptime: 101, &trail)
        hear(2, by: hook(4000), at: 4001, uptime: 102, &trail)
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
        #expect(trail.silent(before: []) == [SilentSession(agent: .antigravity, run: run(2), began: day, ended: nil)])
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
        hear(4, by: hook(209), at: 211, from: agent, &trail)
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
        // With the clock set back, its times tell nothing.
        trail = AgentTrail()
        add(.antigravity, 2, at: 100, nil, to: &trail)
        trail.see(nil, at: day.addingTimeInterval(20), start + .seconds(161)) { _ in false }
        #expect(trail.leftAgents().map(\.gone) == [.distantFuture])
        #expect(trail.silent(before: []).map(\.began) == [.distantPast])
    }

    @Test func `a hook says which conversations are of its agent, for as long as that one was there`() {
        let trace = { AntigravitySession.Trace(id: id(1), born: self.day, changed: self.day.addingTimeInterval($0)) }
        var trail = AgentTrail()
        hear(1, by: hook(10), at: 11, from: SeenAgent(agent: .antigravity, run: run(1)), &trail)
        hear(2, by: hook(20), at: 21, from: SeenAgent(agent: .antigravity, run: run(1)), &trail)
        #expect(trail.claims.count == 1 && trail.claims[0].ids == [id(1), id(2)])
        #expect(trail.claims[0].explains(trace(5)) && trail.claims[0].explains(trace(500)) && !trail.claims[0].explains(trace(-1)))
        leave(&trail, at: 100)
        #expect(trail.claims[0].explains(trace(99)) && !trail.claims[0].explains(trace(101)))
        #expect(!trail.claims[0].explains(.init(id: id(3), born: day, changed: day.addingTimeInterval(50))))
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
