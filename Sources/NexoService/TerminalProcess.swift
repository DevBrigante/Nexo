import CNexoPosix
import Foundation
import NexoProtocol

/// What is in the foreground of the terminal.
enum Foreground: Equatable, Sendable {
    case shell
    /// The name is missing when the system does not report it.
    case program(String?)
}

/// A shell and its PTY. Everything runs on the `ServiceCore` queue, callbacks included.
protocol TerminalProcess: AnyObject {
    var pid: pid_t { get }
    /// Starts delivering the output. `onFinish` comes after the last chunk.
    func monitor(onOutput: @escaping (Data) -> Void, onFinish: @escaping () -> Void)
    func send(_ bytes: Data)
    func resize(_ grid: Grid)
    func foreground() -> Foreground
    func currentFolder() -> String?
    /// Asks the shell and the program to exit and, after the delay, kills whatever is left.
    func terminate()
}

typealias ProcessOpener = (UserShell, _ folder: String, Grid, DispatchQueue) throws(NexoError) -> any TerminalProcess

/// `@unchecked`: only used on the queue received at init.
final class PTYProcess: TerminalProcess, @unchecked Sendable {
    private static let killDelay = DispatchTimeInterval.seconds(2)
    /// A PTY delivers at most 1 KB per read, often only a few bytes, and each chunk costs a frame to every window. While a
    /// program keeps printing, the reads of this interval go out together: a screen shows no more than that.
    private static let flushInterval = DispatchTimeInterval.milliseconds(2)
    /// Goes out at once from here on, so that interpreting it does not hold the other terminals for long.
    private static let outputLimit = 4 << 10
    /// After this long without output, the next chunks go out without waiting: the echo of a key, the redraw it causes and
    /// the queries a program sends one after the other when it starts.
    private static let quietTime = DispatchTimeInterval.milliseconds(8)
    private static let burst = 32

    let pid: pid_t
    private let master: Int32
    private let queue: DispatchQueue
    private var readSource: (any DispatchSourceRead)?
    private var writeSource: (any DispatchSourceWrite)?
    private var exitSource: (any DispatchSourceProcess)?
    /// The master can be closed only after the sources let go of it.
    private let masterSources = DispatchGroup()
    private var pendingInput = Data()
    private var pendingOutput = Data()
    private var nextFlush = DispatchTime.now()
    private var lastRead = DispatchTime.now() - PTYProcess.quietTime
    /// Chunks that still go out without waiting.
    private var immediate = 0
    private var flushScheduled = false
    private var onOutput: ((Data) -> Void)?
    private var onFinish: (() -> Void)?
    private var terminating = false
    private var released = false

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
        let readCount = withUnsafeTemporaryAllocation(byteCount: 64 << 10, alignment: 1) { buffer in
            let readCount = read(master, buffer.baseAddress, buffer.count)
            // After `terminate` nobody takes the output. It is still read, so that the program does not get stuck.
            if readCount > 0, onOutput != nil {
                pendingOutput.append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[..<readCount]))
            }
            return readCount
        }
        if readCount > 0 {
            let now = DispatchTime.now()
            if now >= lastRead + Self.quietTime { immediate = Self.burst }
            lastRead = now
            flushWhenDue()
            return true
        }
        if readCount < 0, errno == EINTR { return true }
        // With nobody on the other side, the source would fire nonstop.
        if readCount == 0 || errno != EAGAIN {
            flushOutput()
            readSource?.cancel()
            readSource = nil
        }
        return false
    }

    private func flushWhenDue() {
        guard !pendingOutput.isEmpty else { return }
        if immediate > 0 {
            immediate -= 1
            return flushOutput()
        }
        if pendingOutput.count >= Self.outputLimit || DispatchTime.now() >= nextFlush { return flushOutput() }
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: nextFlush) {
            self.flushScheduled = false
            self.flushWhenDue()
        }
    }

    private func flushOutput() {
        guard !pendingOutput.isEmpty else { return }
        nextFlush = DispatchTime.now() + Self.flushInterval
        let bytes = pendingOutput
        pendingOutput = Data()
        onOutput?(bytes)
    }

    private func shellExited() {
        waitpid(pid, nil, 0)
        exitSource?.cancel()
        exitSource = nil
        // The last thing the shell wrote may not have been read yet. The limit avoids getting stuck with a
        // program that keeps writing.
        var chunks = 0
        while readSource != nil, chunks < 256, readChunk() { chunks += 1 }
        flushOutput()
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
        // It was written for the grid from before.
        flushOutput()
        _ = nexo_resize_pty(master, UInt16(grid.columns), UInt16(grid.rows))
    }

    func foreground() -> Foreground {
        let group = nexo_foreground_group(master)
        guard group > 0, group != pid else { return .shell }
        let process = nexo_process_in_group(group)
        // The program may have just exited, and the shell has not taken the terminal back yet.
        guard process > 0 else { return .shell }
        return .program(ProgramName.read(process))
    }

    func currentFolder() -> String? {
        var folder = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard nexo_process_folder(pid, &folder, folder.count) == 0 else { return nil }
        return String(decoding: folder.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    func terminate() {
        guard !terminating else { return }
        terminating = true
        onOutput = nil
        pendingOutput = Data()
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
