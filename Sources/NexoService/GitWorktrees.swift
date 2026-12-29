import Foundation
import NexoProtocol

typealias WorktreeReading = @Sendable (_ folder: String) async -> WorktreeReport
typealias WorktreeChecking = @Sendable (_ folder: String, _ claim: WorktreeClaim) async -> Bool
/// As `FolderPlace.rest`.
typealias FolderPlacing = @Sendable (_ path: String, _ folder: String) async -> String?

/// Reads the worktrees of a project, away from the queue of the terminals.
struct WorktreeReader: Sendable {
    /// For everything, also the reading before when it still has the disk.
    static let limit = Duration.seconds(5)

    private struct Check: Hashable {
        var folder: String
        var claim: WorktreeClaim
    }

    private struct Pair: Hashable {
        var path: String
        var folder: String
    }

    private let git: GitCommand?
    private let timeout: Duration
    private let lists: FreshReadings<String, WorktreeReport>
    private let checks: FreshReadings<Check, Bool>
    private let places: FreshReadings<Pair, String?>

    init(git: GitCommand?, timeout: Duration = WorktreeReader.limit) {
        self.git = git
        self.timeout = timeout
        let queue = DispatchQueue(label: "nexo.worktrees", attributes: .concurrent)
        lists = FreshReadings(queue: queue)
        checks = FreshReadings(queue: queue)
        places = FreshReadings(queue: queue)
    }

    /// The Git of this Mac.
    static func local() -> WorktreeReading {
        let reader = WorktreeReader(git: GitCommand())
        return { await reader.read($0) }
    }

    /// The disk of this Mac, which is all it takes.
    static func localCheck() -> WorktreeChecking {
        let reader = WorktreeReader(git: nil)
        return { await reader.isStill($0, $1) }
    }

    static func localPlace() -> FolderPlacing {
        let reader = WorktreeReader(git: nil)
        return { await reader.place(of: $0, in: $1) }
    }

    func read(_ folder: String) async -> WorktreeReport {
        guard let git, GitCommand.isPath(folder) else { return .unreadable }
        let report = await lists.read(folder, within: timeout) { [timeout] in
            // From here, and not from the request: it is also for whoever asked later.
            git.worktrees(of: folder, until: ContinuousClock.now + timeout)
        }
        return report ?? .unreadable
    }

    /// Whether the folder is what the person chose. Not when nobody can tell.
    func isStill(_ folder: String, _ claim: WorktreeClaim) async -> Bool {
        guard GitCommand.isPath(folder), GitCommand.isPath(claim.project) else { return false }
        return await checks.read(Check(folder: folder, claim: claim), within: timeout) {
            GitCommand.isWorktree(folder, claim)
        } ?? false
    }

    /// Asks the disk only when the way they are written does not tell. Without an answer, they are not one in the other: it
    /// is for a `path` that was just there, so only the disk of `folder` is stuck, which is then another one.
    func place(of path: String, in folder: String) async -> String? {
        if let rest = FolderPlace.writtenRest(of: path, in: folder) { return rest }
        let rest = await places.read(Pair(path: path, folder: folder), within: timeout) {
            FolderPlace.rest(of: path, in: folder)
        }
        return rest ?? nil
    }
}

extension GitCommand {
    static let worktreeLimit = 200
    static let pathLimit = 1024
    private static let listLimit = 1 << 20

    /// Absolute, and short enough for macOS to open.
    static func isPath(_ path: String) -> Bool {
        FolderPlace.isAbsolute(path) && !path.utf8.contains(0) && path.utf8.count <= pathLimit
    }

    /// Of a path or of a reference. By the bytes, as the disk does: a mark after a bar makes one character with it.
    static func parts(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The entries of a `status -z` without renames and with every new file, but for the ones that the Finder leaves in any folder
    /// it opens. Only while Git does not know them: one that somebody put in a commit is a file as any other.
    static func changes(inStatus data: Data) -> [Data] { data.split(separator: 0).filter { !isOfFinder($0) } }

    static func isOfFinder(_ change: Data) -> Bool {
        let new = Data("?? ".utf8)
        return change.starts(with: new)
            && change.dropFirst(new.count).split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).last == Data(".DS_Store".utf8)
    }

    /// Blocks its thread until it is done, and starts nothing after `deadline`.
    ///
    /// `worktree list` only reads: it runs no hook and no filter, and `run` turns off the rest that a repository may ask for.
    func worktrees(of folder: String, until deadline: ContinuousClock.Instant) -> WorktreeReport {
        // Through a link, the repository is above the real folder, and not above the link.
        guard let folder = Self.resolved(folder) else { return .unreadable }
        let top: String
        switch Self.repository(around: folder) {
        case .folder(let found): top = found
        case .none: return .noRepository
        case .unreadable: return .unreadable
        }
        guard let answer = run(["worktree", "list", "--porcelain", "-z"], in: folder, until: deadline, limit: Self.listLimit),
              answer.code == 0, let records = WorktreeRecords(top: top)
        else { return .unreadable }

        let parsed = Self.parseWorktrees(answer.data)
        var worktrees = parsed.worktrees
        // Of a submodule, Git tells where it keeps the repository, and not where the files are.
        if let main = worktrees.first, main.isMain, main.path != top, Self.resolved(main.path) == records.common,
           let folder = mainFolder(records, askedFrom: top, until: deadline) {
            worktrees[0].path = folder
        }
        var current = worktrees.firstIndex { $0.path == top }
        let isTruncated = worktrees.count > Self.worktreeLimit
        // Before the disk is asked about each one. The main one is the first, and the one of the project always has a place.
        if isTruncated {
            let last = Self.worktreeLimit - 1
            if let found = current, found > last {
                worktrees[last] = worktrees[found]
                current = last
            }
            worktrees.removeLast(worktrees.count - Self.worktreeLimit)
        }
        for i in worktrees.indices {
            guard ContinuousClock.now < deadline else { return .unreadable }
            if current == nil, Self.resolved(worktrees[i].path) == top { current = i }
            (worktrees[i].folder, worktrees[i].identity) = Self.look(at: worktrees[i], records)
        }
        if let current { worktrees[current].isCurrent = true }
        return .repository(worktrees, isTruncated ? .truncated : parsed.isWhole && current != nil ? .complete : .partial)
    }

    /// Where the files of the main worktree are, when its repository is kept somewhere else. Only a submodule has that written
    /// there. For any other, only the folder itself knows its repository.
    private func mainFolder(
        _ records: WorktreeRecords, askedFrom top: String, until deadline: ContinuousClock.Instant
    ) -> String? {
        if records.owner(of: top) == .main { return top }
        guard let answer = run(
            ["--git-dir", records.common, "rev-parse", "--show-toplevel"], in: top, until: deadline, limit: Self.pathLimit + 1
        ), answer.code == 0, answer.data.last == UInt8(ascii: "\n"),
            let folder = String(validating: answer.data.dropLast(), as: UTF8.self), Self.isPath(folder),
            // Without anything written, Git answers the folder it was asked from.
            records.owner(of: folder) == .main
        else { return nil }
        return folder
    }

    /// Whether this folder is the worktree of the claim. Starts no process.
    static func isWorktree(_ folder: String, _ claim: WorktreeClaim) -> Bool {
        guard let project = resolved(claim.project), case .folder(let top) = repository(around: project),
              let records = WorktreeRecords(top: top) else { return false }
        return switch records.owner(of: folder) {
        case .main: claim.identity == nil || claim.identity == Worktree.mainIdentity
        case .linked(let identity): claim.identity == nil || claim.identity == identity
        case .other, .unreadable: false
        }
    }

    /// Each value ends in a zero byte, and so does each worktree. A repository may come from anyone: one with a path that
    /// cannot be used is left out, and takes no other with it. `isWhole` is false then, and also when the text ends too soon.
    static func parseWorktrees(_ data: Data) -> (worktrees: [Worktree], isWhole: Bool) {
        var worktrees: [Worktree] = [], values: [Data.SubSequence] = [], isFirst = true
        var isWhole = data.suffix(2).elementsEqual([0, 0])
        for value in data.split(separator: 0, omittingEmptySubsequences: false) {
            guard value.isEmpty else {
                values.append(value)
                continue
            }
            guard !values.isEmpty else { continue }
            if let worktree = parseWorktree(values, isMain: isFirst) {
                worktrees.append(worktree)
            } else if !(isFirst && isBare(values)) {
                isWhole = false
            }
            // Git tells the main one first, also when it is not a folder one can work in.
            isFirst = false
            values = []
        }
        return (worktrees, isWhole)
    }

    /// Also of one that `parseWorktrees` leaves out. The disk of a Mac does not tell `Feat` from `feat`.
    static func hasWorktree(of branch: String, in data: Data) -> Bool {
        let field = "branch refs/heads/\(branch)".lowercased()
        return data.split(separator: 0).contains { String(decoding: $0, as: UTF8.self).lowercased() == field }
    }

    /// Instead of the main worktree, the entry of a repository that has none.
    private static func isBare(_ values: [Data.SubSequence]) -> Bool { values.contains { $0.elementsEqual("bare".utf8) } }

    private static func parseWorktree(_ values: [Data.SubSequence], isMain: Bool) -> Worktree? {
        func value(_ name: String) -> Data.SubSequence? {
            let prefix = Data((name + " ").utf8)
            return values.first { $0.starts(with: prefix) }?.dropFirst(prefix.count)
        }
        guard !isBare(values),
              let path = value("worktree").flatMap({ String(validating: $0, as: UTF8.self) }), isPath(path),
              let commit = value("HEAD").map({ String(decoding: $0, as: UTF8.self) }), isCommit(commit)
        else { return nil }
        let branch = value("branch").flatMap { LocalGit.branchName(ofReference: String(decoding: $0, as: UTF8.self)) }
        let isWhole = !WorktreeCreation.unfinishedLocks.contains { values.contains(Data("locked \($0)".utf8)) }
        return Worktree(path: path, branch: branch, commit: commit, isMain: isMain, creation: isWhole ? .done : .unfinished)
    }

    /// Whether a shell can go in, and which worktree it finds there.
    private static func look(at worktree: Worktree, _ records: WorktreeRecords) -> (Worktree.Folder, identity: String?) {
        let path = worktree.path
        var info = stat()
        guard stat(path, &info) == 0 else { return (problem(errno, path), nil) }
        guard info.st_mode & S_IFMT == S_IFDIR else { return (.missing, nil) }
        guard access(path, X_OK) == 0 else { return (problem(errno, path), nil) }
        return switch records.owner(of: path) {
        case .main where worktree.isMain: (.ready, Worktree.mainIdentity)
        case .linked(let identity) where !worktree.isMain: (.ready, identity)
        // Something else came to the place of the one Git still has here.
        case .main, .linked, .other: (.missing, nil)
        case .unreadable(let reason): (problem(reason, path), nil)
        }
    }

    private static func problem(_ reason: Int32, _ path: String) -> Worktree.Folder {
        switch FolderInspector.problem(reason, path) {
        case .ready, .missing: .missing
        case .volumeMissing: .volumeMissing
        case .denied: .denied
        case .notResponding: .notResponding
        }
    }

    /// Without links.
    static func resolved(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
