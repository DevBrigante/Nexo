import Foundation
import NexoProtocol

/// What the person took away. Nothing goes by there again before they allow it.
enum Cut: Hashable, Sendable {
    case wire(UUID)
    case member(TerminalID, group: UUID)
    /// With what was said in it.
    case group(UUID)

    /// The wire or the group that it is about.
    var place: UUID {
        switch self {
        case .wire(let id), .group(let id), .member(_, let id): id
        }
    }
}

enum CutAnswer: Sendable {
    case done
    /// Without this terminal only one would be left in the group, and nothing changed.
    case wouldEnd
    case refused
}

/// The cuts that no service has confirmed. A connection that ends says nothing of the service, which may go on with what it had. So
/// each one is asked again in every connection until there is an answer, and until then the window shows it as cut.
///
/// Only in memory: the next window knows nothing of them.
@MainActor
final class PendingCuts {
    /// `nil` when there was no answer.
    typealias Send = @MainActor (Cut) async -> CutAnswer?

    private struct Pending {
        /// Of the last time it was asked. What comes of an earlier one says nothing.
        var number: Int
        /// While the service has not said what it did.
        var asking: Task<CutAnswer?, Never>?
        /// The person was already told that it is cut. Until then a service that says no is what they hear of.
        var isOwed: Bool
    }

    private var pending: [Cut: Pending] = [:]
    private var lastNumber = 0
    /// The window has nothing of this one from now on.
    var onCut: ((Cut) -> Void)?
    /// This group is about to be cut as well: only one was left in it without the one that the person had taken out.
    var onLastLeft: ((UUID) -> Void)?

    // MARK: What the person does

    /// Without a connection, or without an answer in time, it is as good as done: it stays here until it is.
    func make(_ cut: Cut, within limit: Duration, _ send: Send?) async -> CutAnswer {
        guard let send else {
            owe(cut, nil)
            return .done
        }
        let asking = ask(cut, isOwed: pending[cut]?.isOwed == true, send)
        let answer = await ServiceConnection.race(limit) { await asking.value } ?? nil
        if let answer { return answer }
        // It may have been answered right now, also in the next connection.
        guard pending[cut] != nil else { return await asking.value ?? .done }
        owe(cut)
        return .done
    }

    /// The person was told that they do not have this one, and the service may still make it.
    func owe(_ cut: Cut, _ send: Send?) {
        if let send {
            _ = ask(cut, isOwed: true, send)
        } else {
            lastNumber += 1
            pending[cut] = Pending(number: lastNumber, isOwed: true)
        }
        onCut?(cut)
    }

    private func owe(_ cut: Cut) {
        pending[cut]?.isOwed = true
        onCut?(cut)
    }

    // MARK: What the service has

    /// There is a service again, and whatever it holds goes on as soon as it takes this window as one that sees it. So this comes first.
    /// True when it confirmed every one, also what the person cut meanwhile.
    func confirm(_ send: @escaping Send) async -> Bool {
        while !pending.isEmpty {
            askAgain(send)
            let last = lastNumber
            await answers()
            // It was asked, and it is still not cut.
            if pending.values.contains(where: { $0.number <= last }) { return false }
        }
        return true
    }

    /// Before anything that the service says is shown, and before anything else is asked of it.
    func askAgain(_ send: @escaping Send) {
        for (cut, _) in pending.sorted(by: { $0.value.number < $1.value.number }) { owe(cut, send) }
    }

    /// What the person allows goes only after this, or an old cut could take away what is new. False when something of this wire or
    /// group is still to be cut.
    func settle(_ place: UUID) async -> Bool {
        await answers()
        return !pending.keys.contains { $0.place == place }
    }

    /// Until there is nothing to wait for.
    private func answers() async {
        while !Task.isCancelled, let asking = pending.values.lazy.compactMap(\.asking).first { _ = await asking.value }
    }

    func isOwed(_ cut: Cut) -> Bool { pending[cut]?.isOwed == true }

    /// The group without what is cut in it. `nil` when nothing is left to show.
    func shown(_ group: LiveGroup) -> LiveGroup? {
        guard !isOwed(.group(group.id)) else { return nil }
        let left = group.members.filter { !isOwed(.member($0.terminal, group: group.id)) }
        guard left.count < group.members.count else { return group }
        guard left.count(where: { !$0.isOutside }) > 1 else { return nil }
        var shown = group
        shown.members = left
        return shown
    }

    private func ask(_ cut: Cut, isOwed: Bool, _ send: @escaping Send) -> Task<CutAnswer?, Never> {
        lastNumber += 1
        let number = lastNumber
        let asking = Task {
            let answer = await send(cut)
            take(answer, to: cut, number, send)
            return answer
        }
        pending[cut] = Pending(number: number, asking: asking, isOwed: isOwed)
        return asking
    }

    private func take(_ answer: CutAnswer?, to cut: Cut, _ number: Int, _ send: @escaping Send) {
        guard let known = pending[cut], known.number == number else { return }
        pending[cut]?.asking = nil
        switch (answer, cut) {
        case (.done, _):
            pending[cut] = nil
            onCut?(cut)
        case (nil, _): owe(cut)
        // The person decides what to do about these.
        case (.wouldEnd, _) where !known.isOwed, (.refused, _) where !known.isOwed: pending[cut] = nil
        // Another terminal closed meanwhile. The person took this one out, and there is no group with only the other.
        case (.wouldEnd, .member(_, let group)):
            pending[cut] = nil
            onLastLeft?(group)
            owe(.group(group), send)
        // The next service may say something else.
        case (.wouldEnd, _), (.refused, _): break
        }
    }
}
