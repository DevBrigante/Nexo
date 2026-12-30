import Foundation
import NexoProtocol

/// The names of the files that changed in the folder of a terminal since the work there began. Only reads, and runs nothing that
/// the repository asks for. What is in the files is never looked at.
struct ChangedFiles: GitWorker {
    static let maxFiles = 500
    private static let maxCommits = 200
    private static let limit = 1 << 20

    let git: GitCommand
    let stop: GitCommand.Stop

    /// The ones without a commit come first. `isWhole` is false with more than `maxFiles`. Without a repository there are none.
    func list(in folder: String, since start: Date, until deadline: GitCommand.Deadline) throws(AgentFailure) -> (files: [HandoffFile], isWhole: Bool) {
        switch GitCommand.repository(around: folder) {
        case .folder: break
        case .none: return ([], true)
        case .unreadable: throw AgentFailure(.filesUnreadable)
        }
        do throws(WorktreeProblem) {
            let off = try programs(in: folder, until: deadline).off
            let status = try demand(
                ["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--ignore-submodules=all"],
                in: folder, until: deadline, limit: Self.limit, settings: off
            )
            let open = Self.uncommitted(inStatus: status.data)
            let head = try ask(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: folder, until: deadline, settings: off)
            // Any other answer is an error, and not a repository without commits.
            guard head.isYesOrNo else { throw WorktreeProblem.other }
            var committed: [String] = []
            if head.code == 0 {
                // By the first parent, and without the merges: what came from other branches is not of this terminal. Without the
                // zone Git guesses what the number is, and may take it for now.
                let log = try demand(
                    [
                        "log", "--first-parent", "--no-merges", "--max-count=\(Self.maxCommits)",
                        "--since=@\(Int(start.timeIntervalSince1970)) +0000", "--format=", "--name-only", "-z", "--no-renames",
                        "--no-ext-diff", "--no-textconv", "HEAD", "--",
                    ],
                    in: folder, until: deadline, limit: Self.limit, settings: off
                )
                committed = Self.names(inLog: log.data)
            }
            return Self.join(open, committed)
        } catch {
            throw AgentFailure(.filesUnreadable)
        }
    }

    static func uncommitted(inStatus data: Data) -> [String] {
        // Two letters and a space come before each name.
        GitCommand.changes(inStatus: data).map { name($0.dropFirst(3)) }
    }

    static func names(inLog data: Data) -> [String] {
        data.split(separator: 0).map { $0.drop { $0 == UInt8(ascii: "\n") } }.filter { !$0.isEmpty }.map(name)
    }

    /// Each name once: one with a change that has no commit counts as that.
    static func join(_ open: [String], _ committed: [String]) -> (files: [HandoffFile], isWhole: Bool) {
        var seen: Set<String> = [], files: [HandoffFile] = []
        for (names, isCommitted) in [(open, false), (committed, true)] {
            for name in names where seen.insert(name).inserted {
                guard files.count < maxFiles else { return (files, false) }
                files.append(HandoffFile(path: name, isCommitted: isCommitted))
            }
        }
        return (files, true)
    }

    /// Nothing in a name may pass for a line of the text around it.
    private static func name(_ bytes: Data.SubSequence) -> String {
        CleanName.withSigns(String(decoding: bytes, as: UTF8.self))
    }
}
