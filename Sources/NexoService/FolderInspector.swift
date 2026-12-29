import Dispatch
import Foundation
import NexoProtocol

typealias FolderInspecting = @Sendable (String, FolderCheck) async -> FolderReport

/// Looks at the folders of the projects, away from the queue of the terminals: a disk may take forever to answer, and macOS
/// may be asking the person for permission.
actor FolderInspector {
    private let git: GitCommand?
    private let presenceTimeout: Duration
    private let gitTimeout: Duration
    private let work = SlowWork<Job, FolderReport>(label: "nexo.folders")

    /// Something to find out about a folder.
    private struct Job: Hashable {
        enum Step: Hashable {
            case presence, contents
            case git(knownCommit: String?)
        }
        var folder: String
        var step: Step
    }

    init(git: GitCommand?, presenceTimeout: Duration = .seconds(5), gitTimeout: Duration = .seconds(30)) {
        self.git = git
        self.presenceTimeout = presenceTimeout
        self.gitTimeout = gitTimeout
    }

    /// The folders and the Git of this Mac.
    static func local() -> FolderInspecting {
        let inspector = FolderInspector(git: GitCommand())
        return { await inspector.inspect($0, $1) }
    }

    func inspect(_ folder: String, _ check: FolderCheck) async -> FolderReport {
        guard folder.hasPrefix("/"), !folder.utf8.contains(0), folder.utf8.count <= 1024 else { return .missing }
        let presence = await work.perform(Job(folder: folder, step: .presence), within: presenceTimeout, late: .notResponding) {
            Self.presence(of: folder)
        }
        guard case .ready = presence, case .git(let knownCommit) = check else { return presence }

        // Here macOS may ask the person, who needs more time than a disk.
        let contents = await work.perform(Job(folder: folder, step: .contents), within: gitTimeout, late: .notResponding) {
            Self.open(folder)
        }
        guard case .ready(let path, _) = contents else { return contents }
        guard let git else { return .ready(path: path, git: .unreadable) }
        let timeout = gitTimeout
        return await work.perform(
            Job(folder: path, step: .git(knownCommit: knownCommit)), within: timeout, late: .ready(path: path, git: .unreadable)
        ) {
            .ready(path: path, git: git.state(of: path, knownCommit: knownCommit, timeout: timeout))
        }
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
