import Foundation
import Synchronization

/// Where the tests write. Each run has a single folder, deleted when the process exits, whether the tests passed or not.
public enum TestFolder {
    private static let prefix = "nexo-tests-"

    /// Everything to delete at the end. A C function cannot carry it along.
    private static let created = Mutex<Set<String>>([])

    /// The one of this run. A run that was killed left its own behind, and the next one takes it away.
    public static let root: URL = {
        // Foundation answers with the folder of the user even when `TMPDIR` says another.
        let asked = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let temporary = asked.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        removeAbandoned(in: temporary)
        let root = temporary.appending(path: "\(prefix)\(getpid())", directoryHint: .isDirectory)
        deleteAtExit(root)
        // One with this number is of a process that has exited, or it would not be ours.
        delete(root.path)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return root
    }()

    /// A path of its own, with nothing there yet.
    public static func new(_ name: String = "test") -> URL {
        root.appending(path: "\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    /// The same, short enough for a socket: its path has at most 103 bytes, and the temporary folder may take most of them.
    public static func newForSocket() -> URL {
        let folder = URL(filePath: "/tmp/nx-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        deleteAtExit(folder)
        return folder
    }

    private static func deleteAtExit(_ folder: URL) {
        let isFirst = created.withLock { created in
            defer { created.insert(folder.path) }
            return created.isEmpty
        }
        if isFirst { atexit { TestFolder.deleteAll() } }
    }

    private static func deleteAll() {
        // Something of a test may still be writing, and would create its folder again.
        for _ in 0..<3 {
            for path in created.withLock({ $0 }) { delete(path) }
        }
    }

    /// Only folders with this exact name, of a process that no longer exists. Whatever else is there is not of these tests.
    static func removeAbandoned(in temporary: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [] where name.hasPrefix(prefix) {
            let digits = name.dropFirst(prefix.count)
            guard let pid = pid_t(digits), pid > 0, String(pid) == digits, kill(pid, 0) != 0, errno == ESRCH else { continue }
            delete(temporary.appending(path: name).path)
        }
    }

    /// Also what a test left without permission to write. A link goes away, and what it points to stays.
    private static func delete(_ path: String) {
        open(path)
        try? FileManager.default.removeItem(atPath: path)
    }

    private static func open(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        if info.st_mode & 0o700 != 0o700 { chmod(path, 0o700) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { open(path + "/" + name) }
    }
}
