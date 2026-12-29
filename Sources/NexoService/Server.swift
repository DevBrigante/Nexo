import Dispatch
import Foundation
import MachO
import NexoProtocol
import NexoStorage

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
        let core = ServiceCore(
            store: TerminalStore(folder: address.folder), onFinish: { exit(0) }, power: MacPower(), maker: maker(in: address.folder)
        )
        let reception = Reception(core: core, gate: StrangerGate(), check: PeerCheck(expected: window))
        // Before the socket: whoever finds the service may already ask it to end.
        answerSignals(core, reception)
        guard let listener = try? address.startListening() else { return EX_UNAVAILABLE }

        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .global())
        source.setEventHandler {
            // As in `answer`.
            withExtendedLifetime(source) {}
            let descriptor = accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            guard ServiceAddress.isSameUser(descriptor) else {
                close(descriptor)
                return
            }
            Task { await reception.receive(descriptor) }
        }
        source.activate()
        Task { await core.start() }
        dispatchMain()
    }

    static func maker(in folder: URL) -> WorktreeMaker {
        WorktreeMaker(git: GitCommand(), journal: PrivateFolder(folder).subfolder("removals"))
    }

    /// The `Nexo` in the same folder, as it is now. A later change there does not change who this service answers to.
    private static func windowBeside() -> CodeHash? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
        let executable = URL(filePath: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
        return .ofFile(executable.resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "Nexo"))
    }

    /// The code to exit with, or `nil` when this is the only service in the folder.
    static func takeLock(_ address: ServiceAddress) -> Int32? {
        guard (try? address.prepareFolder()) != nil else { return EX_UNAVAILABLE }
        // The lock lasts as long as the process lives, so its descriptor is never closed.
        let lock = open(address.lockFile.path(percentEncoded: false), O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return EX_CANTCREAT }
        return flock(lock, LOCK_EX | LOCK_NB) == 0 ? nil : EX_OK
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
