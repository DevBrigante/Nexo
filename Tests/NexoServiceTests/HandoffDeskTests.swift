import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import Testing

@Suite struct HandoffDeskTests {
    private let now = ContinuousClock.now
    private let terminal = TerminalID()

    private func asker(_ number: Int = 1, in terminal: TerminalID? = nil) -> HandoffAsker {
        HandoffAsker(terminal: terminal ?? self.terminal, order: 1, run: ProcessRun(pid: pid_t(number), seconds: 1, microseconds: 0))
    }

    /// Tells itself apart by its text.
    private func package(_ text: String = "1", leftOutBeginning: Bool = false) -> HandoffPackage {
        HandoffPackage(leftOutBeginning: leftOutBeginning) { _, _ in HandoffPage(text: text, next: nil, wasCut: false) }
    }

    private func start(_ desk: HandoffDesk, _ asker: HandoffAsker, waiter: UUID = UUID(), at second: Int = 0) -> HandoffDesk.Start {
        desk.start(asker, hasWindow: true, waiter: waiter, at: now + .seconds(second)).start
    }

    /// A question that waits.
    private func ask(
        _ desk: HandoffDesk, _ asker: HandoffAsker, text: String = "1", waiter: UUID = UUID(), at second: Int = 0
    ) throws -> HandoffQuestion {
        #expect(start(desk, asker, waiter: waiter, at: second) == .prepare)
        return try #require(desk.ask(waiter, about: package(text), from: [.claudeCode], to: .codex, at: now + .seconds(second)))
    }

    @Test func `a yes is for that process and that text, as many times as it asks`() throws {
        let desk = HandoffDesk(), waiter = UUID()
        let question = try ask(desk, asker(), text: "7", waiter: waiter)
        #expect(question.terminal == terminal && question.from == [.claudeCode] && question.to == .codex)
        #expect(desk.questions == [question] && desk.package(for: asker(), at: now) == nil)
        #expect(desk.answer(question.id, allow: true, at: now) == HandoffDesk.Settled(id: question.id, waiter: waiter))
        #expect(desk.questions.isEmpty)
        for _ in 0..<2 {
            #expect(desk.package(for: asker(), at: now)?.page(nil, 1)?.text == "7" && start(desk, asker()) == .allowed)
        }
        // Even with nobody to ask.
        #expect(desk.start(asker(), hasWindow: false, waiter: UUID(), at: now).start == .allowed)
        // The next agent, or the same one opened again, has nothing.
        #expect(desk.package(for: asker(2), at: now) == nil && start(desk, asker(2)) == .prepare)
        #expect(desk.package(for: asker(), at: now) == nil)
    }

    @Test func `after a no the same process does not get to ask again at once, and in the end never`() throws {
        let desk = HandoffDesk()
        var time = 0
        for count in 1...3 {
            let question = try ask(desk, asker(), at: time)
            #expect(desk.answer(question.id, allow: false, at: now + .seconds(time)) != nil)
            #expect(desk.package(for: asker(), at: now + .seconds(time)) == nil)
            #expect(start(desk, asker(), at: time + 119) == .refused(.denied))
            time += 300
            if count == 3 { #expect(start(desk, asker(), at: time) == .refused(.denied)) }
        }
        #expect(desk.questions.isEmpty)
        // Another process may.
        #expect(start(desk, asker(2), at: time) == .prepare)
    }

    @Test func `only the open question can be answered, and once`() throws {
        let desk = HandoffDesk()
        let question = try ask(desk, asker())
        #expect(desk.answer(UUID(), allow: true, at: now) == nil)
        #expect(desk.answer(question.id, allow: false, at: now) != nil && desk.answer(question.id, allow: true, at: now) == nil)
        #expect(desk.package(for: asker(), at: now) == nil)
    }

    @Test func `a late yes is for the next request of the same process`() throws {
        let desk = HandoffDesk(), waiter = UUID()
        let question = try ask(desk, asker(), waiter: waiter)
        desk.leave(waiter)
        #expect(desk.questions == [question])
        let settled = try #require(desk.answer(question.id, allow: true, at: now))
        #expect(settled.waiter == nil && start(desk, asker()) == .allowed)
    }

    @Test func `the same question goes on, and another process takes its place`() throws {
        let desk = HandoffDesk(), waiter = UUID()
        let question = try ask(desk, asker(), text: "7", waiter: waiter)
        // Somebody waits, whoever it is.
        for other in [asker(), asker(2)] { #expect(start(desk, other) == .refused(.alreadyAsking)) }
        desk.leave(waiter)
        let next = UUID()
        #expect(start(desk, asker(), waiter: next) == .joined && desk.questions == [question])
        desk.leave(next)
        let other = desk.start(asker(2), hasWindow: true, waiter: UUID(), at: now)
        #expect(other.start == .prepare && other.settled == HandoffDesk.Settled(id: question.id, waiter: nil))
        #expect(desk.questions.isEmpty)
        // Another terminal has its own.
        #expect(start(desk, asker(3, in: TerminalID())) == .prepare)
    }

    @Test func `while the text is being written nobody else takes the place, and it can be given up`() throws {
        let desk = HandoffDesk(), waiter = UUID()
        #expect(start(desk, asker(), waiter: waiter) == .prepare && start(desk, asker()) == .refused(.alreadyAsking))
        desk.leave(waiter)
        #expect(desk.ask(waiter, about: package(), from: [.claudeCode], to: .codex, at: now) == nil && desk.questions.isEmpty)
        #expect(start(desk, asker(), waiter: waiter) == .prepare)
        // The agent left meanwhile.
        #expect(desk.end { $0 == asker() }.isEmpty)
        #expect(desk.ask(waiter, about: package(), from: [.claudeCode], to: .codex, at: now) == nil)
    }

    @Test func `the person hears of a refusal once, whoever asks in that terminal, and again much later`() {
        let desk = HandoffDesk()
        func told(_ failure: AgentFailure, _ asker: HandoffAsker, at second: Int = 0) -> HandoffRefusal? {
            desk.refusal(failure, of: asker, from: [.claudeCode, .antigravity, .claudeCode], to: .codex, at: now + .seconds(second))
        }
        let unknown = AgentFailure(.conversationUnknown, agent: .claudeCode)
        let unreadable = AgentFailure(.conversationUnreadable, agent: .claudeCode)
        let expected = HandoffRefusal(terminal: terminal, from: [.claudeCode], to: .codex, reason: .unknown)
        #expect(told(unknown, asker()) == expected)
        #expect(told(unknown, asker(), at: 599) == nil)
        // Another reason is something else to know.
        #expect(told(unreadable, asker())?.reason == .unreadable && told(unreadable, asker()) == nil)
        #expect(told(AgentFailure(.conversationShared, agent: .claudeCode), asker())?.reason == .shared)
        // An agent that is opened again and again is still the same one to the person.
        #expect(told(unknown, asker(2), at: 1) == nil)
        #expect(desk.end { $0 == asker() }.isEmpty)
        #expect(told(unknown, asker(3), at: 599) == nil)
        #expect(told(unknown, asker(4), at: 600) == expected && told(unknown, asker(), at: 601) == nil)
        // Another agent, or another terminal, is something else to know.
        let other = desk.refusal(unknown, of: asker(), from: [], to: .antigravity, at: now + .seconds(601))
        #expect(other?.to == .antigravity)
        #expect(told(unknown, asker(in: TerminalID()), at: 601)?.reason == .unknown)
        desk.forget(terminal)
        #expect(told(unknown, asker(), at: 602) == expected)
        // The person did what they were told to.
        desk.tellAgain(terminal)
        #expect(told(unknown, asker(), at: 603) == expected && told(unknown, asker(), at: 604) == nil)
        // This is about everything that would go.
        let notGathered = HandoffRefusal(terminal: terminal, from: [.claudeCode, .antigravity], to: .codex, reason: .notGathered)
        #expect(told(AgentFailure(.filesUnreadable), asker(4)) == notGathered && told(AgentFailure(.notGathered), asker(4)) == nil)
        #expect(told(AgentFailure(.notGathered), asker(5)) == nil)
        let toResume = HandoffRefusal(terminal: terminal, from: [.antigravity], to: .codex, reason: .toResume)
        let back = AgentFailure(.conversationToResume, agent: .antigravity)
        #expect(told(back, asker(4)) == toResume && told(back, asker(4)) == nil)
        // The rest is between Nexo and the agent, or the person already knows.
        let known: [AgentRefusal] = [
            .conversationUnknown, .conversationToResume, .conversationUnreadable, .conversationShared, .filesUnreadable, .notGathered,
        ]
        for reason in AgentRefusal.allCases where !known.contains(reason) {
            #expect(told(AgentFailure(reason, agent: .claudeCode), asker(3)) == nil)
        }
    }

    @Test func `nobody is asked without a window`() {
        let desk = HandoffDesk()
        #expect(desk.start(asker(), hasWindow: false, waiter: UUID(), at: now).start == .refused(.noWindow))
        #expect(start(desk, asker()) == .prepare)
    }

    @Test func `an agent that does not stop is held back, and the other terminals are not`() throws {
        let desk = HandoffDesk()
        for _ in 0..<30 { #expect(desk.admit(terminal, at: now)) }
        #expect(!desk.admit(terminal, at: now + .seconds(59)) && desk.admit(TerminalID(), at: now))
        #expect(desk.admit(terminal, at: now + .seconds(60)))

        // One that is opened again and again.
        for number in 1...5 {
            let question = try ask(desk, asker(number))
            #expect(desk.answer(question.id, allow: false, at: now) != nil)
        }
        #expect(start(desk, asker(6), at: 599) == .refused(.tooMany) && start(desk, asker(6), at: 600) == .prepare)
        #expect(start(desk, asker(7, in: TerminalID())) == .prepare)
    }

    @Test func `a package ends by itself, counted from its last use`() throws {
        let desk = HandoffDesk()
        let question = try ask(desk, asker())
        #expect(desk.answer(question.id, allow: true, at: now) != nil)
        #expect(desk.package(for: asker(), at: now + .seconds(599)) != nil)
        #expect(desk.expire(at: now + .seconds(1198)).isEmpty && desk.nextEnd == now + .seconds(1199))
        #expect(desk.package(for: asker(), at: now + .seconds(1199)) == nil)
        #expect(desk.expire(at: now + .seconds(1199)).isEmpty && desk.nextEnd == nil)

        let open = try ask(desk, asker(2))
        #expect(desk.answer(open.id, allow: true, at: now + .seconds(600)) == nil)
        #expect(desk.expire(at: now + .seconds(600)).map(\.id) == [open.id] && desk.questions.isEmpty)
    }

    @Test func `what an agent says of itself has a limit of its own, in each terminal`() {
        var limits = HandoffDesk.Limits()
        limits.requests = 1
        limits.notices = 3
        let desk = HandoffDesk(limits: limits), other = TerminalID()
        for _ in 0..<3 { #expect(desk.admitNotice(terminal, at: now)) }
        #expect(!desk.admitNotice(terminal, at: now + .seconds(59)))
        #expect(desk.admitNotice(other, at: now) && desk.admit(terminal, at: now) && !desk.admit(terminal, at: now))
        #expect(desk.admitNotice(terminal, at: now + .seconds(60)))
        for _ in 0..<3 { _ = desk.admitNotice(terminal, at: now + .seconds(60)) }
        desk.forget(terminal)
        #expect(desk.admitNotice(terminal, at: now + .seconds(60)))
    }

    @Test func `with the agent gone, everything of it is gone`() throws {
        let desk = HandoffDesk(), waiter = UUID(), far = asker(3, in: TerminalID())
        let first = try ask(desk, asker())
        #expect(desk.answer(first.id, allow: true, at: now) != nil)
        #expect(desk.end { $0 == asker() }.isEmpty && desk.package(for: asker(), at: now) == nil)

        let second = try ask(desk, asker(2), waiter: waiter), third = try ask(desk, far)
        #expect(desk.end { $0.terminal == terminal } == [HandoffDesk.Settled(id: second.id, waiter: waiter)])
        #expect(desk.questions == [third])
        #expect(desk.endQuestions().map(\.id) == [third.id] && desk.questions.isEmpty)
    }

    @Test func `the question names each agent once, in order, and says what stays`() throws {
        let desk = HandoffDesk(), waiter = UUID()
        #expect(start(desk, asker(), waiter: waiter) == .prepare)
        let agents: [Agent] = [.claudeCode, .antigravity, .claudeCode]
        var package = package(leftOutBeginning: true)
        package.mayMiss = [.codex]
        let question = try #require(desk.ask(waiter, about: package, from: agents, to: .codex, at: now))
        #expect(question.from == [.claudeCode, .antigravity] && question.leftOutBeginning && question.mayMiss == [.codex])
    }
}
