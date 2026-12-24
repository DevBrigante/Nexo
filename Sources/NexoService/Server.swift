import Dispatch
import Foundation
import NexoProtocol

/// The `nexo-service` program: makes sure there is only one per user and hands each connection to `ServiceCore`.
public enum Server {
    /// Returns only on error or when another service is already up.
    public static func run(arguments: [String]) -> Int32 {
        // A window that vanishes in the middle of a write must not bring the terminals down.
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        if let i = arguments.firstIndex(of: "--descriptors") {
            let list = arguments.dropFirst(i + 1).first?.split(separator: ",").compactMap { Int32($0) } ?? []
            guard !list.isEmpty else { return EX_USAGE }
            let shell = shell(from: arguments)
            // Like `--shell`, only for the tests: they cannot depend on where the Mac is plugged.
            let power = MacPower(assumesPluggedIn: arguments.prefix { $0 != "--shell" }.contains("--plugged-in"))
            let core = ServiceCore(shell: { shell }, onFinish: { exit(0) }, power: power, opener: PTYProcess.init)
            for descriptor in list { serve(descriptor, core) }
            dispatchMain()
        }

        let core = ServiceCore(onFinish: { exit(0) })
        let address = ServiceAddress.standard()
        let listener: Int32
        do {
            try address.prepareFolder()
            // The lock lasts as long as the process lives, so its descriptor is never closed.
            let lock = open(address.lockFile.path(percentEncoded: false), O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard lock >= 0 else { return EX_CANTCREAT }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return EX_OK }
            listener = try address.startListening()
        } catch {
            return EX_UNAVAILABLE
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .global())
        source.setEventHandler {
            let descriptor = accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            guard ServiceAddress.isSameUser(descriptor) else {
                close(descriptor)
                return
            }
            serve(descriptor, core)
        }
        source.activate()
        Task { await core.start() }
        withExtendedLifetime(source) { dispatchMain() }
    }

    /// `--shell` takes the rest of the line: the path and the options. It is read only along with `--descriptors`,
    /// which is how the tests launch the service, so that they do not load the personal shell configuration.
    static func shell(from arguments: [String]) -> UserShell {
        var shell = UserShell.fromAccount()
        guard let i = arguments.firstIndex(of: "--shell"), i + 1 < arguments.count else { return shell }
        shell.path = arguments[i + 1]
        shell.environment["SHELL"] = shell.path
        shell.options = Array(arguments[(i + 2)...])
        return shell
    }

    private static func serve(_ descriptor: Int32, _ core: ServiceCore) {
        let channel = Channel(descriptor: descriptor, inputLimit: Frame.windowToServiceLimit)
        Task { await core.serve(channel) }
    }
}
