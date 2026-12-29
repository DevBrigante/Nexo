import Foundation
import NexoProtocol
import Synchronization

/// Reads the branch of a folder straight from the files of Git, without running `git`.
///
/// Runs away from the `ServiceCore` queue: a network disk that hangs would stop every terminal.
final class LocalGit: Sendable {
    private static let fileLimit = 4 << 10
    private static let nameLimit = 255

    private let timeout: Duration
    private let read: @Sendable (String) -> String?
    private let queue: DispatchQueue
    private let folders = Mutex<[String: Folder]>([:])

    enum Answer: Equatable {
        /// `nil` outside Git and on any failure.
        case branch(String?)
        /// The disk took too long, and nothing is known.
        case late
    }

    private enum Step {
        case started, ended(String?)
    }

    /// A folder with a thread of its own, which goes through one reading at a time. So a stuck disk never holds more than one.
    private struct Folder {
        /// Who gets the next reading. The one going on may have looked before the branch changed, and is not for those who
        /// ask later.
        var waiting: [UUID: AsyncStream<Step>.Continuation] = [:]
        var isReading = false
    }

    init(
        timeout: Duration = .seconds(1), queue: DispatchQueue = DispatchQueue(label: "nexo.git", attributes: .concurrent),
        read: @escaping @Sendable (String) -> String? = LocalGit.readHead
    ) {
        self.timeout = timeout
        self.queue = queue
        self.read = read
    }

    /// The branch, or the start of the commit when there is none. `nil` outside Git, on any failure and past the timeout.
    func head(of folder: String) async -> String? {
        if case .branch(let branch) = await look(at: folder) { branch } else { nil }
    }

    /// Always from a reading that starts after this. The timeout is for the disk: on a busy Mac a thread may take long to come,
    /// and that says nothing about the folder.
    func look(at folder: String) async -> Answer {
        let id = UUID(), (steps, step) = AsyncStream.makeStream(of: Step.self)
        ask(folder, id, step)
        var limit: Task<Void, Never>?
        defer {
            limit?.cancel()
            folders.withLock { _ = $0[folder]?.waiting.removeValue(forKey: id) }
        }
        for await next in steps {
            switch next {
            case .ended(let branch): return .branch(branch)
            case .started:
                guard limit == nil else { continue }
                limit = Task { [timeout] in
                    try? await Task.sleep(for: timeout)
                    step.finish()
                }
            }
        }
        return .late
    }

    private func ask(_ folder: String, _ id: UUID, _ step: AsyncStream<Step>.Continuation) {
        let isNew = folders.withLock { folders in
            let isNew = folders[folder] == nil
            folders[folder, default: Folder()].waiting[id] = step
            // Whoever waits for the reading before this one is already waiting for the disk.
            if folders[folder]?.isReading == true { step.yield(.started) }
            return isNew
        }
        guard isNew else { return }
        queue.async { [self] in
            while let waiting = startReading(folder) {
                waiting.forEach { $0.yield(.started) }
                let branch = read(folder)
                waiting.forEach { $0.yield(.ended(branch)) }
            }
        }
    }

    /// Who the reading is for. With nobody left, the folder no longer needs its thread.
    private func startReading(_ folder: String) -> [AsyncStream<Step>.Continuation]? {
        folders.withLock { folders in
            guard let waiting = folders[folder]?.waiting, !waiting.isEmpty else {
                folders[folder] = nil
                return nil
            }
            folders[folder] = Folder(isReading: true)
            return Array(waiting.values)
        }
    }

    // MARK: Files

    static func readHead(of folder: String) -> String? {
        guard let resolved = realpath(folder, nil) else { return nil }
        defer { free(resolved) }
        var directory = String(cString: resolved)
        while true {
            let base = directory == "/" ? "" : directory
            var information = stat()
            if stat(base + "/.git", &information) == 0 {
                return gitFolder(base, information.st_mode).flatMap { content(of: $0 + "/HEAD") }.flatMap(branch)
            }
            guard errno == ENOENT || errno == ENOTDIR, !base.isEmpty else { return nil }
            directory = base.lastIndex(of: "/").map { String(base[..<$0]) } ?? ""
            if directory.isEmpty { directory = "/" }
        }
    }

    /// In a worktree, `.git` is a file that says where the folder is.
    private static func gitFolder(_ base: String, _ mode: mode_t) -> String? {
        let path = base + "/.git"
        if mode & S_IFMT == S_IFDIR { return path }
        let prefix = "gitdir:"
        guard let text = content(of: path), text.hasPrefix(prefix) else { return nil }
        let target = text.dropFirst(prefix.count).drop { $0 == " " }
        guard !target.isEmpty else { return nil }
        return target.hasPrefix("/") ? String(target) : base + "/" + target
    }

    /// Without the line break at the end. The repository may come from anyone: only an ordinary and small file is read, and
    /// opening a pipe does not wait for the other side.
    private static func content(of path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG else { return nil }

        var bytes = [UInt8](repeating: 0, count: fileLimit + 1), count = 0
        while count < bytes.count {
            let received = bytes[count...].withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if received < 0, errno == EINTR { continue }
            guard received >= 0 else { return nil }
            if received == 0 { break }
            count += received
        }
        guard count <= fileLimit else { return nil }
        while count > 0, [0x0A, 0x0D].contains(bytes[count - 1]) { count -= 1 }
        return String(decoding: bytes[..<count], as: UTF8.self)
    }

    /// Only a branch or a commit passes. The name goes to the screen, so it carries no control and has a limit.
    private static func branch(_ head: String) -> String? {
        let prefix = "ref: "
        if head.hasPrefix(prefix) { return branchName(ofReference: String(head.dropFirst(prefix.count))) }
        let isCommit = [40, 64].contains(head.utf8.count) && head.utf8.allSatisfy {
            switch $0 {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "f"): true
            default: false
            }
        }
        return isCommit ? String(head.prefix(7)) : nil
    }

    /// `refs/heads/main` is `main`.
    static func branchName(ofReference reference: String) -> String? {
        let prefix = "refs/heads/"
        guard reference.hasPrefix(prefix) else { return nil }
        let name = String(CleanName.withoutControls(String(reference.dropFirst(prefix.count))).prefix(nameLimit))
        // What repositories in the reftable format leave here for those that do not know it.
        return name.isEmpty || name == ".invalid" ? nil : name
    }
}
