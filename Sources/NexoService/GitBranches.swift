import Foundation
import NexoProtocol

/// One line of what Git has under `refs/heads`.
struct BranchRecord: Equatable {
    /// Without `refs/heads/`.
    var name: String
    var commit: String
    /// A worktree has it.
    var isInUse = false
    /// The folder of that one. `nil` also when the repository tells one that cannot be used.
    var worktree: String?
    /// It goes to the screen and comes back the same, and is a branch of its own.
    var isUsable: Bool

    /// By the bytes: Swift takes as equal two names that Git tells apart.
    func isNamed(_ name: String) -> Bool { self.name.utf8.elementsEqual(name.utf8) }
}

extension GitCommand {
    static let branchLimit = 2000
    /// Of a new one. Each part of a name is also the name of a file, with an ending that Git gives it.
    static let branchNameLimit = 200
    private static let branchListLimit = 8 << 20
    /// Far from what fits in a frame: the names come from the repository, and may be long.
    private static let branchReportLimit = 4 << 20

    /// Blocks its thread until it is done.
    func branches(of folder: String, until deadline: ContinuousClock.Instant) -> BranchReport {
        guard let folder = Self.resolved(folder), case .folder(let top) = Self.repository(around: folder),
              let records = try? branchRecords(of: top, until: Deadline(deadline)) else { return .unreadable }
        let usable = records.filter(\.isUsable)
        var size = 0
        let shown = usable.prefix(Self.branchLimit).prefix {
            // In the answer, a bar or a quote takes two bytes. The rest is for what comes around the two.
            size += 2 * ($0.name.utf8.count + ($0.worktree?.utf8.count ?? 0)) + 64
            return size <= Self.branchReportLimit
        }
        return .branches(
            shown.map { Branch(name: $0.name, isInUse: $0.isInUse, worktree: $0.worktree) },
            isTruncated: shown.count < usable.count
        )
    }

    /// Every one, the newest commits first. It only reads, and is also where Git refuses a repository of somebody else.
    /// `nil` when Git fails or says something else.
    func branchRecords(of top: String, until deadline: Deadline, stop: Stop? = nil) throws(Failure) -> [BranchRecord]? {
        let format = "%(refname)%00%(objectname)%00%(symref)%00%(worktreepath)%00"
        let answer = try run(
            ["for-each-ref", "--sort=-committerdate", "--format=" + format, "refs/heads/"],
            in: top, until: deadline, limit: Self.branchListLimit, Options(stop: stop)
        )
        return answer.code == 0 ? Self.parseBranches(answer.data) : nil
    }

    static func parseBranches(_ data: Data) -> [BranchRecord]? {
        let fields = data.split(separator: 0, omittingEmptySubsequences: false), prefix = Data("refs/heads/".utf8)
        // Four of each one, and what comes after the last.
        guard fields.count % 4 == 1 else { return nil }
        var records: [BranchRecord] = []
        for i in stride(from: 0, to: fields.count - 1, by: 4) {
            // Git ends each one with a line break, which comes here before the next.
            let reference = fields[i].first == UInt8(ascii: "\n") ? fields[i].dropFirst() : fields[i]
            guard reference.starts(with: prefix) else { return nil }
            let name = String(decoding: reference.dropFirst(prefix.count), as: UTF8.self)
            let commit = String(decoding: fields[i + 1], as: UTF8.self)
            let shown = String(validating: reference, as: UTF8.self).flatMap(LocalGit.branchName)
            let folder = String(validating: fields[i + 3], as: UTF8.self).flatMap { isPath($0) && !hasControls($0) ? $0 : nil }
            records.append(BranchRecord(
                name: name, commit: commit, isInUse: !fields[i + 3].isEmpty, worktree: folder,
                // A symbolic one is another name for the branch it leads to.
                isUsable: shown?.utf8.elementsEqual(name.utf8) == true && fields[i + 2].isEmpty && isCommit(commit)
            ))
        }
        return records
    }

    static func hasControls(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// Of a new branch. `check-ref-format` has the last word.
    static func mayName(_ name: String) -> Bool {
        name.utf8.count <= branchNameLimit && name.utf8.first != UInt8(ascii: "-") && !["HEAD", "@"].contains(name)
            && CleanName.withoutControls(name).utf8.elementsEqual(name.utf8)
    }
}
