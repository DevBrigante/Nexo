import Dispatch
import Foundation
import MachO
import NexoProtocol
import NexoStorage
import Synchronization

/// The `nexo-service` program: makes sure there is only one per user and hands each connection to `Reception`.
public enum Server {
    /// Returns only on error or when another service is already up.
    public static func run(arguments: [String]) -> Int32 {
        guard PeerCheck.dropStandardSockets() else { return EX_OSERR }
        // A window that vanishes in the middle of a write must not bring the terminals down.
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        #if DEBUG
        if arguments.count > 1 { return runForTests(arguments) }
        #else
        // With the options of the tests, a program could have the real service open a shell of its own.
        guard arguments.count <= 1 else { return EX_USAGE }
        #endif
        return listen(expecting: windowBeside())
    }

    static func listen(expecting window: CodeHash?) -> Int32 {
        guard let address = ServiceAddress.given() else { return EX_USAGE }
        if let failure = takeLock(address) { return failure }
        let codex = CodexServers(folder: address.codexFolder)
        let commands = programBeside("nexo-cli").flatMap { CommandLink.place(in: address, to: $0) }
        let core = ServiceCore(
            shell: { .fromAccount().finding(commandsIn: commands) },
            store: TerminalStore(folder: address.folder), onFinish: { exit(0) }, power: MacPower(), maker: maker(in: address.folder),
            codex: codex, chats: chats(in: address.folder, proofs: ChatProof.released)
        )
        let reception = Reception(core: core, gate: StrangerGate(), check: PeerCheck(expected: window))
        // Before the socket: whoever finds the service may already ask it to end.
        answerSignals(core, reception)
        guard let listener = try? address.startListening() else { return EX_UNAVAILABLE }
        accept(from: listener) { await reception.receive($0) }
        // The terminals do not depend on it.
        if let listener = try? address.startListeningToAgents() {
            let door = AgentDoor(core: core, writer: ConversationWriter(), sources: .local(.ofAccount(codex: codex), helper: helperBeside()))
            accept(from: listener) { await door.receive($0) }
            // Only the service with the lock gets here, so nobody is starting one now.
            Thread.detachNewThread { codex.cleanAbandoned() }
        }
        Task { await core.start() }
        dispatchMain()
    }

    /// Of the same user, for as long as the process lives.
    static func accept(from listener: Int32, _ receive: @escaping @Sendable (Int32) async -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .global())
        source.setEventHandler {
            // As in `answer`.
            withExtendedLifetime(source) {}
            let descriptor = Darwin.accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            guard ServiceAddress.isSameUser(descriptor) else {
                close(descriptor)
                return
            }
            Task { await receive(descriptor) }
        }
        source.activate()
    }

    static func maker(in folder: URL) -> WorktreeMaker {
        let base = PrivateFolder(folder)
        return WorktreeMaker(git: GitCommand(), journal: base.subfolder("removals"), branchStore: base.subfolder("branches"))
    }

    static func chats(in folder: URL, proofs: [ChatProof]) -> ChatDesk {
        ChatDesk(
            profiles: .forService(folder),
            places: ChatPlaces(service: folder, readWorktrees: WorktreeReader.local(), checkWorktree: WorktreeReader.localCheck()),
            runtime: LocalChatRuntime(keeper: programBeside("nexo-cli"), proofs: proofs)
        )
    }

    /// The `Nexo` in the same folder, as it is now. A later change there does not change who this service answers to.
    private static func windowBeside() -> CodeHash? { programBeside("Nexo").flatMap { .ofFile($0) } }

    /// The `nexo-mcp` in the same folder, as it is now.
    static func helperBeside() -> CodeHash? { programBeside("nexo-mcp").flatMap { .ofFile($0) } }

    static func programBeside(_ name: String) -> URL? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
        let executable = URL(filePath: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
        return executable.resolvingSymlinksInPath().deletingLastPathComponent().appending(path: name)
    }

    private static let serviceLock = Mutex<FileHandle?>(nil)

    /// Before opening a store, recovering a removal or touching the socket. The lock lasts until process exit.
    static func takeLock(_ address: ServiceAddress) -> Int32? {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? DataStore.initialAppVersion
        do {
            let lock = try DataStore(base: address.base, appVersion: version).openService()
            try address.prepareFolder()
            serviceLock.withLock { $0 = lock }
            return nil
        } catch DataStore.Problem.serviceRunning {
            return EX_OK
        } catch {
            return EX_UNAVAILABLE
        }
    }

    /// For as long as the process lives.
    static func answerSignals(_ core: ServiceCore, _ reception: Reception) {
        // How macOS ends the service when the Mac shuts down.
        answer(SIGTERM) {
            await core.prepareToExit()
            exit(0)
        }
        // How a window of another build does, after a hello and with that connection still open. It never changes: save
        // everything and end. If something cannot be saved, or was not here at the hello, end nothing.
        answer(SIGUSR1) { _ = await reception.endForReplacement() }
    }

    /// Nobody outside holds the source: a variable next to `dispatchMain()` does not, because that never returns, and the
    /// optimizer drops what is only used after it. Then the source is cancelled, and the signal stays ignored.
    private static func answer(_ number: Int32, _ action: @escaping @Sendable () async -> Void) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler {
            // The system keeps the handler until the source is cancelled, which nobody does, and the handler keeps the source.
            withExtendedLifetime(source) {}
            Task { await action() }
        }
        source.activate()
    }
}
