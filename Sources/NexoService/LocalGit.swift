import Foundation
import NexoProtocol

/// Reads the branch of a folder straight from the files of Git, without running `git`.
///
/// Runs away from the `ServiceCore` queue: a network disk that hangs would stop every terminal.
final class LocalGit: Sendable {
    private static let fileLimit = 4 << 10
    private static let nameLimit = 255

    private let timeout: Duration
    private let read: @Sendable (String) -> String?
    private let readings: FreshReadings<String, Answer>

    enum Answer: Equatable, Sendable {
        /// `nil` outside Git.
        case branch(String?)
        /// The disk refused, or what Git left there tells no branch.
        case unreadable
        /// The disk took too long, and nothing is known.
        case late
    }

    init(
        timeout: Duration = .seconds(1), queue: DispatchQueue = DispatchQueue(label: "nexo.git", attributes: .concurrent),
        read: @escaping @Sendable (String) -> String? = LocalGit.readHead
    ) {
        self.timeout = timeout
        readings = FreshReadings(queue: queue)
        self.read = read
    }

    /// The branch, or the start of the commit when there is none. `nil` outside Git, on any failure and past the timeout.
    func head(of folder: String) async -> String? {
        if case .branch(let branch) = await look(at: folder) { branch } else { nil }
    }

    /// Always from a reading that starts after this.
    func look(at folder: String) async -> Answer {
        await readings.read(folder, within: timeout) { [read] in Self.answer(read(folder), folder) } ?? .late
    }

    // MARK: Files

    private static func answer(_ branch: String?, _ folder: String) -> Answer {
        if let branch { return .branch(branch) }
        // Through a link, the repository is above the real folder.
        let isOutside = GitCommand.repository(around: GitCommand.resolved(folder) ?? folder) == .none
        return isOutside ? .branch(nil) : .unreadable
    }

    static func readHead(of folder: String) -> String? {
        guard let resolved = realpath(folder, nil) else { return nil }
        defer { free(resolved) }
        var directory = String(cString: resolved)
        while true {
            let base = directory == "/" ? "" : directory
            var information = stat()
            if stat(base + "/.git", &information) == 0 {
                guard let git = gitFolder(base, information.st_mode) else { return nil }
                return content(of: git + "/HEAD", followingLinks: true).flatMap(branch)
            }
            guard errno == ENOENT || errno == ENOTDIR, !base.isEmpty else { return nil }
            directory = FolderPlace.split(base)?.parent ?? "/"
        }
    }

    /// In a worktree, `.git` is a file that says where the folder is.
    static func gitFolder(_ base: String, _ mode: mode_t) -> String? {
        let path = base + "/.git"
        if mode & S_IFMT == S_IFDIR { return path }
        let prefix = "gitdir:"
        guard let text = content(of: path, followingLinks: true), text.hasPrefix(prefix) else { return nil }
        let target = text.dropFirst(prefix.count).drop { $0 == " " }
        guard !target.isEmpty else { return nil }
        return FolderPlace.isAbsolute(String(target)) ? String(target) : base + "/" + target
    }

    /// Without the line break at the end. The repository may come from anyone: only an ordinary and small file is read, and
    /// opening a pipe does not wait for the other side. A link may lead to any file of the person. Git makes none in what it
    /// keeps, except for an old `HEAD`, and follows one in the place of `.git`.
    ///
    /// Without `followingLinks`, none in the whole path: whoever asks starts from a folder that has none.
    static func content(of path: String, followingLinks: Bool = false) -> String? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followingLinks ? 0 : O_NOFOLLOW_ANY))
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
        // By the bytes: an accent right after the bar is one letter with it, and still starts the name.
        guard reference.utf8.starts(with: prefix.utf8) else { return nil }
        let rest = String(decoding: reference.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        let name = String(CleanName.withoutControls(rest).prefix(nameLimit))
        // What repositories in the reftable format leave here for those that do not know it.
        return name.isEmpty || name == ".invalid" ? nil : name
    }
}
