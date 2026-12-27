import CNexoPosix
import Foundation

/// Where Nexo keeps its data and where the service listens. Only this user has access.
public struct ServiceAddress: Sendable {
    public let base: URL

    public init(base: URL) {
        self.base = base
    }

    /// `NEXO_HOME` changes the base in tests.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> ServiceAddress {
        if let base = environment["NEXO_HOME"], !base.isEmpty {
            return ServiceAddress(base: URL(filePath: base, directoryHint: .isDirectory))
        }
        return ServiceAddress(base: URL.applicationSupportDirectory.appending(path: "Nexo", directoryHint: .isDirectory))
    }

    public var folder: URL { base.appending(path: "service", directoryHint: .isDirectory) }
    public var lockFile: URL { folder.appending(path: "lock") }
    public var socketFile: URL { folder.appending(path: "nexo.sock") }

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
    public func connect() throws(NexoError) -> Int32 {
        try openSocket { descriptor, address, size in Darwin.connect(descriptor, address, size) }
    }

    /// Starts listening on the socket. Call it only while holding the lock: an old socket is deleted.
    public func startListening() throws(NexoError) -> Int32 {
        unlink(socketFile.path(percentEncoded: false))
        let descriptor = try openSocket { descriptor, address, size in bind(descriptor, address, size) }
        guard chmod(socketFile.path(percentEncoded: false), 0o600) == 0, listen(descriptor, 16) == 0 else {
            close(descriptor)
            throw .serviceUnavailable
        }
        return descriptor
    }

    /// Only the same Mac user talks to the service.
    public static func isSameUser(_ descriptor: Int32) -> Bool {
        var uid = uid_t.max
        return nexo_peer_uid(descriptor, &uid) == 0 && uid == getuid()
    }

    private func openSocket(
        _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) throws(NexoError) -> Int32 {
        var address = sockaddr_un()
        let path = socketFile.path(percentEncoded: false).utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw .serviceUnavailable }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withUnsafeBytes { destination.copyMemory(from: $0) }
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw .serviceUnavailable }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                use(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(descriptor)
            throw .serviceUnavailable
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
        var attempt = 0
        while true {
            if let descriptor = try? address.connect() {
                guard ServiceAddress.isSameUser(descriptor) else {
                    close(descriptor)
                    throw NexoError.serviceUnavailable
                }
                if let channel = await confirm(descriptor) { return channel }
                // It was exiting, or had too many connections.
                attempt = 0
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            // A service that was exiting may still hold the lock, and the new one gives up. Try another one every second.
            if attempt % 20 == 0 { try launch() }
            attempt += 1
            try await Task.sleep(for: .milliseconds(50))
        }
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
        var environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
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
