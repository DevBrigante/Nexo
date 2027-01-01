import CNexoPosix
import Darwin
import Dispatch
import Foundation
import MachO
import NexoProcess
import NexoProtocol

/// The `nexo` command, which only the terminals of Nexo have. `nexo codex` opens the Codex of the person with a server of its own,
/// and becomes it: signals, exit code and window are the ones of Codex. Whatever goes wrong with the link, Codex still opens.
public enum CodexProgram {
    private static let usage = "Uso: nexo codex [opções do codex]"
    private static let keep = "keep-codex"

    enum Notice: String {
        case option = "Esta opção abre o Codex comum, que não fica ligado ao Nexo."
        case unchecked =
            "Esta versão do Codex ainda não foi conferida. Abrindo o Codex comum, que não fica ligado ao Nexo."
        case outside = "Este terminal não é do Nexo. Abrindo o Codex comum, que não fica ligado ao Nexo."
        case unavailable = "Não deu para ligar ao Nexo. Abrindo o Codex comum, que não fica ligado ao Nexo."
        case missing = "O comando “codex” não foi encontrado neste terminal."
        case failed = "O Codex não abriu."
    }

    /// Returns only when Codex does not open.
    public static func run() -> Int32 {
        let arguments = CommandLine.arguments
        // A name that no one types.
        if arguments.count > 1, arguments[1] == keep { return runKeeper(Array(arguments.dropFirst(2))) }
        if arguments.count == 3, arguments[1] == "keep-chat",
           let milliseconds = Int64(arguments[2]), milliseconds > 0, milliseconds <= 60_000 {
            return runChatSupervisor(opening: .milliseconds(milliseconds))
        }
        guard arguments.count > 1, arguments[1] == "codex" else {
            say(usage)
            return EX_USAGE
        }
        return open(Array(arguments.dropFirst(2)))
    }

    private static func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

    // MARK: In the terminal

    private static func open(_ arguments: [String]) -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        let folder = FileManager.default.currentDirectoryPath
        guard let codex = CodexLaunch.find(in: environment["PATH"], from: folder) else {
            say(Notice.missing.rawValue)
            return 127
        }
        let options = CodexOptions(arguments)
        var added: [String] = []
        switch options.opening {
        case .unrelated: break
        case .plain: say(Notice.option.rawValue)
        case .linked:
            // Without a terminal Codex says so itself.
            guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else { break }
            switch startServer(for: codex, options) {
            case .success(let address):
                added = CodexLaunch.interface(address: address, folder: options.hasFolder || folder.isEmpty ? nil : folder)
            case .failure(let failure): say(failure.notice.rawValue)
            }
        }
        become(codex, adding: added)
        say(Notice.failed.rawValue)
        return 126
    }

    private struct Unlinked: Error { let notice: Notice }

    /// What the person typed goes on as the bytes that came: a name of a file may not be text.
    private static func become(_ program: String, adding added: [String]) {
        var arguments = (["codex"] + added).map { strdup($0) }
        for index in 2..<max(Int(CommandLine.argc), 2) { arguments.append(CommandLine.unsafeArgv[index]) }
        arguments.append(nil)
        execv(program, &arguments)
        // A script that does not say what runs it. A shell would do this.
        guard errno == ENOEXEC else { return }
        arguments.replaceSubrange(0..<1, with: [strdup("sh"), strdup(program)])
        execv("/bin/sh", &arguments)
    }

    private static func startServer(for codex: String, _ options: CodexOptions) -> Result<String, Unlinked> {
        guard let own = ownProgram() else { return .failure(Unlinked(notice: .unavailable)) }
        let place = Place(program: own)
        let name: String
        switch place.ask(.open, within: CodexLimits.open) {
        case .success(.opened(let given)): name = given
        case .success(.refused(.unrecognized)), .failure(.notRunning): return .failure(Unlinked(notice: .outside))
        default: return .failure(Unlinked(notice: .unavailable))
        }
        guard let socket = CodexSocket(folder: place.address.codexFolder, name: name) else {
            return .failure(Unlinked(notice: .unavailable))
        }
        let home = ProcessInfo.processInfo.environment["NEXO_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let server = CodexLaunch.server(
            address: socket.address, settings: options.settings, helper: place.helper.path(percentEncoded: false), home: home
        )
        guard let (keeper, report) = startKeeper(own, [name, codex] + server) else {
            return .failure(Unlinked(notice: .unavailable))
        }
        defer { close(report) }
        switch read(report, within: CodexLimits.keeper) {
        case .linked: return .success(socket.address)
        case let other:
            // It ends its server first, and leaves by itself. The one that says nothing has to be told.
            if other == nil { kill(keeper, SIGTERM) }
            return .failure(Unlinked(notice: other == .unchecked ? .unchecked : .unavailable))
        }
    }

    private static func startKeeper(_ program: URL, _ arguments: [String]) -> (pid: pid_t, report: Int32)? {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return nil }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        defer { close(ends[1]) }
        guard let run = spawn(program.path(percentEncoded: false), as: "nexo", [keep] + arguments, giving: [ends[1]]) else {
            close(ends[0])
            return nil
        }
        return (run, ends[0])
    }

    private static func read(_ descriptor: Int32, within limit: Duration) -> CodexKeeper.Report? {
        let end = SuspendingClock.now + limit
        while true {
            let left = (end - .now) / .milliseconds(1)
            guard left > 0 else { return nil }
            var wait = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&wait, 1, Int32(left.rounded(.up))) > 0 else { continue }
            var byte: UInt8 = 0
            let count = Darwin.read(descriptor, &byte, 1)
            if count < 0, errno == EINTR { continue }
            return count == 1 ? CodexKeeper.Report(rawValue: byte) : .refused
        }
    }

    /// In a session of its own, with the environment and in the folder of this process.
    private static func spawn(_ program: String, as name: String, _ arguments: [String], giving descriptors: [Int32] = []) -> pid_t? {
        var arguments = ([name] + arguments).map { strdup($0) } + [nil], pid: pid_t = 0
        defer { arguments.forEach { free($0) } }
        let result = nexo_spawn_detached(
            program, &arguments, environ, descriptors, Int32(descriptors.count), &pid
        )
        guard result == 0 else { return nil }
        return pid
    }

    // MARK: Without a terminal

    /// `arguments`: the name of the server, the program and what it is started with. It has to be a child of who opens Codex.
    private static func runKeeper(_ arguments: [String]) -> Int32 {
        let report: Int32 = 3
        guard arguments.count > 2, fcntl(report, F_SETFD, FD_CLOEXEC) == 0, let own = ownProgram(),
              // With who opens Codex already gone, the parent is the first process of the system.
              case let parent = getppid(), parent > 1, let interface = ProcessRecord.read(parent)?.run, getppid() == parent
        else { return EX_USAGE }
        let place = Place(program: own), name = arguments[0], program = arguments[1], options = Array(arguments.dropFirst(2))
        guard let socket = CodexSocket(folder: place.address.codexFolder, name: name) else { return EX_USAGE }
        signal(SIGPIPE, SIG_IGN)
        let bell = Bell()
        CodexKeeper(
            interface: interface,
            start: { spawn(program, as: "codex", options).flatMap { ProcessRecord.read($0)?.run } },
            link: { server in
                switch place.ask(.serve(name: name, server: server.pid), within: CodexLimits.serve) {
                case .success(.done): .linked
                case .success(.unchecked): .unchecked
                default: .refused
                }
            },
            clean: { socket.clean() },
            report: { one in
                // The service is who tells the person later why nothing of this Codex can be sent.
                if one == .unchecked { _ = place.ask(.giveUp(name: name), within: CodexLimits.giveUp) }
                var byte = one.rawValue
                _ = write(report, &byte, 1)
                close(report)
            },
            pause: { bell.wait(for: $0) },
            isAskedToLeave: { bell.isAskedToLeave }
        ).run()
        return EX_OK
    }

    /// Rings when a process exits or when this one is asked to leave.
    private final class Bell: @unchecked Sendable {
        private let queue = DispatchQueue(label: "nexo.codex-keeper")
        private let ring = DispatchSemaphore(value: 0)
        private let asked = Slot<Bool>()
        private var watched: [ProcessRun: any DispatchSourceProcess] = [:]
        private var signals: [any DispatchSourceSignal] = []

        var isAskedToLeave: Bool { asked.value == true }

        init() {
            for number in [SIGTERM, SIGINT, SIGHUP] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
                source.setEventHandler { [asked, ring] in
                    asked.set(true)
                    ring.signal()
                }
                source.activate()
                signals.append(source)
            }
        }

        /// The system may not tell of one that exited right before it was watched, so this never waits long.
        func wait(for runs: [ProcessRun]) {
            for (run, source) in watched where !runs.contains(run) {
                source.cancel()
                watched[run] = nil
            }
            for run in runs where watched[run] == nil {
                let source = DispatchSource.makeProcessSource(identifier: run.pid, eventMask: .exit, queue: queue)
                source.setEventHandler { [ring] in ring.signal() }
                source.activate()
                watched[run] = source
            }
            // Two while it opens, where a server that leaves at once has to be noticed, and then nothing needs the processor.
            _ = ring.wait(timeout: .now() + (runs.count > 1 ? .seconds(2) : .milliseconds(50)))
        }
    }

    // MARK: The app it is of

    private struct Place: Sendable {
        let address: ServiceAddress
        let helper: URL
        private let service: URL

        init(program: URL) {
            address = .standard(channel: .of(program: program))
            let folder = program.deletingLastPathComponent()
            helper = folder.appending(path: "nexo-mcp")
            service = folder.appending(path: "nexo-service")
        }

        /// Blocks, up to `limit`. Only the service of this very app hears it.
        func ask(_ request: CodexRequest, within limit: Duration) -> Result<CodexAnswer, AgentDoorClient.Failure> {
            waiting(within: limit) { [address, service] in
                await AgentDoorClient(address: address, service: .ofFile(service)).ask(request, within: limit)
            } ?? .failure(.late)
        }
    }

    /// Where this program really is. The terminals only have a link to it.
    private static func ownProgram() -> URL? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0, let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return URL(filePath: String(cString: real))
    }
}
