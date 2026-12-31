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
    /// Also validates the exact spelling. Worktree names are matched conservatively on case-insensitive disks.
    func localBranches(_ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline)
        throws(WorktreeProblem) -> [BranchRecord] {
        let branches: [BranchRecord]?
        do throws(GitCommand.Failure) {
            branches = try git.branchRecords(of: repository.top, until: deadline, stop: stop)
        } catch {
            throw WorktreeProblem(error)
        }
        guard let branches else { throw .other }
        return branches
    }

    func worktreeList(_ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline)
        throws(WorktreeProblem) -> Data {
        let list = try demand(
            ["worktree", "list", "--porcelain", "-z"], in: repository.top, until: deadline, limit: 1 << 20
        ).data
        guard list.suffix(2).elementsEqual([0, 0]) else { throw .other }
        return list
    }
}
