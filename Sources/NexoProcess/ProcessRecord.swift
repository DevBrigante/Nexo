import CNexoPosix
import Foundation
import NexoProtocol

/// One process, and no other that gets the same number later.
public struct ProcessRun: Hashable, Sendable {
    public let pid: pid_t
    /// Since 1970.
    public let seconds: Int64
    public let microseconds: Int32

    public init(pid: pid_t, seconds: Int64, microseconds: Int32) {
        self.pid = pid
        self.seconds = seconds
        self.microseconds = microseconds
    }

    public var start: Date { Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(microseconds) / 1_000_000) }

    /// Whether it is still there.
    public var isAlive: Bool { ProcessRecord.read(pid)?.run == self }
}

/// What the system tells of a process, in a single look.
public struct ProcessRecord: Equatable, Sendable {
    public let run: ProcessRun
    public let parent: pid_t
    /// The controlling terminal. `nil` without one.
    public let terminal: Int32?

    public init(run: ProcessRun, parent: pid_t, terminal: Int32?) {
        self.run = run
        self.parent = parent
        self.terminal = terminal
    }

    /// `nil` when it has exited, or when the system does not tell.
    public static func read(_ pid: pid_t) -> ProcessRecord? {
        var found = nexo_process()
        guard pid > 0, nexo_read_process(pid, &found) == 0, found.pid == pid else { return nil }
        return ProcessRecord(
            run: ProcessRun(pid: pid, seconds: found.start_seconds, microseconds: found.start_microseconds),
            parent: found.parent, terminal: found.terminal == -1 ? nil : found.terminal
        )
    }

    /// Where the process is. `nil` when the system does not tell, and then `errno` says why.
    public static func folder(of pid: pid_t) -> String? {
        var folder = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard nexo_process_folder(pid, &folder, folder.count) == 0 else { return nil }
        return String(decoding: folder.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// The executable it runs. `nil` when the system does not tell.
    public static func program(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard nexo_process_path(pid, &path, path.count) == 0 else { return nil }
        return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// Whether the process descends from this one, or is it.
    public static func descends(_ pid: pid_t, from ancestor: ProcessRun) -> Bool {
        descends(pid, from: ancestor, read: read)
    }

    static func descends(_ pid: pid_t, from ancestor: ProcessRun, read: (pid_t) -> ProcessRecord?) -> Bool {
        var records: [ProcessRecord] = [], next = pid
        while records.count < AgentCaller.maxDepth, next > 1, let record = read(next) {
            records.append(record)
            // As in `AgentCaller`: a number may have changed hands between two readings.
            if record.run == ancestor { return records.allSatisfy { read($0.run.pid) == $0 } }
            next = record.parent
        }
        return false
    }
}

/// An agent in the foreground of a terminal, and the process it is. Only one that `connects`: what comes from here is who asks and who
/// is asked.
public struct SeenAgent: Equatable, Sendable {
    public let agent: Agent
    public let run: ProcessRun

    public init(agent: Agent, run: ProcessRun) {
        self.agent = agent
        self.run = run
    }

    /// `nil` without one among these, and when it has exited. Nor under one that does not connect: the person
    /// sees only that one.
    init?(among members: [SeenProcess]) {
        guard let found = AgentRecognizer.find(in: members, invokedName: ProgramName.invokedName), found.agent.connects,
              let record = ProcessRecord.read(found.pid) else { return nil }
        self.init(agent: found.agent, run: record.run)
    }
}
