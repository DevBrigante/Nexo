import Foundation
import NexoProcess
import NexoProtocol

/// A Codex that was here and whose conversation nobody followed. The person may go back to it later with `nexo codex resume`, and
/// then the server of that one tells when something was asked in each conversation, which is what says whose this time was.
struct UnfollowedCodex: Equatable, Sendable {
    let began: Date
    /// When it was not in front anymore, at the latest.
    let ended: Date
    /// It may have been in one that is written nowhere, and then finding none proves nothing.
    let mayHaveHidden: Bool
    /// Where it kept its conversations. `nil` when the system did not tell.
    var home: String?
    /// The conversations that were known of a Codex after it in this terminal, from the newest. Also the one of who asks. None when
    /// the clock was set meanwhile: the time would be of something else.
    var later: [PastConversation]
}

struct FollowedWork: Equatable, Sendable {
    /// The ones that each passage had.
    var conversations: [Set<String>] = []
    /// Nobody can tell of one of them.
    var isMissing = false
    /// Nexo did not see any of these, and only the ones that had nothing are known as a whole. The person hears of it.
    var mayMiss: Bool { isMissing || conversations.contains { !$0.isEmpty } }
}

extension [PastConversation] {
    /// `found` has the conversations that each of `passages` had. The work in one began with the first Codex that was in it.
    func joining(_ passages: [UnfollowedCodex], _ found: [Set<String>]) -> [PastConversation] {
        map { past in
            let own = zip(passages, found).filter { $1.contains(past.id) }.map(\.0.began)
            guard past.agent == .codex, let first = own.min() else { return past }
            var past = past
            past.began = Swift.min(past.began, first)
            past.hasStarted = true
            return past
        }
    }
}

extension CodexServers {
    /// The conversations that each one was in, by the time of what was asked in them. An empty one was open for nothing: no
    /// conversation of that folder of Codex had any work meanwhile. When nobody can tell, whatever the reason, that holds nothing
    /// back, and the person hears that something may be missing. Whoever reads the ones that go hears what is wrong with them.
    func follow(_ passages: [UnfollowedCodex], until deadline: Deadline, stop: Stop) -> FollowedWork {
        let asking = Asking(servers: self, deadline: deadline, stop: stop)
        defer { asking.end() }
        var found = FollowedWork()
        for passage in passages {
            let own = asking.conversations(of: passage)
            if own == nil { found.isMissing = true }
            found.conversations.append(own ?? [])
        }
        return found
    }

    /// One server for each folder of Codex, for all that is asked.
    private final class Asking {
        private let servers: CodexServers
        private let deadline: Deadline
        private let stop: Stop
        private var open: [String: (connection: CodexConnection, reader: ProcessRun?)] = [:]

        init(servers: CodexServers, deadline: Deadline, stop: Stop) {
            self.servers = servers
            self.deadline = deadline
            self.stop = stop
        }

        func end() {
            for reader in open.values.compactMap(\.reader) { CodexServers.end(reader) }
            open = [:]
        }

        /// `nil` when nobody can tell.
        func conversations(of passage: UnfollowedCodex) -> Set<String>? {
            let time = passage.time
            var own: Set<String> = [], isSure = passage.hasKnownHome && !passage.mayHaveHidden, last: CodexConnection?
            for past in passage.laterAtHome {
                do throws(CodexConnection.Failure) {
                    guard let link = past.codex, let home = link.home else { throw .invalid }
                    let connection = try connection(of: link, home)
                    last = connection
                    switch try connection.hasWork(in: past.id, time) {
                    case .some(true): own.insert(past.id)
                    case .some(false): break
                    case nil: isSure = false
                    }
                } catch {
                    // One where nothing was said is written nowhere, and only the server that has it open knows of it.
                    if past.hasStarted || error != .refused(.notWritten) && error != .refused(.missing) { isSure = false }
                }
            }
            if !own.isEmpty { return own }
            // All of them are of the same folder by now.
            guard isSure, let last else { return nil }
            let known = Set(passage.later.map(\.id))
            do throws(CodexConnection.Failure) {
                for other in try last.changed(since: time.lowerBound) where other.began <= time.upperBound && !known.contains(other.id) {
                    // Someone worked there meanwhile, here or in a terminal that nobody knows. Without the time, that is not known
                    // either.
                    guard try last.hasWork(in: other.id, time) == false else { return nil }
                }
                return []
            } catch {
                return nil
            }
        }

        private func connection(of link: CodexLink, _ home: CodexHome) throws(CodexConnection.Failure) -> CodexConnection {
            if let known = open[home.folder.path] { return known.connection }
            guard deadline.remaining() > 0, !stop.isAsked else { throw .late }
            if link.interface.isAlive, link.hasScreen {
                let connection = try servers.open(link, until: deadline, stop: stop).0
                open[home.folder.path] = (connection, nil)
                return connection
            }
            let (connection, reader) = try servers.openReader(link, until: deadline, stop: stop)
            open[home.folder.path] = (connection, reader)
            return connection
        }
    }
}

extension UnfollowedCodex {
    /// All the seconds that it touches, and none that began after it.
    fileprivate var time: ClosedRange<Int64> { began.second...max(began, ended).second }

    /// Without the ones that are kept in another folder: what was asked there was asked of another Codex.
    fileprivate var laterAtHome: [PastConversation] {
        guard let home else { return later }
        return later.filter { past in past.codex?.home.map { $0.folder.path == home } ?? true }
    }

    fileprivate var hasKnownHome: Bool { home != nil && !laterAtHome.isEmpty }
}

extension Date {
    /// The server tells no less than that.
    var second: Int64 { Int64(timeIntervalSince1970.rounded(.down)) }
}
