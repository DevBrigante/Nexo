#if DEBUG
import Foundation
import NexoProtocol
import NexoService

/// The real `nexo-service`, with `/bin/zsh -f` and the terminals kept in `home`. It takes connections as the one of the app
/// does, except that they arrive through a socket it inherits: some sandboxes refuse one with a name.
public final class DetachedService: @unchecked Sendable {
    public struct Refused: Error {}

    public let process: ChildProcess
    /// A connection the service takes as one from its own build, whoever has it.
    public let confirmed: Channel
    private let feed: Int32

    /// `window` is the program it answers to.
    public init(home: URL, trusting window: CodeHash) throws {
        guard let program = builtProgram("nexo-service") else { throw ChildProcess.FailedToStart() }
        let (feed, feedSide) = try Self.pair(), (windowSide, serviceSide) = try Self.pair()
        self.feed = feed
        confirmed = Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)
        defer {
            close(feedSide)
            close(serviceSide)
        }
        process = try ChildProcess(
            program,
            ["--accept-from", "3", "--descriptors", "4", "--trust", window.hex, "--store", "--shell", "/bin/zsh", "-f"],
            descriptors: [feedSide, serviceSide], environment: ["NEXO_HOME": home.path]
        )
    }

    deinit {
        confirmed.close()
        close(feed)
    }

    public var pid: pid_t { process.pid }
    public var isRunning: Bool { process.exitCode() == nil }

    private static func pair() throws -> (Int32, Int32) {
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw Refused() }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        return (ends[0], ends[1])
    }

    /// The window side of a new connection, once the service has taken it: until then, the last program to use it is this one.
    public func connect() async throws -> Int32 {
        let (windowSide, serviceSide) = try Self.pair()
        let sent = PassedDescriptor.send(serviceSide, to: feed)
        close(serviceSide)
        let deadline = ContinuousClock.now + .seconds(30)
        while sent, ContinuousClock.now < deadline, isRunning {
            // `nil` when the service has already closed it.
            guard let user = ProcessToken(peerOf: windowSide), user.pid != pid else { return windowSide }
            try await Task.sleep(for: .milliseconds(5))
        }
        close(windowSide)
        throw Refused()
    }

    /// What `ServiceLauncher` does with the socket, for a window that expects this service.
    public func connect(expecting service: CodeHash?) async throws -> Channel {
        while true {
            let descriptor = try await connect()
            let limit = Frame.serviceToWindowLimit
            switch try? await PeerCheck(expected: service).confirmAsWindow(descriptor) {
            case .sameBuild: return Channel(descriptor: descriptor, inputLimit: limit)
            case .other(let process): return Channel(descriptor: descriptor, inputLimit: limit, otherProcess: process)
            case nil:
                close(descriptor)
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}
#endif
