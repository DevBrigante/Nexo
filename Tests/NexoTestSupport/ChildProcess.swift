import CNexoPosix
import Foundation

private final class Marker {}

/// Where the build leaves this executable of the package.
public func builtProgram(_ name: String) -> URL? {
    var folder = Bundle(for: Marker.self).bundleURL
    for _ in 0..<5 {
        let candidate = folder.appending(path: name)
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        folder.deleteLastPathComponent()
    }
    return nil
}

/// A detached process that does not outlive the test.
public final class ChildProcess {
    public struct FailedToStart: Error {}

    public let pid: pid_t
    private var status: Int32?

    /// The descriptors reach it as 3, 4... and stay open here too.
    public init(
        _ program: URL, _ arguments: [String], descriptors: [Int32] = [], environment: [String: String] = [:]
    ) throws {
        let environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        var c = ([program.path] + arguments).map { strdup($0) } + [nil]
        var e = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (c + e).forEach { free($0) } }
        var pid: pid_t = 0
        guard nexo_spawn_detached(program.path, &c, &e, descriptors, Int32(descriptors.count), &pid) == 0
        else { throw FailedToStart() }
        self.pid = pid
    }

    /// `nil` while it runs. A signal gives a negative number.
    public func exitCode() -> Int32? {
        var raw: Int32 = 0
        if status == nil, waitpid(pid, &raw, WNOHANG) == pid {
            status = raw & 0x7F == 0 ? (raw >> 8) & 0xFF : -(raw & 0x7F)
        }
        return status
    }

    public func signal(_ number: Int32) {
        // Once reaped, the number may belong to another process.
        if exitCode() == nil { kill(pid, number) }
    }

    deinit {
        guard exitCode() == nil else { return }
        kill(pid, SIGKILL)
        waitpid(pid, nil, 0)
    }
}
