import CNexoPosix
import Foundation

/// Every program of the person, also what an earlier service left behind when it ended.
enum RunningPrograms {
    private static let limit = 16384

    /// Where they are, without what this service started: the terminals tell where theirs are, and the rest is Git at work.
    /// `nil` when macOS does not tell which ones there are. One that does not let itself be seen is of macOS, and would hold
    /// every worktree forever.
    static func folders() -> Set<String>? {
        var programs = [pid_t](repeating: 0, count: limit)
        let count = nexo_other_programs(&programs, Int32(programs.count))
        guard count >= 0 else { return nil }
        return Set(programs.prefix(Int(count)).compactMap(folder))
    }

    private static func folder(of program: pid_t) -> String? {
        var folder = [CChar](repeating: 0, count: Int(PATH_MAX))
        return nexo_process_folder(program, &folder, folder.count) == 0 ? text(folder) : nil
    }

    /// A folder as macOS writes the one of a program: without links, and with the letters of the disk.
    static func name(of folder: String) -> String? {
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        return name(of: descriptor)
    }

    /// Of a file or folder that is open, wherever it is now.
    static func name(of descriptor: Int32) -> String? {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        return fcntl(descriptor, F_GETPATH, &path) == 0 ? text(path) : nil
    }

    private static func text(_ path: [CChar]) -> String {
        String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
