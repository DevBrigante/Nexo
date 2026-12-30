import Foundation
import NexoProtocol

/// The `nexo` command of the terminals: a link in the folder of the data, which stays in the same place when the app moves or is
/// updated, and always leads to the program of the service that is running. A terminal that is already open finds the new one.
enum CommandLink {
    private static let name = "nexo"

    /// The folder for the `PATH`. `nil` when it could not be made, and then the terminals have no command.
    static func place(in address: ServiceAddress, to program: URL) -> String? {
        let folder = address.commandFolder.path(percentEncoded: false)
        let path = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        var info = stat()
        // The separator of the `PATH`.
        guard !path.contains(":"), access(program.path(percentEncoded: false), X_OK) == 0,
              mkdir(path, 0o700) == 0 || errno == EEXIST,
              lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 || chmod(path, 0o700) == 0
        else { return nil }
        // Never without one: a terminal may be looking for it right now.
        let temporary = "\(path)/.\(name)-\(getpid())"
        unlink(temporary)
        guard symlink(program.path(percentEncoded: false), temporary) == 0, rename(temporary, "\(path)/\(name)") == 0 else {
            unlink(temporary)
            return nil
        }
        return path
    }
}

extension UserShell {
    /// At the end, so that it never takes the place of a program of the person.
    func finding(commandsIn folder: String?) -> UserShell {
        guard let folder else { return self }
        var shell = self
        // An empty part would be the current folder.
        shell.environment["PATH"] = [shell.environment["PATH"] ?? "", folder].filter { !$0.isEmpty }.joined(separator: ":")
        return shell
    }
}
