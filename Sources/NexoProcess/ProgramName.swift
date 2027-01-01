import CNexoPosix
import Foundation
import NexoProtocol

/// The name a person recognizes: `claude`, never `2.1.356`, which is what its executable is called on disk.
public enum ProgramName {
    /// `invocation` is the process arguments, starting with the name used to launch it.
    static func choose(invocation: [String], systemName: String?) -> String? {
        let invokedName = name(invocation.first ?? "")
        let script: String? = if case .script(let name) = source(of: invokedName, invocation.dropFirst()) { name } else { nil }
        let name = CleanName.clean(script ?? typed(invokedName.isEmpty ? systemName ?? "" : invokedName))
        return name.isEmpty ? nil : name
    }

    /// Whether this is a shell waiting for commands, and not one that runs a script or a line of code.
    /// `shell` is how the terminal opened its own, which may be one nobody here has heard of.
    static func isShell(invocation: [String], openedAs shell: String) -> Bool {
        let invokedName = name(invocation.first ?? ""), opened = name(shell)
        return switch source(of: invokedName, invocation.dropFirst()) {
        case .input: invokedName == opened || interpreters[invokedName]?.isShell == true || otherShells.contains(invokedName)
        // Some shells are scripts themselves, as xonsh is of Python.
        case .script(let name): name == opened || otherShells.contains(name)
        case .code: false
        }
    }

    /// What is in the process the shell opened in. `exec` puts a program there, and the process stays the same. Another
    /// shell is still a shell: a profile may end with `exec fish`.
    public static func occupant(of pid: pid_t, openedAs shell: String) -> Foreground {
        let (read, systemName) = lookUp(pid)
        // It is exiting, and runs nothing anymore. The system still knows a process that only does not let itself be read,
        // such as the one of `exec sudo`.
        if read == nil, hasExited(pid) { return .shell }
        let invocation = read ?? [systemName ?? ""]
        if isShell(invocation: invocation, openedAs: shell) { return .shell }
        if let agent = AgentRecognizer.recognize(SeenProcess.members(of: pid), invokedName: invokedName) {
            return .program(name: agent.displayName, agent: agent)
        }
        return .program(name: choose(invocation: invocation, systemName: systemName), agent: nil)
    }

    /// False also when the system does not tell.
    static func hasExited(_ pid: pid_t) -> Bool { getpgid(pid) < 0 && errno == ESRCH }

    /// On macOS, `python3` replaces itself with the executable inside its framework, called `Python`. Nobody typed that.
    private static func typed(_ name: String) -> String {
        name == "Python" ? "python3" : name
    }

    static func systemName(_ pid: pid_t) -> String? {
        var name = [CChar](repeating: 0, count: 256)
        return nexo_system_name(pid, &name, name.count) == 0 ? text(name) : nil
    }

    /// The name used to launch it, without the folder: `claude` for a link to `2.1.356`. No other argument is even split.
    static func invokedName(_ pid: pid_t) -> String? {
        readInvocation(pid, limit: 1)?.first.map(name)
    }

    /// What comes right after the name. `nil` also when the system does not tell.
    static func firstArgument(_ pid: pid_t) -> String? { readInvocation(pid, limit: 2)?.dropFirst().first }

    static func read(_ pid: pid_t) -> String? { read(pid, waiting: true) }

    /// Without `waiting` it never sleeps.
    static func read(_ pid: pid_t, waiting: Bool) -> String? {
        let (invocation, systemName) = lookUp(pid, waiting: waiting)
        return choose(invocation: invocation ?? [], systemName: systemName)
    }

    private static func lookUp(_ pid: pid_t, waiting: Bool = true) -> (invocation: [String]?, systemName: String?) {
        let systemName = systemName(pid)
        // Reading may fail for a moment, and the system name may be a version number. It is used only
        // when the system never allows reading, as with another user's process.
        for _ in 0..<(waiting ? 3 : 2) {
            if let invocation = readInvocation(pid) { return (invocation, systemName) }
            if waiting { usleep(1000) }
        }
        return (nil, systemName)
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

    /// How an interpreter reads its options. A letter in no group is a plain switch, and so is a long option missing from
    /// `longTakingValue`: if it takes the next argument, that argument passes for the script.
    private struct Options {
        /// No argument is a script file: the code comes on the line itself or, with `-s` in the shells, from the input.
        var code: Set<Character>
        /// The rest of the argument is the value or, without a rest, the next argument is.
        var takingValue: Set<Character>
        /// The rest of the argument is the value, and the next argument never is.
        var takingAttachedValue: Set<Character> = []
        var longTakingValue: Set<String> = []
        var longCode: Set<String> = []
        var isShell = false
    }

    private static let interpreters: [String: Options] = {
        let shell = Options(
            code: ["c", "s"], takingValue: ["o", "O"],
            longTakingValue: ["--rcfile", "--init-file", "--emulate"], isShell: true
        )
        return [
            "node": Options(
                code: ["e", "p"], takingValue: ["r", "C"], longTakingValue: nodeLongTakingValue,
                longCode: ["--eval", "--print", "--run"]
            ),
            "python3": Options(
                code: ["c", "m"], takingValue: ["W", "X"], longTakingValue: ["--check-hash-based-pycs"]
            ),
            "ruby": Options(
                code: ["e"], takingValue: ["r", "I", "C", "X", "E"], takingAttachedValue: ["i", "F", "K", "W", "x"],
                longTakingValue: ["--encoding", "--external-encoding", "--internal-encoding", "--enable", "--disable"]
            ),
            "perl": Options(
                code: ["e", "E"], takingValue: ["I"], takingAttachedValue: ["M", "m", "i", "F", "x", "C", "D", "V"]
            ),
            "sh": shell, "bash": shell, "zsh": shell, "dash": shell, "ksh": shell, "csh": shell, "tcsh": shell,
            "fish": Options(
                code: ["c"], takingValue: ["C", "d", "f", "o", "p"],
                longTakingValue: ["--init-command", "--debug", "--features", "--debug-output", "--profile", "--profile-startup"],
                longCode: ["--command"], isShell: true
            ),
            "nu": Options(
                code: ["c"], takingValue: ["e", "I", "m", "t"],
                longTakingValue: [
                    "--execute", "--include-path", "--table-mode", "--threads", "--config", "--env-config", "--plugin-config",
                    "--plugins", "--log-level", "--log-target", "--error-style",
                ],
                longCode: ["--commands"], isShell: true
            ),
        ]
    }()

    /// Shells whose options are not read here.
    private static let otherShells: Set<String> = ["elvish", "pwsh", "xonsh"]

    /// From `node --help` in version 26, plus the most used ones of V8.
    private static let nodeLongTakingValue: Set<String> = [
        "--allow-fs-read", "--allow-fs-write", "--bench-isolation", "--bench-name-pattern", "--bench-reporter",
        "--bench-reporter-destination", "--bench-samples", "--bench-warmup", "--build-sea", "--build-snapshot-config",
        "--conditions", "--cpu-prof-dir", "--cpu-prof-interval", "--cpu-prof-name", "--debug-port", "--diagnostic-dir",
        "--disable-proto", "--disable-warning", "--dns-result-order", "--env-file", "--env-file-if-exists",
        "--experimental-config-file", "--experimental-loader", "--experimental-package-map", "--experimental-sea-config",
        "--experimental-test-isolation", "--experimental-test-tag-filter", "--heap-prof-dir", "--heap-prof-interval",
        "--heap-prof-name", "--heapsnapshot-near-heap-limit", "--heapsnapshot-signal", "--icu-data-dir", "--import",
        "--input-type", "--inspect-port", "--inspect-publish-uid", "--loader", "--localstorage-file",
        "--max-http-header-size", "--max-old-space-size", "--max-old-space-size-percentage", "--max-semi-space-size",
        "--network-family-autoselection-attempt-timeout", "--openssl-config", "--process-timeout", "--redirect-warnings",
        "--report-dir", "--report-directory", "--report-filename", "--report-signal", "--require", "--secure-heap",
        "--secure-heap-min", "--snapshot-blob", "--stack-trace-limit", "--test-concurrency", "--test-coverage-branches",
        "--test-coverage-exclude", "--test-coverage-functions", "--test-coverage-include", "--test-coverage-lines",
        "--test-global-setup", "--test-isolation", "--test-name-pattern", "--test-random-seed", "--test-reporter",
        "--test-reporter-destination", "--test-rerun-failures", "--test-shard", "--test-skip-pattern", "--test-timeout",
        "--title", "--tls-cipher-list", "--tls-keylog", "--trace-event-categories", "--trace-event-file-pattern",
        "--trace-require-module", "--unhandled-rejections", "--use-largepages", "--v8-pool-size", "--vfs-load",
        "--watch-kill-signal", "--watch-path",
    ]

    /// `python`, `python3.15` and `Python` take the same options.
    private static func withoutVersion(_ interpreter: String) -> String {
        let isPython = interpreter.lowercased().hasPrefix("python")
            && interpreter.dropFirst("python".count).allSatisfy { $0.isNumber || $0 == "." }
        return isPython ? "python3" : interpreter
    }

    /// Where an interpreter takes its commands from.
    private enum Source {
        /// Also of a program that is no interpreter.
        case input
        /// Passed on the command line. It may hold a secret and never becomes a name.
        case code
        case script(String)
    }

    private static func source(of interpreter: String, _ arguments: ArraySlice<String>) -> Source {
        let interpreter = withoutVersion(interpreter)
        guard let options = interpreters[interpreter] else { return .input }
        var rest = arguments
        while let argument = rest.popFirst() {
            if argument == "--" { return rest.first.map { .script(lastComponent($0)) } ?? .input }
            let isOption = argument.hasPrefix("-") || (options.isShell && argument.hasPrefix("+"))
            guard isOption, argument.count > 1 else {
                return argument == "-" || argument.isEmpty ? .input : .script(lastComponent(argument))
            }
            let effect = argument.hasPrefix("--")
                ? effect(ofLong: argument, options, isNode: interpreter == "node")
                : effect(ofShort: argument, options)
            switch effect {
            case .code: return .code
            case .takesNext: rest = rest.dropFirst()
            case .plain: break
            }
        }
        return .input
    }

    private enum Effect {
        case plain, code, takesNext
    }

    private static func effect(ofLong argument: String, _ options: Options, isNode: Bool) -> Effect {
        let typed = String(argument.prefix { $0 != "=" })
        let name = isNode ? typed.replacing("_", with: "-") : typed
        if options.longCode.contains(name) { return .code }
        return options.longTakingValue.contains(name) && typed == argument ? .takesNext : .plain
    }

    /// Letter by letter, as the interpreter does: what comes after a letter that takes a value is not an option.
    private static func effect(ofShort argument: String, _ options: Options) -> Effect {
        var letters = argument.dropFirst()
        while let letter = letters.popFirst() {
            // A value such as the `NYTProf` of `-d:NYTProf`.
            if letter == ":" { return .plain }
            if argument.hasPrefix("-"), options.code.contains(letter) { return .code }
            if options.takingValue.contains(letter) { return letters.isEmpty ? .takesNext : .plain }
            if options.takingAttachedValue.contains(letter) { return .plain }
        }
        return .plain
    }

    private static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }

    /// `nil` when the system did not allow reading.
    private static func readInvocation(_ pid: pid_t, limit: Int = .max) -> [String]? {
        var block = [CChar](repeating: 0, count: Int(sysconf(_SC_ARG_MAX)))
        // The arguments may contain a password: they do not stay in memory past this point.
        defer { _ = block.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let readCount = nexo_process_arguments(pid, &block, block.count)
        guard readCount > 0 else { return nil }
        return block.withUnsafeBytes { split(UnsafeRawBufferPointer(rebasing: $0[..<readCount]), limit: limit) }
    }

    /// System format: argc, executable path padded with zeros to a multiple of 8, and the arguments
    /// separated by zero. The alignment is computed, not skipped: the invoked name may be empty, and skipping
    /// the zeros would let the next argument pass for a name.
    static func split(_ block: UnsafeRawBufferPointer, limit: Int = .max) -> [String] {
        var arguments: [String] = []
        _ = walk(block, limit: limit) { arguments.append(String(decoding: $0, as: UTF8.self)) }
        return arguments
    }

    /// Where the variables start, right after the last argument. `nil` when not all of them are there.
    static func endOfArguments(in block: UnsafeRawBufferPointer) -> Int? { walk(block) { _ in } }

    private static func walk(
        _ block: UnsafeRawBufferPointer, limit: Int = .max, _ visit: (Slice<UnsafeRawBufferPointer>) -> Void
    ) -> Int? {
        let header = MemoryLayout<Int32>.size
        guard block.count > header else { return nil }
        let count = min(Int(block.loadUnaligned(as: Int32.self)), limit)
        let path = (block[header...].firstIndex(of: 0) ?? block.count) - header
        var i = header + (path / 8 + 1) * 8, seen = 0
        while seen < count {
            guard i < block.count else { return nil }
            let end = block[i...].firstIndex(of: 0) ?? block.count
            visit(block[i..<end])
            i = end + 1
            seen += 1
        }
        return i
    }

    private static func text(_ bytes: [CChar]) -> String {
        String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
