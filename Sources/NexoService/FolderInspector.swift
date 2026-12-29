import Dispatch
import Foundation
import NexoProtocol

typealias FolderInspecting = @Sendable (String, FolderCheck) async -> FolderReport
typealias FolderLooking = @Sendable (String) async -> FolderReport

/// Looks at the folders of the projects, away from the queue of the terminals: a disk may take forever to answer, and macOS
/// may be asking the person for permission.
actor FolderInspector {
    private let git: GitCommand?
    private let presenceTimeout: Duration
    private let gitTimeout: Duration
    /// How long a project waits for Git before it opens without it.
    private let gitPatience: Duration
    /// For what may block.
    private let queue = DispatchQueue(label: "nexo.folders", attributes: .concurrent)

    /// Something to find out about a folder.
    private struct Job: Hashable {
        enum Step: Hashable { case presence, contents }
        var folder: String
        var step: Step
    }

    private struct Repository: Hashable {
        var path: String
        var knownCommit: String?
    }

    private let gitReadings: FreshReadings<Repository, GitState>

    /// Who waits for each job. A job stays here until it ends, even if everyone gave up on it: a stuck disk then holds one
    /// thread, and not one per click.
    private var waiting: [Job: [Int: CheckedContinuation<FolderReport, Never>]] = [:]
    private var lastWaiter = 0

    init(
        git: GitCommand?, presenceTimeout: Duration = .seconds(5), gitTimeout: Duration = .seconds(30),
        gitPatience: Duration = .seconds(10)
    ) {
        self.git = git
        self.presenceTimeout = presenceTimeout
        self.gitTimeout = gitTimeout
        self.gitPatience = gitPatience
        gitReadings = FreshReadings(queue: queue)
    }

    /// The folders and the Git of this Mac.
    static func local() -> FolderInspecting {
        let inspector = FolderInspector(git: GitCommand())
        return { await inspector.inspect($0, $1) }
    }

    /// Only whether this Mac lets Nexo into the folder.
    static func localLook() -> FolderLooking {
        let inspector = FolderInspector(git: nil)
        return { await inspector.look(into: $0) }
    }

    func inspect(_ folder: String, _ check: FolderCheck) async -> FolderReport {
        guard case .git(let knownCommit, let waitsForGit) = check else { return await look(at: folder) }
        let contents = await look(into: folder)
        guard case .ready(let path, _) = contents else { return contents }
        guard let git else { return .ready(path: path, git: .unreadable) }
        return .ready(path: path, git: await read(Repository(path: path, knownCommit: knownCommit), git, waitsForGit))
    }

    /// Asks Git nothing.
    func look(into folder: String) async -> FolderReport {
        let presence = await look(at: folder)
        guard case .ready = presence else { return presence }
        // Here macOS may ask the person, who needs more time than a disk.
        return await perform(Job(folder: folder, step: .contents), within: gitTimeout, late: .notResponding) {
            Self.open(folder)
        }
    }

    private func look(at folder: String) async -> FolderReport {
        guard folder.hasPrefix("/"), !folder.utf8.contains(0), folder.utf8.count <= 1024 else { return .missing }
        return await perform(Job(folder: folder, step: .presence), within: presenceTimeout, late: .notResponding) {
            Self.presence(of: folder)
        }
    }

    /// The folder already opened, and that is what a project needs to come to the screen. So a slow Git is answered with
    /// `notChecked`, except to whoever says that it waits.
    private func read(_ repository: Repository, _ git: GitCommand, _ waitsForGit: Bool) async -> GitState {
        let timeout = gitTimeout, isPatient = waitsForGit || gitPatience >= timeout
        // The reading before is stopped at `timeout`, and it may take a moment more to let go.
        let state = await gitReadings.read(
            repository, within: isPatient ? timeout : gitPatience, afterEarlier: isPatient ? timeout + .seconds(5) : nil
        ) {
            git.state(of: repository.path, knownCommit: repository.knownCommit, timeout: timeout)
        }
        return state ?? (isPatient ? .unreadable : .notChecked)
    }

    // MARK: Waiting

    private func perform(
        _ job: Job, within timeout: Duration, late: FolderReport, _ work: @escaping @Sendable () -> FolderReport
    ) async -> FolderReport {
        lastWaiter += 1
        let waiter = lastWaiter
        let timer = Task {
            try? await Task.sleep(for: timeout, clock: .suspending)
            waiting[job]?.removeValue(forKey: waiter)?.resume(returning: late)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            let isRunning = waiting[job] != nil
            waiting[job, default: [:]][waiter] = continuation
            guard !isRunning else { return }
            queue.async {
                let report = work()
                Task { await self.finish(job, report) }
            }
        }
    }

    private func finish(_ job: Job, _ report: FolderReport) {
        waiting.removeValue(forKey: job)?.values.forEach { $0.resume(returning: report) }
    }

    // MARK: Disk

    private static func presence(of folder: String) -> FolderReport {
        var info = stat()
        guard stat(folder, &info) == 0 else { return problem(errno, folder) }
        return info.st_mode & S_IFMT == S_IFDIR ? .ready(path: folder, git: .notChecked) : .missing
    }

    /// Only opening it for real shows whether macOS lets Nexo in.
    private static func open(_ folder: String) -> FolderReport {
        let descriptor = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return problem(errno, folder) }
        guard let stream = fdopendir(descriptor) else {
            let reason = errno
            close(descriptor)
            return problem(reason, folder)
        }
        defer { closedir(stream) }
        errno = 0
        if readdir(stream) == nil, errno != 0 { return problem(errno, folder) }
        // A shell has to be able to go in.
        guard access(folder, X_OK) == 0 else { return problem(errno, folder) }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { return problem(errno, folder) }
        return .ready(
            path: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self), git: .notChecked
        )
    }

    /// What it means that a path could not be used. Opens nothing.
    static func problem(_ reason: Int32, _ folder: String) -> FolderReport {
        switch reason {
        case EACCES, EPERM: return .denied
        case ENOENT, ENOTDIR, ENAMETOOLONG, ELOOP: return isVolumeMissing(folder) ? .volumeMissing : .missing
        // The disk is there, and does not deliver.
        default: return .notResponding
        }
    }

    private static func isVolumeMissing(_ folder: String) -> Bool {
        let parts = folder.split(separator: "/")
        guard parts.count > 1, parts[0] == "Volumes" else { return false }
        var info = stat()
        return lstat("/Volumes/\(parts[1])", &info) != 0 && errno == ENOENT
    }
}
