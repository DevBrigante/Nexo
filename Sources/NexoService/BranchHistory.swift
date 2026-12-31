import Foundation
import NexoProtocol
import NexoStorage
import Synchronization

/// The first HEAD Nexo saw in an opened project of each repository. Moving the folder on the same disk keeps its record.
final class InitialBranches: Sendable {
    private struct Entry: Codable {
        var version = 1
        var branch: String?
    }

    private let folder: PrivateFolder?
    private let memory = Mutex<[String: Entry]>([:])

    init(folder: PrivateFolder?) { self.folder = folder }

    static func identity(of common: String) -> String? {
        var info = stat()
        guard lstat(common, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        let birth = info.st_birthtimespec
        let volume = (try? URL(filePath: common).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        let disk = volume.flatMap(UUID.init(uuidString:))?.uuidString ?? String(info.st_dev)
        return "\(disk)-\(info.st_ino)-\(birth.tv_sec)-\(birth.tv_nsec)"
    }

    /// A detached first HEAD is recorded too. A damaged or unreadable file is never replaced.
    func remember(_ branch: String?, in common: String) {
        guard let key = Self.identity(of: common) else { return }
        memory.withLock { entries in
            guard entries[key] == nil else { return }
            let entry = Entry(branch: branch)
            if let folder {
                let name = key + ".json"
                guard case .missing = folder.read(name, limit: 4096),
                      let data = try? JSONEncoder().encode(entry), (try? folder.write(name, data)) != nil
                else { return }
            }
            entries[key] = entry
        }
    }

    func branch(in common: String) throws(BranchProblem) -> String? {
        guard let key = Self.identity(of: common) else { throw .noPrimary }
        if let entry = memory.withLock({ $0[key] }) { return entry.branch }
        guard let folder else { throw .noPrimary }
        switch folder.read(key + ".json", limit: 4096) {
        case .missing: throw .noPrimary
        case .data(let data):
            guard let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.version == 1,
                  entry.branch.map({ LocalGit.branchName(ofReference: "refs/heads/" + $0)?.utf8.elementsEqual($0.utf8) == true }) != false
            else { throw .noPrimary }
            return entry.branch
        case .unreadable, .invalid: throw .noPrimary
        }
    }
}

struct BranchHistory: GitWorker {
    let git: GitCommand
    let stop: GitCommand.Stop
    let initial: InitialBranches

    private static let settings = [(name: "core.commitGraph", value: "false")]
    private static let historyLimit = 16 << 20

    struct Protection {
        var primary: String?
        var names: [String]
        var canDelete: Bool

        func protects(_ branch: String) -> Bool { names.contains { $0.lowercased() == branch.lowercased() } }
    }

    func protection(
        _ branches: [BranchRecord], _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws -> Protection {
        let answer = try ask(
            ["symbolic-ref", "--no-recurse", "--quiet", "refs/remotes/origin/HEAD"], in: repository.top, until: deadline
        )
        guard answer.isYesOrNo else { throw BranchProblem.noPrimary }
        let reference = answer.text.trimmingCharacters(in: .newlines)
        let prefix = ["refs/remotes/origin/", "refs/heads/"].first { reference.utf8.starts(with: $0.utf8) }
        let origin = prefix.map { String(decoding: reference.utf8.dropFirst($0.utf8.count), as: UTF8.self) }
        let registration = Result { try initial.branch(in: repository.records.common) }
        let names = [origin, "main", "master", try? registration.get()].compactMap { $0 }
        let primary = names.lazy.compactMap { name -> String? in
            if let exact = branches.first(where: { $0.isUsable && $0.isNamed(name) }) { return exact.name }
            let matches = branches.filter { $0.isUsable && $0.name.lowercased() == name.lowercased() }
            return matches.count == 1 ? matches.first?.name : nil
        }.first
        return Protection(primary: primary, names: names, canDelete: primary != nil && (try? registration.map { _ in true }.get()) == true)
    }

    private func mergedIntoPrimary(
        _ primary: BranchRecord, in folder: String, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> Set<Data> {
        let answer = try demand(
            ["for-each-ref", "--format=%(refname)", "--merged=" + primary.commit, "refs/heads/"],
            in: folder, until: deadline, limit: 8 << 20, settings: Self.settings
        )
        return Set(answer.data.split(separator: 10))
    }

    func integratedIn(
        _ branch: BranchRecord, primary: String?, others: [BranchRecord], in folder: String, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> String? {
        let answer = try demand(
            ["for-each-ref", "--sort=refname", "--format=%(refname)", "--contains=" + branch.commit, "refs/heads/"],
            in: folder, until: deadline, limit: 8 << 20, settings: Self.settings
        )
        let references = Set(answer.data.split(separator: 10).map { Data($0) })
        let containing = others.filter { !$0.isNamed(branch.name) && references.contains(Data(("refs/heads/" + $0.name).utf8)) }
        return containing.first { primary.map($0.isNamed) == true }?.name
            ?? containing.min { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }?.name
    }

    func contains(_ start: String, in end: String, folder: String, until deadline: GitCommand.Deadline) throws(WorktreeProblem) -> Bool {
        let answer = try ask(["merge-base", "--is-ancestor", start, end], in: folder, until: deadline, settings: Self.settings)
        guard answer.isYesOrNo else { throw .other }
        return answer.code == 0
    }

    /// Deliberately excludes remote and non-branch refs. Every exclusive commit is kept for the confirmation.
    func exclusive(
        _ commit: String, excluding others: [BranchRecord], in folder: String, until deadline: GitCommand.Deadline
    ) throws(BranchProblem) -> [String] {
        do {
            let shallow = try demand(["rev-parse", "--is-shallow-repository"], in: folder, until: deadline)
            guard shallow.data.elementsEqual("false\n".utf8) else { throw BranchProblem.historyUnavailable }
            let input = Data(([commit] + Set(others.map(\.commit)).map { "^" + $0 }).map { $0 + "\n" }.joined().utf8)
            let answer = try git.run(
                ["rev-list", "--stdin"], in: folder, until: deadline, limit: Self.historyLimit,
                .init(settings: Self.settings, stop: stop, input: input, rejectWarnings: true)
            )
            let commits = answer.text.split(separator: "\n").map(String.init)
            guard answer.code == 0, commits.allSatisfy(GitCommand.isCommit) else { throw BranchProblem.historyUnavailable }
            return commits
        } catch {
            throw .historyUnavailable
        }
    }

    func overview(_ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline) -> BranchOverview? {
        guard let branches = try? localBranches(repository, until: deadline) else { return nil }
        let protection = try? protection(branches, repository, until: deadline)
        let usable = branches.filter(\.isUsable)
        let left = Duration.seconds(max(0, deadline.remaining()))
        guard case .repository(let worktrees, let extent) = git.worktrees(of: repository.top, until: .now + left) else { return nil }
        var size = 0
        let shown = usable.prefix(GitCommand.branchLimit).prefix {
            size += 2 * ($0.name.utf8.count + ($0.worktree?.utf8.count ?? 0)) + 400
            return size <= 4 << 20
        }
        let primary = usable.first { branch in protection?.primary.map(branch.isNamed) == true }
        let merged = primary.flatMap { try? mergedIntoPrimary($0, in: repository.top, until: deadline) }
        let folders = worktrees.map { worktree in
            let count = worktree.branch == nil && worktree.folder == .ready
                ? (try? exclusive(worktree.commit, excluding: usable, in: repository.top, until: deadline))?.count : nil
            return BranchFolder(worktree: worktree, detachedCommits: count)
        }
        var truncated = shown.count < usable.count || extent != .complete
        let rows = shown.map { branch in
            let integration: BranchIntegration
            if let primary, !branch.isNamed(primary.name), merged?.contains(Data(("refs/heads/" + branch.name).utf8)) == true {
                integration = .integrated(inBranch: primary.name)
            } else {
                do {
                    let target = try integratedIn(branch, primary: protection?.primary, others: usable, in: repository.top, until: deadline)
                    integration = target.map { .integrated(inBranch: $0) } ?? .notIntegrated
                } catch {
                    integration = .unknown
                    truncated = true
                }
            }
            return LocalBranch(
                name: branch.name, commit: branch.commit, worktree: branch.worktree, isInUse: branch.isInUse,
                isProtected: protection?.protects(branch.name) == true, integration: integration
            )
        }
        return BranchOverview(
            primary: protection?.primary, branches: rows, folders: folders, isTruncated: truncated, canDelete: protection?.canDelete == true
        )
    }
}
