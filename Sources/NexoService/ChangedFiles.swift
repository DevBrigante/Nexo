import Foundation
import NexoHandoff
import NexoProtocol

/// Where the folder of a terminal is in its repository, and the names of the files that changed there since the work began. Only
/// reads, and runs nothing that the repository asks for. What is in the files is never looked at.
struct ChangedFiles: GitWorker {
    static let maxFiles = 500
    private static let maxCommits = 200
    private static let limit = 1 << 20

    let git: GitCommand
    let stop: GitCommand.Stop

    /// The ones without a commit come first. `isWhole` is false with more than `maxFiles`. Without a repository there are none.
    func list(in folder: String, since start: Date, until deadline: GitCommand.Deadline) throws(AgentFailure) -> FolderChanges {
        switch GitCommand.repository(around: folder) {
        case .folder: break
        case .none: return FolderChanges()
        case .unreadable: throw AgentFailure(.filesUnreadable)
        }
        do throws(WorktreeProblem) {
            let off = try programs(in: folder, until: deadline).off
            // Also when the branch has no commit yet.
            let reference = try ask(["symbolic-ref", "--quiet", "HEAD"], in: folder, until: deadline, settings: off)
            guard reference.isYesOrNo else { throw WorktreeProblem.other }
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
            guard let place = Self.head(reference: reference.code == 0 ? reference.data : nil, commit: head.code == 0 ? head.data : nil)
            else { throw WorktreeProblem.other }
            let (files, isWhole) = Self.join(open, committed)
            return FolderChanges(head: place, files: files, isWhole: isWhole)
        } catch {
            throw AgentFailure(.filesUnreadable)
        }
    }

    /// The branch is cleaned here for good: the question and the text say the same. One with nothing to see in its name counts as
    /// none. `nil` when there is neither.
    static func head(reference: Data?, commit: Data?) -> HandoffHead? {
        let name = reference.flatMap { LocalGit.branchName(ofReference: String(decoding: $0, as: UTF8.self)) }
        if let name = name.flatMap(HandoffText.branchName) { return .branch(name) }
        guard let commit = commit.map({ String(decoding: $0.prefix { $0 != UInt8(ascii: "\n") }, as: UTF8.self) }),
              GitCommand.isCommit(commit) else { return nil }
        return .commit(String(commit.prefix(7)))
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
