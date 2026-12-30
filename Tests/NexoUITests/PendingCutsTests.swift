import Foundation
@testable import NexoProtocol
@testable import NexoUI
import Testing

/// What the window keeps of what the person cut, until a service confirms it.
@MainActor
struct PendingCutsTests {
    /// Stands for one connection. Answers when the test says so.
    @MainActor
    private final class Line {
        var answer: CutAnswer? = .done
        var isHeld = false
        private(set) var asked: [Cut] = []
        private var held: [CheckedContinuation<Void, Never>] = []

        var send: PendingCuts.Send {
            { cut in
                self.asked.append(cut)
                if self.isHeld { await withCheckedContinuation { self.held.append($0) } }
                return self.answer
            }
        }

        func release(_ answer: CutAnswer?) {
            self.answer = answer
            isHeld = false
            held.forEach { $0.resume() }
            held = []
        }
    }

    private let cuts = PendingCuts(), line = Line(), next = Line()
    private let wire = UUID(), group = UUID(), terminal = TerminalID(UUID())
    private var member: Cut { .member(terminal, group: group) }

    private func live(_ others: Int, terminalIsOutside isOutside: Bool = false) -> LiveGroup {
        let members = [(terminal, isOutside)] + (0..<others).map { _ in (TerminalID(UUID()), false) }
        return LiveGroup(id: group, project: UUID(), name: "Filtros", members: members.map {
            LiveMember(terminal: $0, isOutside: $1, agent: .claudeCode, role: .asksAndAnswers, isAllowed: true)
        })
    }

    @Test func `with no service there, the next one hears of all that was cut, in order, and only once`() async {
        for cut in [.wire(wire), member, .group(group)] as [Cut] {
            #expect(await cuts.make(cut, within: .seconds(60), nil) == .done && cuts.isOwed(cut))
        }
        #expect(cuts.shown(live(3)) == nil)
        cuts.askAgain(line.send)
        #expect(cuts.isOwed(.wire(wire)))
        #expect(await cuts.settle(wire))
        #expect(await cuts.settle(group))
        #expect(line.asked == [.wire(wire), member, .group(group)])
        #expect(!cuts.isOwed(.wire(wire)) && !cuts.isOwed(member) && !cuts.isOwed(.group(group)))
        // Whatever the person allows from here on is not taken away by any of these.
        cuts.askAgain(next.send)
        #expect(await cuts.settle(wire))
        #expect(next.asked.isEmpty)
    }

    @Test func `what the person allows waits until the old cut is over`() async {
        _ = await cuts.make(.wire(wire), within: .seconds(60), nil)
        line.isHeld = true
        cuts.askAgain(line.send)
        var order: [String] = []
        let allowing = Task {
            #expect(await cuts.settle(wire))
            order.append("allowed")
        }
        #expect(await waitUntil { line.asked.count == 1 })
        order.append("cut")
        line.release(.done)
        await allowing.value
        #expect(order == ["cut", "allowed"])
    }

    @Test func `a connection that ends without an answer says nothing, and the next one is asked`() async {
        line.isHeld = true
        let cutting = Task { await cuts.make(member, within: .seconds(60), line.send) }
        #expect(await waitUntil { line.asked.count == 1 })
        #expect(!cuts.isOwed(member))
        next.isHeld = true
        cuts.askAgain(next.send)
        #expect(cuts.isOwed(member) && cuts.shown(live(2))?.members.count == 2)
        // The old one ends after the new one is there.
        line.release(nil)
        #expect(await cutting.value == .done)
        #expect(await waitUntil { next.asked == [member] })
        #expect(cuts.isOwed(member))
        next.release(.done)
        #expect(await cuts.settle(group))
        #expect(!cuts.isOwed(member) && line.asked == [member] && next.asked == [member])
    }

    @Test func `a service that takes too long counts as one that was not there`() async {
        line.isHeld = true
        #expect(await cuts.make(.group(group), within: .milliseconds(10), line.send) == .done)
        #expect(cuts.isOwed(.group(group)))
        line.release(.done)
        #expect(await cuts.settle(group))
        #expect(!cuts.isOwed(.group(group)) && line.asked.count == 1)
    }

    @Test func `the person hears of a no, unless they were told that it was cut`() async {
        line.answer = .refused
        #expect(await cuts.make(.wire(wire), within: .seconds(60), line.send) == .refused)
        #expect(!cuts.isOwed(.wire(wire)))
        _ = await cuts.make(.wire(wire), within: .seconds(60), nil)
        cuts.askAgain(line.send)
        // Nothing may go by there before it is cut, and the next service is asked.
        #expect(await !cuts.settle(wire))
        #expect(await cuts.settle(group))
        #expect(cuts.isOwed(.wire(wire)))
        cuts.askAgain(next.send)
        #expect(await cuts.settle(wire))
    }

    @Test func `who was taken out does not come back because another one left meanwhile`() async {
        line.answer = .wouldEnd
        // While they are there, the person says what happens to the group.
        #expect(await cuts.make(member, within: .seconds(60), line.send) == .wouldEnd)
        #expect(!cuts.isOwed(member))
        _ = await cuts.make(member, within: .seconds(60), nil)
        #expect(cuts.shown(live(1)) == nil)
        next.isHeld = true
        next.answer = .wouldEnd
        cuts.askAgain(next.send)
        #expect(await waitUntil { next.asked == [member] })
        next.release(.wouldEnd)
        #expect(await waitUntil { next.asked == [member, .group(group)] })
        #expect(cuts.shown(live(1)) == nil)
    }

    @Test func `nothing else is asked of a service before it confirms each cut, also one made meanwhile`() async {
        _ = await cuts.make(.wire(wire), within: .seconds(60), nil)
        line.isHeld = true
        var isConfirmed = false
        let confirming = Task {
            #expect(await cuts.confirm(line.send))
            isConfirmed = true
        }
        #expect(await waitUntil { line.asked.count == 1 })
        _ = await cuts.make(member, within: .seconds(60), nil)
        #expect(!isConfirmed)
        line.release(.done)
        await confirming.value
        #expect(line.asked == [.wire(wire), member] && !cuts.isOwed(.wire(wire)) && !cuts.isOwed(member))
        // With nothing to cut there is nothing to wait for.
        #expect(await cuts.confirm(next.send))
        #expect(next.asked.isEmpty)
    }

    @Test(arguments: [CutAnswer.refused, nil]) func `without the word of the service nothing is confirmed`(answer: CutAnswer?) async {
        _ = await cuts.make(.wire(wire), within: .seconds(60), nil)
        line.answer = answer
        #expect(await !cuts.confirm(line.send))
        #expect(line.asked == [.wire(wire)] && cuts.isOwed(.wire(wire)))
        #expect(await cuts.confirm(next.send))
        #expect(!cuts.isOwed(.wire(wire)))
    }

    @Test func `a group with only one left is confirmed after it is over, and told once`() async {
        _ = await cuts.make(member, within: .seconds(60), nil)
        var asked: [Cut] = [], told: [UUID] = []
        cuts.onLastLeft = { told.append($0) }
        let isConfirmed = await cuts.confirm { cut in
            asked.append(cut)
            return if case .member = cut { .wouldEnd } else { .done }
        }
        #expect(isConfirmed && asked == [member, .group(group)] && told == [group])
        #expect(!cuts.isOwed(member) && !cuts.isOwed(.group(group)))
    }

    @Test func `the window shows a group without the ones that were cut`() async {
        let inside = live(2), outside = live(2, terminalIsOutside: true)
        #expect(cuts.shown(inside) == inside)
        _ = await cuts.make(member, within: .seconds(60), nil)
        #expect(cuts.shown(inside)?.members == Array(inside.members.dropFirst()))
        #expect(cuts.shown(outside)?.members == Array(outside.members.dropFirst()))
        var other = inside
        other.id = UUID()
        #expect(cuts.shown(other) == other)
    }
}
