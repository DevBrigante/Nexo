import CNexoPosix
import Foundation
import NexoProcess
import NexoProtocol

/// A shell and its PTY. Everything runs on the `ServiceCore` queue, callbacks included.
protocol TerminalProcess: AnyObject {
    var pid: pid_t { get }
    /// Starts delivering the output. `onFinish` comes after the last chunk.
    func monitor(onOutput: @escaping (Data) -> Void, onFinish: @escaping () -> Void)
    func send(_ bytes: Data)
    func resize(_ grid: Grid)
    func foreground() -> Foreground
    /// The process group in front. `nil` when the system does not tell.
    func foregroundGroup() -> pid_t?
    /// What is in front and, when it is an agent, which process it is, all from one look of the system.
    func look() -> (foreground: Foreground, agent: SeenAgent?)
    /// With the shell in front, the job it has in the background or suspended. `.shell` without any, and never for a helper
    /// of the shell or of its prompt.
    func background() -> Foreground
    /// The process groups of the jobs of the shell, also the one in front. `nil` when the system does not tell. With another
    /// program in the place of the shell, they are of that program.
    func jobs() -> Set<pid_t>?
    /// Whether what is typed now is a line the program does not show.
    func hidesInput() -> Bool
    /// Whether what is typed now goes key by key to who reads it, as at the prompt of a shell.
    func readsKeys() -> Bool
    /// Delivers now what was already printed and not read yet.
    func drain()
    func currentFolder() -> String?
    /// Where the shell and everything it started are. `nil` when the system does not tell of any of them.
    func folders() -> Set<String>?
    /// Whether anything the shell started is alive, even a helper, also in the background, suspended or in the place of the
    /// shell. True when the system does not tell.
    func hasPrograms() -> Bool
    /// The shell and everything it started have exited.
    var isGone: Bool { get }
    /// Asks the shell and the program to exit and, after the delay, kills whatever is left.
    func terminate()
}

/// For who has none to tell.
extension TerminalProcess {
    func foregroundGroup() -> pid_t? { nil }
    func look() -> (foreground: Foreground, agent: SeenAgent?) { (foreground(), nil) }
    func jobs() -> Set<pid_t>? { [] }
    func readsKeys() -> Bool { true }
    func drain() {}
    func folders() -> Set<String>? { currentFolder().map { [$0] } }
}

typealias ProcessOpener = (UserShell, _ folder: String, Grid, DispatchQueue) throws(NexoError) -> any TerminalProcess

/// `@unchecked`: only used on the queue received at init.
final class PTYProcess: TerminalProcess, @unchecked Sendable {
    private static let killDelay = DispatchTimeInterval.seconds(2)

    let pid: pid_t
    private let shellName: String
    private let master: Int32
    private let queue: DispatchQueue
    private var readSource: (any DispatchSourceRead)?
    private var writeSource: (any DispatchSourceWrite)?
    private var exitSource: (any DispatchSourceProcess)?
    /// The master can be closed only after the sources let go of it.
    private let masterSources = DispatchGroup()
    private var pendingInput = Data()
    private var onOutput: ((Data) -> Void)?
    private var onFinish: (() -> Void)?
    private var terminating = false
    private var released = false
    private var exited = false

    init(shell: UserShell, folder: String, grid: Grid, queue: DispatchQueue) throws(NexoError) {
        var arguments = shell.arguments.map { strdup($0) } + [nil]
        var environment = shell.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for text in arguments + environment { free(text) }
        }
        var pid: pid_t = 0
        let master = nexo_open_pty(
            shell.path, &arguments, &environment, folder, UInt16(grid.columns), UInt16(grid.rows), &pid
        )
        guard master >= 0 else { throw .shellFailedToOpen }
        self.pid = pid
        shellName = shell.name
        self.master = master
        self.queue = queue
    }

    func monitor(onOutput: @escaping (Data) -> Void, onFinish: @escaping () -> Void) {
        self.onOutput = onOutput
        self.onFinish = onFinish

        // The sources keep this object alive until `release`, so that the wait in `terminate` does not lose it.
        let readSource = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        readSource.setEventHandler { _ = self.readChunk() }
        activate(readSource)
        self.readSource = readSource

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { self.shellExited() }
        source.activate()
        exitSource = source
    }

    private func activate(_ source: any DispatchSourceProtocol) {
        masterSources.enter()
        source.setCancelHandler { self.masterSources.leave() }
        source.activate()
    }

    /// False when there is nothing more to read for now.
    private func readChunk() -> Bool {
        var bytes = Data(count: 64 << 10)
        let readCount = bytes.withUnsafeMutableBytes { read(master, $0.baseAddress, $0.count) }
        if readCount > 0 {
            onOutput?(bytes.prefix(readCount))
            return true
        }
        if readCount < 0, errno == EINTR { return true }
        // With nobody on the other side, the source would fire nonstop.
        if readCount == 0 || errno != EAGAIN {
            readSource?.cancel()
            readSource = nil
        }
        return false
    }

    /// The limit avoids getting stuck with a program that keeps writing. It is far more than a terminal holds unread.
    func drain() {
        var chunks = 0
        while readSource != nil, chunks < 256, readChunk() { chunks += 1 }
    }

    private func shellExited() {
        waitpid(pid, nil, 0)
        exited = true
        exitSource?.cancel()
        exitSource = nil
        // The last thing the shell wrote may not have been read yet.
        drain()
        onFinish?()
        onOutput = nil
        onFinish = nil
        // When Nexo is the one closing, the delay for those that ignore SIGHUP is still running.
        if !terminating { release() }
    }

    func send(_ bytes: Data) {
        guard !released else { return }
        pendingInput.append(bytes)
        writePending()
    }

    private func writePending() {
        while !pendingInput.isEmpty {
            let written = pendingInput.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
            if written < 0, errno == EINTR { continue }
            if written < 0, errno == EAGAIN {
                // The program is not reading. Wait without blocking the other terminals.
                if writeSource == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
                    source.setEventHandler { self.writePending() }
                    activate(source)
                    writeSource = source
                }
                return
            }
            pendingInput = written < 0 ? Data() : Data(pendingInput.dropFirst(written))
        }
        writeSource?.cancel()
        writeSource = nil
    }

    func resize(_ grid: Grid) {
        _ = nexo_resize_pty(master, UInt16(grid.columns), UInt16(grid.rows))
    }

    func foreground() -> Foreground { look().foreground }

    func look() -> (foreground: Foreground, agent: SeenAgent?) {
        Foreground.look(shell: pid, openedAs: shellName) { nexo_foreground_group(master) }
    }

    func foregroundGroup() -> pid_t? {
        guard !released else { return nil }
        let group = nexo_foreground_group(master)
        return group > 0 ? group : nil
    }

    func background() -> Foreground { exited ? .shell : .background(of: pid) }

    func jobs() -> Set<pid_t>? { exited ? [] : Foreground.jobs(of: pid) }

    func hidesInput() -> Bool { !released && nexo_hides_input(master) != 0 }

    func readsKeys() -> Bool { released || nexo_reads_keys(master) != 0 }

    /// The shell, or the program that took its place.
    private func occupant() -> Foreground { ProgramName.occupant(of: pid, openedAs: shellName) }

    func currentFolder() -> String? { ProcessRecord.folder(of: pid) }

    func folders() -> Set<String>? {
        var programs = [pid_t](repeating: 0, count: 1024), folders: Set<String> = []
        let count = nexo_shell_programs(pid, &programs, Int32(programs.count))
        guard count >= 0 else { return nil }
        for program in (exited ? [] : [pid]) + programs.prefix(Int(count)) {
            guard let folder = ProcessRecord.folder(of: program) else {
                // It has just exited.
                if errno == ESRCH { continue }
                return nil
            }
            folders.insert(folder)
        }
        return folders
    }

    /// Once the shell exits, its number may belong to another process.
    func hasPrograms() -> Bool { nexo_shell_has_programs(pid) != 0 || (!exited && occupant() != .shell) }

    var isGone: Bool { exited && !hasPrograms() }

    func terminate() {
        guard !terminating else { return }
        terminating = true
        onOutput = nil
        let group = nexo_foreground_group(master)
        if group > 1, group != pid { kill(-group, SIGHUP) }
        kill(-pid, SIGHUP)
        queue.asyncAfter(deadline: .now() + Self.killDelay) {
            // By session, not by terminal: when the shell exits, the system detaches those left from the terminal,
            // but they stay in the same session.
            nexo_signal_session(self.pid, SIGKILL)
            self.release()
        }
    }

    private func release() {
        readSource?.cancel()
        writeSource?.cancel()
        readSource = nil
        writeSource = nil
        pendingInput = Data()
        released = true
        masterSources.notify(queue: queue) { close(self.master) }
    }
}
