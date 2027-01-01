import Darwin
import Dispatch

/// Which folder of the disk a path leads to, whatever its links and the case of its letters. It only asks for the attributes
/// of the folder, as the quick look of the service does. Nothing opens it or reads what is in it, which is when macOS may ask
/// the person.
struct FolderIdentity: Equatable, Sendable {
    private let device: dev_t
    private let number: ino_t

    init?(_ path: String) {
        var info = stat()
        guard path.hasPrefix("/"), stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        device = info.st_dev
        number = info.st_ino
    }

    /// A search stuck in a disk that never answers does not hold the next ones. Whoever asks has to stop waiting by itself.
    private static let queue = DispatchQueue(label: "nexo.folder-identity", attributes: .concurrent)

    /// The path without links in it. Only for a folder of the disk of the system, as the home folder: nothing waits for another.
    static func withoutLinks(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// The places in `folders` of the ones that lead where `path` does.
    static func places(of path: String, in folders: [String]) async -> [Int] {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let wanted = FolderIdentity(path) else { return continuation.resume(returning: []) }
                continuation.resume(returning: folders.indices.filter { FolderIdentity(folders[$0]) == wanted })
            }
        }
    }
}
