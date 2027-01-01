#if DEBUG
import Dispatch
import Foundation
import NexoProcess
import NexoProtocol
import Synchronization

/// How the tests start the service. None of this exists in the app.
extension Server {
    /// `--descriptors 3,4` serves connections the service inherits, as from windows already confirmed. `--accept-from 5`
    /// takes new ones through that descriptor, and stands for the socket where the system refuses one. Without either, the
    /// service listens on the socket.
    ///
    /// `--trust <hash>` says which program is the window, in the place of the `Nexo` in the same folder.
    /// `--store` keeps the terminals in the folder of `NEXO_HOME`, as the service of the app does. `--plugged-in` does not
    /// depend on where the Mac is plugged. `--chats`, with `--store`, opens the CLIs whose protocol was seen, for a try by hand on
    /// a Mac with them signed in. All of them come before `--shell`.
    ///
    /// `--agents <home>` also opens the socket of the agents, in the folder of `NEXO_HOME`, and puts `nexo` in the terminals. The
    /// conversations are the ones in `home`, and of the Codex opened with `nexo codex`. The file `known` in the folder of the service
    /// has the number of the last process that the service found a conversation for, and the terminal already keeps. `codex-known` has
    /// the last one of Codex, and whether something was said in it. `heard` has the last conversation that a hook said and the terminal
    /// kept.
    static func runForTests(_ arguments: [String]) -> Int32 {
        let options = Array(arguments.prefix { $0 != "--shell" })
        func value(of option: String) -> String? {
            options.firstIndex(of: option).flatMap { options.dropFirst($0 + 1).first }
        }
        let window = value(of: "--trust").flatMap(CodeHash.init(hex:))
        let inherited = value(of: "--descriptors")?.split(separator: ",").compactMap { Int32($0) } ?? []
        let source = value(of: "--accept-from").flatMap { Int32($0) }
        guard !inherited.isEmpty || source != nil else {
            return options.contains("--trust") ? listen(expecting: window) : EX_USAGE
        }

        var store: TerminalStore?, chats: ChatDesk?
        if options.contains("--store") {
            guard let address = ServiceAddress.given() else { return EX_USAGE }
            if let failure = takeLock(address) { return failure }
            store = TerminalStore(folder: address.folder)
            chats = Self.chats(in: address.folder, proofs: options.contains("--chats") ? ChatProof.measured : ChatProof.released)
        }
        var shell = shell(from: arguments)
        let power = MacPower(assumesPluggedIn: options.contains("--plugged-in"))
        var finder = value(of: "--agents").map { ConversationFinder(home: URL(filePath: $0, directoryHint: .isDirectory)) }
        if finder != nil {
            guard let address = ServiceAddress.given(), (try? address.prepareFolder()) != nil else { return EX_UNAVAILABLE }
            var codex = CodexServers(folder: address.codexFolder)
            codex.isKept = { id, hasStarted in
                try? Data("\(id) \(hasStarted)\n".utf8).write(to: address.folder.appending(path: "codex-known"), options: .atomic)
            }
            finder?.codex = codex
            shell = shell.finding(commandsIn: programBeside("nexo-cli").flatMap { CommandLink.place(in: address, to: $0) })
        }
        let core = ServiceCore(
            shell: { [shell] in shell }, store: store, onFinish: { exit(0) }, power: power,
            findConversation: finder.map { telling($0.current()) } ?? ConversationFinder.ofAccount().current(),
            lookAtLeft: (finder ?? .ofAccount()).leftAgents(), lookAtClaude: (finder ?? .ofAccount()).claudeMoments(), codex: finder?.codex,
            chats: chats
        )
        if let finder {
            guard let address = ServiceAddress.given(),
                  let listener = try? address.startListeningToAgents() else { return EX_UNAVAILABLE }
            let heard = address.folder.appending(path: "heard")
            let door = AgentDoor(core: core, writer: ConversationWriter(), sources: .local(finder, helper: helperBeside()), onNotice: { id in
                try? Data("\(id.uuidString.lowercased())\n".utf8).write(to: heard, options: .atomic)
            })
            accept(from: listener) { await door.receive($0) }
        }
        let reception = Reception(core: core, gate: StrangerGate(), check: PeerCheck(expected: window))
        answerSignals(core, reception)
        for descriptor in inherited {
            let channel = Channel(descriptor: descriptor, inputLimit: Frame.windowToServiceLimit)
            Task { await core.serve(channel) }
        }
        if let source {
            if inherited.isEmpty { Task { await core.start() } }
            Thread.detachNewThread {
                while let descriptor = PassedDescriptor.receive(from: source) {
                    Task { await reception.receive(descriptor) }
                }
            }
        }
        dispatchMain()
    }

    /// `--shell` takes the rest of the line: the path and the options. The tests do not load the personal shell configuration.
    static func shell(from arguments: [String]) -> UserShell {
        var shell = UserShell.fromAccount()
        guard let i = arguments.firstIndex(of: "--shell"), i + 1 < arguments.count else { return shell }
        shell.path = arguments[i + 1]
        shell.environment["SHELL"] = shell.path
        shell.options = Array(arguments[(i + 2)...])
        return shell
    }
}

/// A process is only looked at again once the terminal kept what came of the last look.
private func telling(_ find: @escaping ConversationFinding) -> ConversationFinding {
    let found = Mutex<Set<pid_t>>([])
    return { seen in
        let pid = seen.run.pid
        if found.withLock({ $0.contains(pid) }), let file = ServiceAddress.given()?.folder.appending(path: "known") {
            try? Data("\(pid)\n".utf8).write(to: file, options: .atomic)
        }
        let reading = await find(seen)
        if case .found = reading { found.withLock { _ = $0.insert(pid) } }
        return reading
    }
}

/// An open descriptor on its way to another process, through a socket.
public enum PassedDescriptor {
    /// `cmsghdr`, with its three numbers, and the descriptor.
    private static let size = 4 * MemoryLayout<Int32>.size

    /// `nil` when the other side closed.
    static func receive(from socket: Int32) -> Int32? {
        var control = [Int32](repeating: -1, count: 4)
        guard exchange(&control, { recvmsg(socket, &$0, 0) }) == 1, control[1] == SOL_SOCKET, control[2] == SCM_RIGHTS
        else { return nil }
        return control[3]
    }

    public static func send(_ descriptor: Int32, to socket: Int32) -> Bool {
        var control = [Int32(size), SOL_SOCKET, Int32(SCM_RIGHTS), descriptor]
        return exchange(&control) { sendmsg(socket, &$0, 0) } == 1
    }

    /// A descriptor only travels along with at least one byte.
    private static func exchange(_ control: inout [Int32], _ transfer: (inout msghdr) -> Int) -> Int {
        var byte: UInt8 = 0
        return withUnsafeMutableBytes(of: &byte) { byte in
            control.withUnsafeMutableBytes { control in
                var part = iovec(iov_base: byte.baseAddress, iov_len: 1)
                return withUnsafeMutablePointer(to: &part) { part in
                    var message = msghdr()
                    message.msg_iov = part
                    message.msg_iovlen = 1
                    message.msg_control = control.baseAddress
                    message.msg_controllen = socklen_t(size)
                    return transfer(&message)
                }
            }
        }
    }
}
#endif
