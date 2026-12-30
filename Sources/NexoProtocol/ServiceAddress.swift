import CNexoPosix
import Foundation

/// Where Nexo keeps its data and where the service listens. Only this user has access.
public struct ServiceAddress: Sendable {
    public let base: URL

    public init(base: URL) {
        self.base = base
    }

    /// Where the window looks. `NEXO_HOME` changes the base in tests.
    public static func standard(
        channel: AppChannel = .current, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ServiceAddress {
        given(by: environment)
            ?? ServiceAddress(base: URL.applicationSupportDirectory.appending(path: channel.folderName, directoryHint: .isDirectory))
    }

    /// Only what `NEXO_HOME` says. The window always says it to the service, which never chooses a folder by itself.
    public static func given(by environment: [String: String] = ProcessInfo.processInfo.environment) -> ServiceAddress? {
        guard let base = environment["NEXO_HOME"], !base.isEmpty else { return nil }
        return ServiceAddress(base: URL(filePath: base, directoryHint: .isDirectory))
    }

    public var folder: URL { base.appending(path: "service", directoryHint: .isDirectory) }
    public var lockFile: URL { folder.appending(path: "lock") }
    public var socketFile: URL { folder.appending(path: "nexo.sock") }
    /// For the agents in the terminals. What comes in there never gets to what the window can do.
    public var agentSocketFile: URL { folder.appending(path: "agents.sock") }

    /// Creates the folders with 0700. For a folder that already exists, only removes the access of others.
    public func prepareFolder() throws(NexoError) {
        for path in [base, folder].map({ $0.path(percentEncoded: false) }) {
            var info = stat()
            if lstat(path, &info) != 0 {
                let created = (try? FileManager.default.createDirectory(
                    atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )) != nil
                guard created, lstat(path, &info) == 0 else { throw .serviceUnavailable }
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0 || chmod(path, info.st_mode & 0o700) == 0
            else { throw .serviceUnavailable }
        }
    }

    /// Opens the service socket. Fails if nobody is listening.
    public func connect() throws(NexoError) -> Int32 { try connect(to: socketFile) }

    /// Opens the socket of the agents.
    public func connectAsAgent() throws(NexoError) -> Int32 { try connect(to: agentSocketFile) }

    /// Any other socket of this user, by the path it really has.
    public static func connect(toPath path: String) throws(NexoError) -> Int32 {
        do {
            return try openSocket(URL(filePath: path)) { descriptor, address, size in Darwin.connect(descriptor, address, size) }
        } catch {
            throw .serviceUnavailable
        }
    }

    private func connect(to file: URL) throws(NexoError) -> Int32 {
        do {
            return try Self.openSocket(file) { descriptor, address, size in Darwin.connect(descriptor, address, size) }
        } catch {
            throw .serviceUnavailable
        }
    }

    /// Starts listening on the socket. Call it only while holding the lock: an old socket is deleted.
    public func startListening() throws(NexoError) -> Int32 { try startListening(at: socketFile) }

    /// The same, for the agents.
    public func startListeningToAgents() throws(NexoError) -> Int32 { try startListening(at: agentSocketFile) }

    private func startListening(at file: URL) throws(NexoError) -> Int32 {
        unlink(file.path(percentEncoded: false))
        guard let descriptor = try? Self.openSocket(file, { descriptor, address, size in bind(descriptor, address, size) })
        else { throw .serviceUnavailable }
        guard chmod(file.path(percentEncoded: false), 0o600) == 0, listen(descriptor, 16) == 0 else {
            close(descriptor)
            throw .serviceUnavailable
        }
        return descriptor
    }

    /// Whether the system refuses any socket with a name in this folder, as some sandboxes do. Any other failure is not that.
    public var refusesSocket: Bool {
        guard (try? prepareFolder()) != nil else { return false }
        let file = folder.appending(path: "probe.sock")
        defer { unlink(file.path(percentEncoded: false)) }
        do {
            close(try Self.openSocket(file) { descriptor, address, size in bind(descriptor, address, size) })
            return false
        } catch {
            return error.reason == EPERM || error.reason == EACCES
        }
    }

    /// Only the same Mac user talks to the service.
    public static func isSameUser(_ descriptor: Int32) -> Bool {
        var uid = uid_t.max
        return nexo_peer_uid(descriptor, &uid) == 0 && uid == getuid()
    }

    /// Of `errno`.
    private struct SocketError: Error { var reason: Int32 }

    private static func openSocket(
        _ file: URL, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) throws(SocketError) -> Int32 {
        var address = sockaddr_un()
        let path = file.path(percentEncoded: false).utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw SocketError(reason: ENAMETOOLONG) }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withUnsafeBytes { destination.copyMemory(from: $0) }
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw SocketError(reason: errno) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                use(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let reason = errno
            close(descriptor)
            throw SocketError(reason: reason)
        }
        return descriptor
    }
}

/// Connects to the service and starts it, detached from the window, when it is not running.
public struct ServiceLauncher: Sendable {
    private let address: ServiceAddress
    private let executable: URL
    private let check: PeerCheck

    /// Whatever takes the place of `executable` later is not the service this window answers to.
    public init(address: ServiceAddress, executable: URL) {
        self.address = address
        self.executable = executable
        check = PeerCheck(expected: .ofFile(executable))
    }

    /// Keeps trying until it works or until whoever controls the timeout cancels the task. With a service of another build,
    /// the channel says so in `otherProcess`.
    public func connect() async throws -> Channel {
        try address.prepareFolder()
        let start = ContinuousClock.now
        var nextLaunch = start
        while true {
            if let descriptor = try? address.connect() {
                guard ServiceAddress.isSameUser(descriptor) else {
                    close(descriptor)
                    throw NexoError.serviceUnavailable
                }
                if let channel = await confirm(descriptor) { return channel }
                // It was exiting, or had too many connections.
                nextLaunch = .now
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            // A service that was exiting may still hold the lock, and the new one gives up. Try another one every second.
            let now = ContinuousClock.now
            if now >= nextLaunch {
                try launch()
                nextLaunch = now + .seconds(1)
            }
            // It usually listens within 20 ms, and the person is looking at an empty window.
            try await Task.sleep(for: .milliseconds(now - start < .milliseconds(200) ? 4 : 50))
        }
    }

    /// During a data upgrade only an existing service may answer. Never create folders or start a replacement here.
    public func connectIfRunning() async throws -> Channel {
        let descriptor = try address.connect()
        guard ServiceAddress.isSameUser(descriptor) else {
            close(descriptor)
            throw NexoError.serviceUnavailable
        }
        guard let channel = await confirm(descriptor) else { throw NexoError.channelClosed }
        return channel
    }

    private func confirm(_ descriptor: Int32) async -> Channel? {
        let limit = Frame.serviceToWindowLimit
        switch try? await check.confirmAsWindow(descriptor) {
        case .sameBuild: return Channel(descriptor: descriptor, inputLimit: limit)
        case .other(let process): return Channel(descriptor: descriptor, inputLimit: limit, otherProcess: process)
        case nil:
            close(descriptor)
            return nil
        }
    }

    private func launch() throws {
        let path = executable.path(percentEncoded: false)
        var arguments = [strdup(path), nil]
        // In the folder this window looks at, which may not be the one its own environment says.
        let base = ["NEXO_HOME": address.base.path(percentEncoded: false)]
        let variables = ProcessInfo.processInfo.environment.merging(base) { $1 }
        var environment = variables.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for text in arguments + environment { free(text) }
        }
        var pid: pid_t = 0
        guard nexo_spawn_detached(path, &arguments, &environment, nil, 0, &pid) == 0 else {
            throw NexoError.serviceUnavailable
        }
        Self.reap(pid)
    }

    /// The service is a child of this window while the window lives. If it exits first, someone has to reap it.
    private static func reap(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            waitpid(pid, nil, 0)
            source.cancel()
        }
        source.activate()
    }
}
