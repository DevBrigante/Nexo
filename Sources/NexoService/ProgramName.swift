import CNexoPosix
import Foundation
import NexoProtocol

/// The name a person recognizes: `claude`, never `2.1.356`, which is what its executable is called on disk.
enum ProgramName {
    /// `invocation` is the process arguments, starting with the name used to launch it.
    static func choose(invocation: [String], systemName: String?) -> String? {
        let invokedName = name(invocation.first ?? "")
        let name = CleanName.clean(
            script(of: invokedName, arguments: invocation.dropFirst()) ?? (invokedName.isEmpty ? systemName ?? "" : invokedName)
        )
        return name.isEmpty ? nil : name
    }

    static func read(_ pid: pid_t) -> String? {
        var name = [CChar](repeating: 0, count: 256)
        let systemName = nexo_system_name(pid, &name, name.count) == 0 ? text(name) : nil
        // Reading may fail for a moment, and the system name may be a version number. It is used only
        // when the system never allows reading, as with another user's process.
        for _ in 0..<3 {
            if let invocation = readInvocation(pid) { return choose(invocation: invocation, systemName: systemName) }
            usleep(1000)
        }
        return choose(invocation: [], systemName: systemName)
    }

    /// Without the folder and up to the first space. A process that changes its own title puts the arguments in it:
    /// "npm run dev". Only in an absolute path is the folder removed first, because it may contain a space.
    private static func name(_ invokedName: String) -> String {
        func withoutFolder(_ text: Substring) -> Substring {
            text.split(separator: "/", omittingEmptySubsequences: true).last ?? ""
        }
        func upToSpace(_ text: Substring) -> Substring {
            text.prefix { $0 != " " }
        }
        let withoutDash = invokedName.hasPrefix("-") ? invokedName.dropFirst() : invokedName[...]
        return String(
            withoutDash.hasPrefix("/") ? upToSpace(withoutFolder(withoutDash)) : withoutFolder(upToSpace(withoutDash))
        )
    }

    /// Options of each interpreter: those that carry the code on the line itself and those that take the next argument.
    private static let interpreters: [String: (code: Set<Character>, takingValue: Set<String>)] = {
        let shell: (Set<Character>, Set<String>) = (["c"], ["-o", "+o", "-O", "+O", "--rcfile", "--init-file"])
        return [
            "node": (["e", "p"], ["-r", "--require", "--import", "--loader", "--experimental-loader", "-C"]),
            "python3": (["c", "m"], ["-W", "-X"]),
            "ruby": (["e"], ["-r", "-I", "-C", "-E"]),
            "perl": (["e", "E"], ["-I"]),
            "sh": shell, "bash": shell, "zsh": shell,
        ]
    }()

    /// The script file. Code passed on the command line may hold a secret and never becomes a name.
    private static func script(of interpreter: String, arguments: ArraySlice<String>) -> String? {
        guard let options = interpreters[interpreter] else { return nil }
        var rest = arguments
        while let argument = rest.popFirst() {
            if argument == "--" { return rest.first.map(lastComponent) }
            guard argument.hasPrefix("-") || argument.hasPrefix("+"), argument.count > 1 else {
                return argument == "-" || argument.isEmpty ? nil : lastComponent(argument)
            }
            if options.takingValue.contains(argument) {
                rest = rest.dropFirst()
            } else if ["--eval", "--print"].contains(where: argument.hasPrefix) {
                return nil
            } else if argument.hasPrefix("-"), !argument.hasPrefix("--"),
                      argument.contains(where: options.code.contains) {
                return nil
            }
        }
        return nil
    }

    private static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }

    /// `nil` when the system did not allow reading.
    private static func readInvocation(_ pid: pid_t) -> [String]? {
        var block = [CChar](repeating: 0, count: Int(sysconf(_SC_ARG_MAX)))
        // The arguments may contain a password: they do not stay in memory past this point.
        defer { _ = block.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let readCount = nexo_process_arguments(pid, &block, block.count)
        guard readCount > 0 else { return nil }
        return block.withUnsafeBytes { split(UnsafeRawBufferPointer(rebasing: $0[..<readCount])) }
    }

    /// System format: argc, executable path padded with zeros to a multiple of 8, and the arguments
    /// separated by zero. The alignment is computed, not skipped: the invoked name may be empty, and skipping
    /// the zeros would let the next argument pass for a name.
    static func split(_ block: UnsafeRawBufferPointer) -> [String] {
        let header = MemoryLayout<Int32>.size
        guard block.count > header else { return [] }
        let count = block.loadUnaligned(as: Int32.self)
        let path = (block[header...].firstIndex(of: 0) ?? block.count) - header
        var i = header + (path / 8 + 1) * 8

        var arguments: [String] = []
        while arguments.count < count, i < block.count {
            let end = block[i...].firstIndex(of: 0) ?? block.count
            arguments.append(String(decoding: block[i..<end], as: UTF8.self))
            i = end + 1
        }
        return arguments
    }

    private static func text(_ bytes: [CChar]) -> String {
        String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
