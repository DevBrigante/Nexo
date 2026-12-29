import Foundation
import NexoProtocol

typealias WorktreeReading = @Sendable (_ folder: String) async -> WorktreeReport

/// Reads the worktrees of a project, away from the queue of the terminals.
struct WorktreeReader: Sendable {
    private let git: GitCommand?
    private let timeout: Duration
    private let work = SlowWork<String, WorktreeReport>(label: "nexo.worktrees")

    init(git: GitCommand?, timeout: Duration = .seconds(5)) {
        self.git = git
        self.timeout = timeout
    }

    /// The Git of this Mac.
    static func local() -> WorktreeReading {
        let reader = WorktreeReader(git: GitCommand())
        return { await reader.read($0) }
    }

    func read(_ folder: String) async -> WorktreeReport {
        guard let git, GitCommand.isPath(folder) else { return .unreadable }
        return await work.perform(folder, within: timeout, late: .unreadable) { [timeout] in
            git.worktrees(of: folder, timeout: timeout)
        }
    }
}

extension GitCommand {
    static let worktreeLimit = 200
    static let pathLimit = 1024
    private static let listLimit = 1 << 20

    /// Absolute, and short enough for macOS to open.
    static func isPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) && path.utf8.count <= pathLimit
    }

    /// Blocks its thread until it is done, up to `timeout` for everything.
    ///
    /// `worktree list` only reads: it runs no hook and no filter, and `run` turns off the rest that a repository may ask for.
    func worktrees(of folder: String, timeout: Duration) -> WorktreeReport {
        let deadline = ContinuousClock.now + timeout
        // Through a link, the repository is above the real folder, and not above the link.
        guard let folder = Self.resolved(folder) else { return .unreadable }
        guard let top = Self.repositoryFolder(around: folder) else { return .noRepository }
        guard let answer = run(["worktree", "list", "--porcelain", "-z"], in: folder, until: deadline, limit: Self.listLimit),
              answer.code == 0
        else { return .unreadable }

        var worktrees = Self.parseWorktrees(answer.data), current: (index: Int, depth: Int)?
        // Of a submodule, Git tells where it keeps the repository, and not where the files are.
        if let main = worktrees.first, main.isMain, let kept = Self.gitFolder(of: top), kept == Self.resolved(main.path) {
            worktrees[0].path = top
        }
        for i in worktrees.indices {
            worktrees[i].folder = Self.condition(of: worktrees[i].path)
            guard let path = Self.resolved(worktrees[i].path) else { continue }
            let depth = path.utf8.count
            if Self.contains(path, folder), depth > current?.depth ?? 0 { current = (i, depth) }
        }
        if let current { worktrees[current.index].isCurrent = true }
        guard worktrees.count > Self.worktreeLimit else { return .repository(worktrees, truncated: false) }
        var first = Array(worktrees.prefix(Self.worktreeLimit))
        // The one of the project always has a place. The main one is the first.
        if let current, current.index >= Self.worktreeLimit { first[Self.worktreeLimit - 1] = worktrees[current.index] }
        return .repository(first, truncated: true)
    }

    /// Each value ends in a zero byte, and so does each worktree. A repository may come from anyone: one with a path that
    /// cannot be used is left out, and takes no other with it.
    static func parseWorktrees(_ data: Data) -> [Worktree] {
        var worktrees: [Worktree] = [], values: [Data.SubSequence] = [], isFirst = true
        for value in data.split(separator: 0, omittingEmptySubsequences: false) {
            guard value.isEmpty else {
                values.append(value)
                continue
            }
            guard !values.isEmpty else { continue }
            if let worktree = parseWorktree(values, isMain: isFirst) { worktrees.append(worktree) }
            // Git tells the main one first, also when it is not a folder one can work in.
            isFirst = false
            values = []
        }
        return worktrees
    }

    private static func parseWorktree(_ values: [Data.SubSequence], isMain: Bool) -> Worktree? {
        func value(_ name: String) -> Data.SubSequence? {
            let prefix = Data((name + " ").utf8)
            return values.first { $0.starts(with: prefix) }?.dropFirst(prefix.count)
        }
        guard !values.contains(where: { $0.elementsEqual("bare".utf8) }),
              let path = value("worktree").flatMap({ String(validating: $0, as: UTF8.self) }), isPath(path),
              let commit = value("HEAD").map({ String(decoding: $0, as: UTF8.self) }), isCommit(commit)
        else { return nil }
        let branch = value("branch").flatMap { LocalGit.branchName(ofReference: String(decoding: $0, as: UTF8.self)) }
        return Worktree(path: path, branch: branch, commit: commit, isMain: isMain)
    }

    /// Whether a shell can go in. Looks at the folder without opening it, so that macOS has nothing to ask the person.
    private static func condition(of path: String) -> Worktree.Folder {
        var info = stat()
        if stat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { return .missing }
            if access(path, X_OK) == 0 { return .ready }
        }
        return switch FolderInspector.problem(errno, path) {
        case .ready, .missing: .missing
        case .volumeMissing: .volumeMissing
        case .denied: .denied
        case .notResponding: .notResponding
        }
    }

    private static func gitFolder(of top: String) -> String? {
        var info = stat()
        guard stat(top + "/.git", &info) == 0 else { return nil }
        return LocalGit.gitFolder(top, info.st_mode).flatMap(resolved)
    }

    /// Without links.
    private static func resolved(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func contains(_ folder: String, _ path: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? folder : folder + "/")
    }
}
