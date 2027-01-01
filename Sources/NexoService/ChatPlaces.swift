import Foundation
import NexoChat
import NexoProcess
import NexoProtocol
import NexoStorage

/// A folder where a CLI may start, as the disk had it when it was looked at.
struct ChatFolder: Equatable, Sendable {
    /// Without links.
    let path: String
    /// The keeper of the CLI checks it again, with the folder already open.
    let identity: ChatLaunch.DirectoryIdentity
}

/// Finds the folder of each chat in what the person registered. What the window asks is never taken for a path.
struct ChatPlaces: Sendable {
    /// Where the chats without a project are kept, next to the ones of each project. It is no id that `UUID()` makes.
    static let noProject = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private let projects: PrivateFolder
    private let ownFolders: PrivateFolder
    private let ownPath: String
    private let home: String
    private let readWorktrees: WorktreeReading
    private let checkWorktree: WorktreeChecking

    /// `service` is the folder of the service. The projects are in the one above it.
    init(
        service: URL, home: String = NSHomeDirectory(), readWorktrees: @escaping WorktreeReading, checkWorktree: @escaping WorktreeChecking
    ) {
        projects = PrivateFolder(service.deletingLastPathComponent())
        ownFolders = PrivateFolder(service).subfolder(ChatPlace.folders)
        ownPath = (GitCommand.resolved(service.path) ?? service.path) + "/" + ChatPlace.folders
        self.home = home
        self.readWorktrees = readWorktrees
        self.checkWorktree = checkWorktree
    }

    // MARK: Projects

    private struct Registry: Decodable {
        struct Project: Decodable {
            let id: UUID
            let folder: String
        }

        let version: Int
        let workspaces: [Project]
    }

    /// The one the window writes. Nothing changes here: only the window says which projects there are.
    private func registeredFolder(of project: UUID) -> String? {
        for name in ["workspaces.json", "workspaces.json.previous"] {
            switch projects.read(name, limit: 8 << 20) {
            case .missing, .invalid: continue
            // It may be good, and have another folder for this project.
            case .unreadable: return nil
            case .data(let data):
                guard let registry = try? JSONDecoder().decode(Registry.self, from: data) else { continue }
                guard registry.version <= StorageFileVersion.workspaces else { return nil }
                return registry.workspaces.first { $0.id == project }?.folder
            }
        }
        return nil
    }

    /// The folder of the project, or the one that its worktree has now.
    func folder(of project: UUID, worktree: String?) async -> ChatFolder? {
        guard let registered = registeredFolder(of: project), GitCommand.isPath(registered) else { return nil }
        guard let worktree else { return usable(registered) }
        guard case .repository(let worktrees, _) = await readWorktrees(registered),
              let found = worktrees.first(where: { $0.identity == worktree && $0.folder == .ready && $0.creation == .done }),
              let folder = usable(found.path),
              // The list may be from before, and this looks at the folder that is going to be used.
              await checkWorktree(folder.path, WorktreeClaim(project: registered, identity: worktree)) else { return nil }
        return folder
    }

    /// An agent at the top of the home folder, or above it, would reach everything the person has.
    private func usable(_ path: String) -> ChatFolder? {
        guard let real = GitCommand.resolved(path), HomeFolder.path(of: home, from: real) == nil else { return nil }
        return Self.look(at: real)
    }

    private static func look(at path: String) -> ChatFolder? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, access(path, X_OK) == 0 else { return nil }
        return ChatFolder(path: path, identity: ChatLaunch.DirectoryIdentity(info))
    }

    // MARK: No project

    private static func name(_ chat: UUID) -> String { chat.uuidString.lowercased() }

    /// Where the folder of the chat is, or is going to be.
    func ownPath(of chat: UUID) -> String { ownPath + "/" + Self.name(chat) }

    /// Makes it when it is not there. Inside a repository, the CLI would take the files around for its own work.
    func ownFolder(of chat: UUID) -> ChatFolder? {
        // Before it is there: a refusal leaves nothing behind. A repository that the CLI made in there is only of this chat.
        guard GitCommand.repository(around: ownPath) == .none else { return nil }
        guard let url = try? ownFolders.subfolder(Self.name(chat)).claim(), let path = GitCommand.resolved(url.path),
              path == ownPath(of: chat), let folder = Self.look(at: path) else { return nil }
        return folder
    }
}

/// Tells what is at a mentioned path of the folder of a chat. Every part is opened from the one before, without following a
/// link, so that nothing that changes meanwhile leads outside.
struct ChatMentionReader: Sendable {
    let folder: ChatFolder
    /// Nobody waits longer than this for a file to be looked into.
    private static let scanLimit = 8 << 20

    /// `nil` when nothing is there, when the path or a folder on the way is a link, and for what Nexo does not offer.
    func kind(of path: ChatPath) -> ChatPath.Kind? {
        // The person chose it from a list that may have what Git knows, so `build` and the like are fine.
        guard LocalFilePolicy.allows(path.path, tracked: true) else { return nil }
        let parts = GitCommand.parts(path.path)
        guard let last = parts.last else { return nil }
        var parent = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, ChatLaunch.DirectoryIdentity(info) == folder.identity else { return nil }
        for part in parts.dropLast() {
            guard Self.hasName(part, in: parent) else { return nil }
            let next = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return nil }
            close(parent)
            parent = next
        }
        guard Self.hasName(last, in: parent) else { return nil }
        // O_NONBLOCK: a FIFO in place of the file must not block the open.
        let item = openat(parent, last, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard item >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: item, closeOnDealloc: true)
        guard fstat(item, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .folder
        case S_IFREG: return Self.hasSecret(file) ? nil : .file
        default: return nil
        }
    }

    /// By bytes. The disk of a Mac opens `Cafe` for `cafe`, and the CLI would be told of a name that is not there.
    private static func hasName(_ name: String, in folder: Int32) -> Bool {
        // A descriptor of its own: `closedir` closes it, and where one is reading is not shared.
        let copy = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { return false }
        guard let entries = fdopendir(copy) else {
            close(copy)
            return false
        }
        defer { closedir(entries) }
        while let entry = readdir(entries) {
            let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
            if strcmp(start.assumingMemoryBound(to: CChar.self), name) == 0 { return true }
        }
        return false
    }

    /// Also when it cannot be read.
    private static func hasSecret(_ file: FileHandle) -> Bool {
        let overlap = 128
        var window = Data(), read = 0
        while read < scanLimit {
            let piece: Data
            // `nil` is the end of the file here, and not a failure.
            do { piece = try file.read(upToCount: 1 << 20) ?? Data() } catch { return true }
            if piece.isEmpty { break }
            let isStart = read == 0
            window = Data(window.suffix(overlap)) + piece
            if LocalFilePolicy.containsSecret(window, atStart: isStart) { return true }
            read += piece.count
        }
        return false
    }
}
