import Foundation
import NexoCanvas
import NexoProtocol
import NexoStorage
import Synchronization

/// A single pass over names. No query, index or list of paths survives the panel.
struct ProjectFileSearch: Sendable {
    struct Scope: Equatable, Sendable {
        let folder: String
        let name: String
        /// Nil only while waiting for the first list.
        let report: WorktreeReport?
        var readFailed = false

        // A new commit only changes the displayed title in a detached worktree.
        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.readFailed == rhs.readFailed else { return false }
            if case .repository(let left, let leftExtent) = lhs.report,
               case .repository(let right, let rightExtent) = rhs.report {
                return leftExtent == rightExtent && left.elementsEqual(right) {
                    $0.path.utf8.elementsEqual($1.path.utf8) && $0.title == $1.title
                        && $0.folder == $1.folder && $0.creation == $1.creation
                }
            }
            return lhs.report == rhs.report && lhs.folder.utf8.elementsEqual(rhs.folder.utf8) && lhs.name == rhs.name
        }
    }

    struct File: Equatable, Sendable {
        let path: String
        let name: String
        let worktree: String
        let relative: String
    }

    struct Results: Sendable {
        var files: [File] = []
        var unreadable = false
        var limited = false
        var timedOut = false
        var hasMoreMatches = false
        /// Nothing went wrong: these are not looked into. See `HomeFolder`.
        var hasClosedFolders = false
    }

    struct Limits: Sendable {
        var entries = 250_000
        var bytes = 32 << 20
        // At most 256 KiB of UTF-8 in hits: four strings of at most pathLimit bytes for each.
        var results = 64
        var depth = 64
        var timeout: Duration = .seconds(8)
    }

    var limits = Limits()
    var home = NSHomeDirectory()
    var gitPaths = [
        "/var/db/xcode_select_link/usr/bin", "/Library/Developer/CommandLineTools/usr/bin",
        "/Applications/Xcode.app/Contents/Developer/usr/bin", "/opt/homebrew/bin",
    ]

    // Serialize blocking disk work, even if the previous panel closed while the disk was busy.
    private static let sharedQueue = DispatchQueue(label: "nexo.file-search", qos: .userInitiated)

    var queue = sharedQueue

    func search(_ query: String, in scope: Scope) async -> Results {
        let stop = Mutex(false)
        let (answers, reply) = AsyncStream.makeStream(of: Results.self)
        let deadline = ContinuousClock.now + limits.timeout
        // The normal deadline lets the scan return partial matches. A blocked system call may never return.
        let watchdog = Task {
            do { try await Task.sleep(until: deadline + .seconds(1), clock: .continuous) } catch { return }
            reply.yield(Results(timedOut: true))
        }
        defer {
            stop.withLock { $0 = true }
            watchdog.cancel()
            reply.finish()
        }
        queue.async {
            guard !stop.withLock({ $0 }) else { return }
            let scan = Scan(self, query: query, deadline: deadline, cancelled: { stop.withLock { $0 } })
            reply.yield(scan.search(scope))
        }
        for await answer in answers { return answer }
        return Results()
    }

    /// Confined to the disk queue. Only the best matches, one partial Git record and the directory stack are kept.
    private final class Scan {
        let settings: ProjectFileSearch
        let query: ProjectSearch.Query
        let cancelled: () -> Bool
        let deadline: ContinuousClock.Instant
        var entriesLeft: Int
        var bytesLeft: Int
        var result = Results()
        var matches: [(rank: ProjectSearch.Rank, file: File)] = []
        static let pathLimit = 1024
        /// From the root in use.
        var closed: Set<String> = []

        init(_ settings: ProjectFileSearch, query: String, deadline: ContinuousClock.Instant, cancelled: @escaping () -> Bool) {
            self.settings = settings
            self.query = ProjectSearch.Query(query)
            self.cancelled = cancelled
            self.deadline = deadline
            entriesLeft = settings.limits.entries
            bytesLeft = settings.limits.bytes
        }

        var stopped: Bool {
            if cancelled() { return true }
            if ContinuousClock.now >= deadline {
                result.timedOut = true
                return true
            }
            if entriesLeft < 0 || bytesLeft < 0 {
                result.limited = true
                return true
            }
            return false
        }

        func search(_ scope: Scope) -> Results {
            guard !query.isEmpty, !stopped else { return result }
            result.unreadable = scope.readFailed
            switch scope.report {
            case nil: return Results(unreadable: true)
            case .repository(let trees, let extent):
                guard let git = SystemAgentCLIRunner(baseEnvironment: [:]).findExecutable(named: "git", in: settings.gitPaths) else {
                    return Results(unreadable: true)
                }
                result.limited = extent == .truncated
                if extent == .partial || trees.isEmpty { result.unreadable = true }
                for tree in trees {
                    if stopped { break }
                    guard tree.folder == .ready, tree.creation == .done, validRoot(tree.path) else {
                        result.unreadable = true
                        continue
                    }
                    readGit(git, root: tree.path, project: scope.folder, title: CleanName.withoutControls(tree.title))
                }
            case .noRepository, .unreadable:
                // A Mac without Git also reports an unreadable list. Never fall back to walking a repository.
                guard validRoot(scope.folder) else { return Results(unreadable: true) }
                let root = URL(filePath: scope.folder, directoryHint: .isDirectory).resolvingSymlinksInPath()
                guard outsideGit(root) else { return Results(unreadable: true) }
                closed = HomeFolder.closedFolders(from: root.path, home: settings.home)
                let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                walk(fd, root: scope.folder, title: CleanName.withoutControls(scope.name), prefix: "", depth: 0)
            }
            result.files = matches.map(\.file)
            return result
        }

        private func validRoot(_ path: String) -> Bool {
            path.hasPrefix("/") && !path.utf8.contains(0) && path.utf8.count <= Self.pathLimit
        }

        private func outsideGit(_ folder: URL) -> Bool {
            var path = folder
            while !stopped {
                var info = stat()
                guard lstat(path.appending(path: ".git").path, &info) != 0, errno == ENOENT else { return false }
                if path.pathComponents.count <= 1 { return true }
                path.deleteLastPathComponent()
            }
            return false
        }

        private func consider(_ relative: String, root: String, title: String, fromGit: Bool) {
            entriesLeft -= 1
            guard !stopped else { return }
            let path = (root == "/" ? "/" : root + "/") + relative
            guard path.utf8.count <= Self.pathLimit, title.utf8.count <= Self.pathLimit else { result.limited = true; return }
            let clean = relative.utf8.allSatisfy { (32...126).contains($0) } ? relative : CleanName.withoutControls(relative)
            let bytes = clean.utf8
            let name = bytes.lastIndex(of: UInt8(ascii: "/")).map {
                String(decoding: bytes[bytes.index(after: $0)...], as: UTF8.self)
            } ?? clean
            // Foundation matching can create temporary Objective-C strings on macOS.
            #if canImport(ObjectiveC)
            let rank = autoreleasepool { query.rank(name: name, context: clean) }
            #else
            let rank = query.rank(name: name, context: clean)
            #endif
            guard let rank else { return }
            // Confirm that at least one more matching file exists before reporting a display cutoff.
            if result.hasMoreMatches, let last = matches.last, rank >= last.rank { return }
            if fromGit {
                // Index entries can be absent on disk, or refer to submodules.
                var info = stat()
                guard lstat(path, &info) == 0 else {
                    if errno != ENOENT && errno != ENOTDIR { result.unreadable = true }
                    return
                }
                guard info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFLNK else { return }
            }
            guard !matches.contains(where: { $0.file.path.utf8.elementsEqual(path.utf8) }) else { return }
            let file = File(path: path, name: name.isEmpty ? "Arquivo" : name, worktree: title, relative: clean)
            let index = matches.firstIndex { rank < $0.rank } ?? matches.count
            matches.insert((rank, file), at: index)
            if matches.count > settings.limits.results {
                result.hasMoreMatches = true
                matches.removeLast()
            }
        }

        /// Each child directory is opened relative to the parent descriptor. A link swapped in after the stat cannot be followed.
        private func walk(_ fd: Int32, root: String, title: String, prefix: String, depth: Int) {
            guard fd >= 0 else { result.unreadable = true; return }
            guard let directory = fdopendir(fd) else { close(fd); result.unreadable = true; return }
            defer { closedir(directory) }
            while !stopped {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { result.unreadable = true }
                    return
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(validating: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                guard let name else { result.unreadable = true; entriesLeft -= 1; continue }
                if name == "." || name == ".." || name.lowercased() == ".git" { continue }
                let relative = prefix + name
                var info = stat()
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    result.unreadable = true
                    entriesLeft -= 1
                } else if info.st_mode & S_IFMT == S_IFREG {
                    consider(relative, root: root, title: title, fromGit: false)
                } else {
                    entriesLeft -= 1
                    guard info.st_mode & S_IFMT == S_IFDIR, !stopped else { continue }
                    guard !closed.contains(relative) else {
                        result.hasClosedFolders = true
                        continue
                    }
                    guard depth < settings.limits.depth, relative.utf8.count < Self.pathLimit else {
                        result.limited = true
                        continue
                    }
                    let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                    walk(child, root: root, title: title, prefix: relative + "/", depth: depth + 1)
                }
            }
        }

        private static func validRelativePath(_ record: [UInt8]) -> Bool {
            !record.isEmpty && record.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) && !$0.elementsEqual(".git".utf8)
            }
        }

        private func readGit(_ git: String, root: String, project: String, title: String) {
            // Let Git discover the repository so its ownership and bare-repository checks apply.
            // A linked worktree has a file here, and either may be a link. Never let discovery continue into a parent repository.
            var info = stat()
            guard stat(root + "/.git", &info) == 0,
                  info.st_mode & S_IFMT == S_IFDIR || info.st_mode & S_IFMT == S_IFREG
            else { result.unreadable = true; return }
            closed = HomeFolder.closedFolders(from: root, home: settings.home).filter {
                var info = stat()
                return lstat(root + "/" + $0, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
            // The person chose this one, whatever it is in. Of the folder around it, nothing else is listed.
            let chosen = HomeFolder.path(of: project, from: root).flatMap { path in
                closed.contains { path == $0 || path.hasPrefix($0 + "/") } ? path : nil
            }
            if closed.contains(where: { $0 != chosen }) { result.hasClosedFolders = true }
            if let chosen { list(git, root: root, title: title, only: chosen) }
            if !stopped { list(git, root: root, title: title) }
        }

        /// All that is not closed, or `only` what is in this folder, also inside a closed one.
        private func list(_ git: String, root: String, title: String, only folder: String? = nil) {
            let parent = URL(filePath: root, directoryHint: .isDirectory).resolvingSymlinksInPath().deletingLastPathComponent()
            let closed = folder == nil ? closed.sorted() : [], closedPrefixes = closed.map { Array(($0 + "/").utf8) }
            var record: [UInt8] = []
            var warning = Data()
            // Match GitCommand's read-only protections. Listing names needs no filters, content or user-supplied arguments.
            let fixedSettings = [
                "core.fsmonitor=false", "safe.bareRepository=explicit", "core.hooksPath=/dev/null",
                "core.protectHFS=true", "core.protectNTFS=true", "advice.graftFileDeprecated=false",
                "checkout.workers=1", "submodule.recurse=false", "core.splitIndex=false",
                "core.pager=cat", "core.editor=false", "diff.external=", "diff.submodule=short",
                "diff.suppressBlankEmpty=false", "commit.gpgSign=false", "gpg.program=false",
                "gpg.ssh.program=false", "gpg.x509.program=false",
            ]
            var arguments = ["--literal-pathspecs", "-C", root, "--work-tree=."] + fixedSettings.flatMap { ["-c", $0] }
            arguments += ["ls-files", "--cached", "--others", "--exclude-standard", "--deduplicate", "-z"]
            // Git does not open these, whatever the rules of the repository say. It still lists what the index has of them.
            arguments += closed.map { "--exclude=/\($0)/" } + ["--"]
            // With the slash it goes straight to this one, without opening the ones on the way.
            if let folder { arguments.append(folder + "/") }
            let outcome = SystemAgentCLIRunner.runSynchronously(
                executable: git, arguments: arguments, environment: [
                    "GIT_CEILING_DIRECTORIES": parent.path,
                    "HOME": self.settings.home, "LC_ALL": "C", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
                    "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "none", "GIT_NO_REPLACE_OBJECTS": "1",
                    "GIT_GRAFT_FILE": "/dev/null", "GIT_PAGER": "cat", "GIT_EDITOR": "false", "GIT_EXTERNAL_DIFF": "",
                    "GIT_SSH_COMMAND": "false", "GIT_ASKPASS": "false",
                ], workingDirectory: nil, timeout: deadline - .now, outputLimit: bytesLeft,
                killProcessGroupOnExit: true, isCancelled: { self.stopped }
            ) { bytes, isError in
                self.bytesLeft -= bytes.count
                // Even a successful ls-files may warn that it skipped a directory.
                if isError {
                    warning.append(contentsOf: bytes)
                    let text = String(decoding: warning, as: UTF8.self)
                    if text.contains("warning: could not open directory") || text.contains("warning: could not read directory") {
                        self.result.unreadable = true
                    }
                    // A diagnostic can straddle reads. Keep only enough bytes for its prefix.
                    warning = warning.suffix(64)
                    return
                }
                for byte in bytes {
                    if byte != 0 {
                        if record.count <= Self.pathLimit { record.append(byte) }
                        continue
                    }
                    defer { record.removeAll(keepingCapacity: true) }
                    if self.stopped { return }
                    if record.count > Self.pathLimit { self.result.limited = true; continue }
                    // An untracked nested repository is reported as a directory.
                    if record.last == UInt8(ascii: "/") { continue }
                    if closedPrefixes.contains(where: { record.starts(with: $0) }) { continue }
                    guard let relative = String(validating: record, as: UTF8.self), Self.validRelativePath(record)
                    else { self.result.unreadable = true; continue }
                    self.consider(relative, root: root, title: title, fromGit: true)
                }
            }
            switch outcome {
            case .completed(let answer):
                if answer.exitCode != 0 || !record.isEmpty { result.unreadable = true }
            case .failed(.outputLimitExceeded, _):
                bytesLeft = -1
                result.limited = true
            case .failed(.timedOut, _): result.timedOut = true
            case .failed: if !stopped { result.unreadable = true }
            }
        }
    }
}
