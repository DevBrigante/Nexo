import Foundation
import NexoProtocol

enum GitWorktreeActivity {
    static let markers: Set<String> = [
        "MERGE_HEAD", "MERGE_AUTOSTASH", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "BISECT_START",
        "rebase-merge", "rebase-apply", "sequencer", "NOTES_MERGE_REF", "NOTES_MERGE_PARTIAL",
    ]

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT && errno != ENOTDIR
    }

    static func isOngoing(in record: String) -> Bool {
        markers.contains { exists(record + "/" + $0) }
    }

    /// Git may temporarily detach HEAD. Check all administrative records, including inaccessible worktrees.
    static func reserves(_ branch: String, in common: String) -> Bool {
        let linked = common + "/worktrees"
        guard !WorktreeCreation.hasLink(in: common, to: "worktrees") else { return true }
        var records = [common]
        if exists(linked) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: linked) else { return true }
            records += names.map { linked + "/" + $0 }
        }
        let names = [branch.lowercased(), "refs/heads/" + branch.lowercased()]
        for record in records {
            guard !WorktreeCreation.hasLink(in: "", to: record) else { return true }
            guard isOngoing(in: record) else { continue }
            let unreadable = markers.contains { marker in
                WorktreeCreation.hasLink(in: record, to: marker)
                    || exists(record + "/" + marker) && access(record + "/" + marker, R_OK) != 0
            }
            guard !unreadable else { return true }
            let applying = record + "/rebase-apply/applying"
            let isApplying = exists(applying)
            if isApplying, LocalGit.content(of: applying) == nil { return true }
            var starts: [String] = []
            if exists(record + "/rebase-merge") { starts.append("rebase-merge/head-name") }
            if !isApplying, exists(record + "/rebase-apply") { starts.append("rebase-apply/head-name") }
            if exists(record + "/BISECT_START") || exists(record + "/BISECT_LOG") { starts.append("BISECT_START") }
            guard let head = LocalGit.content(of: record + "/HEAD") else { return true }
            let attached = head.hasPrefix("ref: ") && isBranchRef(String(head.dropFirst(5)))
            guard attached || GitCommand.isCommit(head) else { return true }
            // An am, merge, cherry-pick or revert belongs to its HEAD, which may be detached.
            if isApplying || starts.isEmpty || !markers.subtracting(["rebase-merge", "rebase-apply", "BISECT_START", "BISECT_LOG"])
                .allSatisfy({ !exists(record + "/" + $0) }) {
                if attached, names.contains(String(head.dropFirst(5)).lowercased()) { return true }
            }
            for start in starts {
                guard let name = LocalGit.content(of: record + "/" + start), !name.isEmpty else { return true }
                if names.contains(name.lowercased()) { return true }
                // A bisect can start from a commit. A rebase of a detached HEAD writes 'detached HEAD'.
                if !isBranchRef(name), name != "detached HEAD",
                   start != "BISECT_START" || !GitCommand.isCommit(name) && !GitCommand.mayName(name) { return true }
            }
            let updates = record + "/rebase-merge/update-refs"
            if exists(updates) {
                guard let text = LocalGit.content(of: updates) else { return true }
                if text.split(separator: "\n").contains(where: { names.contains($0.lowercased()) }) { return true }
            }
        }
        return false
    }

    private static func isBranchRef(_ ref: String) -> Bool {
        guard let branch = LocalGit.branchName(ofReference: ref) else { return false }
        return ref.utf8.elementsEqual(("refs/heads/" + branch).utf8)
    }
}

extension GitWorker {
    /// Of a command that has to go well. Unlike `demand`, it tells an answer that is too large from any other failure.
    func read(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int,
        settings: [(name: String, value: String)] = []
    ) throws(BranchProblem) -> Data {
        let answer: GitCommand.Answer
        do throws(GitCommand.Failure) {
            answer = try git.run(arguments, in: folder, until: deadline, limit: limit, .init(settings: settings, stop: stop))
        } catch {
            throw BranchProblem(error)
        }
        guard answer.code == 0 else { throw answer.branchProblem ?? .git(.other) }
        return answer.data
    }

    /// Also validates the exact spelling. Worktree names are matched conservatively on case-insensitive disks.
    func localBranches(_ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline)
        throws(BranchProblem) -> [BranchRecord] {
        let branches: [BranchRecord]?
        do throws(GitCommand.Failure) {
            branches = try git.branchRecords(of: repository.top, until: deadline, stop: stop)
        } catch {
            throw BranchProblem(error)
        }
        guard let branches else { throw .git(.other) }
        return branches
    }

    func worktreeList(_ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline)
        throws(BranchProblem) -> Data {
        let list = try read(["worktree", "list", "--porcelain", "-z"], in: repository.top, until: deadline, limit: 1 << 20)
        guard list.suffix(2).elementsEqual([0, 0]) else { throw .git(.other) }
        return list
    }

    /// What the local settings say of a branch, in order. Other files of settings remain the user's responsibility.
    func branchSettings(
        _ branch: String, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(BranchProblem) -> [BranchSetting] {
        try BranchSetting.split(
            read(
                ["--git-dir", repository.records.common, "config", "--local", "--no-includes", "--null", "--list"],
                in: repository.top, until: deadline, limit: GitPrograms.limit
            ), branch: branch
        ).own
    }
}

extension BranchProblem {
    init(_ failure: GitCommand.Failure) {
        self = failure == .tooMuch ? .tooLarge : .git(WorktreeProblem(failure))
    }
}

struct BranchSetting: Equatable, Sendable {
    var key: String
    var value: Data?

    /// What ties a branch to another one, unlike its description.
    var isTracking: Bool { ["remote", "merge", "pushremote"].contains(key) }

    /// The settings of a branch and all the others, of the answer to `config --null --list`.
    static func split(_ list: Data, branch: String) throws(BranchProblem) -> (own: [BranchSetting], others: [Data]) {
        let prefix = Data(("branch." + branch + ".").utf8)
        var own: [BranchSetting] = [], others: [Data] = []
        for row in list.split(separator: 0) {
            let fields = row.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false)
            let key = fields[0].dropFirst(prefix.count)
            // Of a branch with a longer name, after another dot.
            guard fields[0].starts(with: prefix), !key.contains(46) else {
                others.append(Data(row))
                continue
            }
            guard !key.isEmpty, key.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
            else { throw .upstreamChanged }
            own.append(BranchSetting(key: String(decoding: key, as: UTF8.self), value: fields.count == 2 ? Data(fields[1]) : nil))
        }
        return (own, others)
    }
}
