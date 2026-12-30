import CNexoPosix
import Dispatch
import Foundation

/// A connection between window and service, over a Unix socket or one side of a `socketpair`.
///
/// The receiver pulls one frame at a time. While nobody pulls, the channel reads a little ahead, and the other side waits.
public final class Channel: @unchecked Sendable {
    private static let readAhead = 1 << 20

    /// Who is on the other side, when it was not confirmed to be of the same build.
    public let otherProcess: ProcessToken?

    private let descriptor: Int32
    private let queue = DispatchQueue(label: "nexo.channel")

    // Only on the queue.
    private var reader: FrameReader
    private var readSource: DispatchSourceRead?
    private var readPaused = true
    private var end: Result<Void, any Error>?
    private var waiter: CheckedContinuation<Frame?, any Error>?
    private var writeSource: DispatchSourceWrite?
    private var writePaused = true

    // Under the lock, because the sender needs to know right away how much is queued.
    private let lock = NSLock()
    private var outgoing: [PendingFrame] = []
    private var sentOfFirst = 0
    private var queued = 0
    private var closed = false
    /// After a discard, only the system saying the socket has room counts as the other side reading again.
    private var awaitingRoom = false
    private var onDrain: (@Sendable () -> Void)?

    private struct PendingFrame {
        var bytes: Data
        var kind: Frame.Kind
        /// Only for output: whose text is lost if this frame is dropped.
        var terminal: TerminalID?
    }

    /// Takes ownership of the descriptor. `inputLimit` is the largest body accepted from the other side.
    public init(descriptor: Int32, inputLimit: Int, otherProcess: ProcessToken? = nil) {
        self.descriptor = descriptor
        self.otherProcess = otherProcess
        reader = FrameReader(limit: inputLimit)

        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)

        let readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        // The sources keep the channel alive until `shutDown`, which runs whenever one of the sides closes.
        readSource.setEventHandler { self.readAvailable() }
        writeSource.setEventHandler { self.writePending(hasRoom: true) }
        let group = DispatchGroup()
        for source in [readSource as any DispatchSourceProtocol, writeSource] {
            group.enter()
            source.setCancelHandler { group.leave() }
        }
        // The descriptor number can be reused only after both sources let go of it.
        group.notify(queue: queue) { Darwin.close(descriptor) }
        self.readSource = readSource
        self.writeSource = writeSource
        queue.async { self.resumeReading() }
    }

    // MARK: Receiving

    /// The next frame; `nil` when the other side closed. An invalid frame closes the connection and throws.
    public func next() async throws -> Frame? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.waiter = continuation
                self.deliver()
            }
        }
    }

    private func deliver() {
        guard let waiter else { return }
        do {
            if let frame = try reader.next() {
                self.waiter = nil
                waiter.resume(returning: frame)
            } else if let end {
                self.waiter = nil
                waiter.resume(with: end.map { nil })
                return
            }
        } catch {
            self.waiter = nil
            waiter.resume(throwing: error)
            shutDown(.failure(error))
            return
        }
        if reader.pendingBytes < Self.readAhead || self.waiter != nil { resumeReading() }
    }

    private func readAvailable() {
        guard end == nil else { return }
        let readCount = withUnsafeTemporaryAllocation(byteCount: 64 << 10, alignment: 1) { buffer in
            let readCount = read(descriptor, buffer.baseAddress, buffer.count)
            if readCount > 0 { reader.append(UnsafeRawBufferPointer(rebasing: buffer[..<readCount])) }
            return readCount
        }
        if readCount == 0 || (readCount < 0 && errno != EAGAIN && errno != EINTR) {
            shutDown(.success(()))
        }
        deliver()
        if waiter == nil, reader.pendingBytes >= Self.readAhead { pauseReading() }
    }

    private func resumeReading() {
        guard readPaused, end == nil else { return }
        readPaused = false
        readSource?.resume()
    }

    private func pauseReading() {
        guard !readPaused, end == nil else { return }
        readPaused = true
        readSource?.suspend()
    }

    // MARK: Sending

    public func send(_ frame: Frame) {
        lock.withLock {
            guard !closed else { return }
            let bytes = frame.encoded
            let terminal = frame.kind == .output ? frame.terminal?.id : nil
            outgoing.append(PendingFrame(bytes: bytes, kind: frame.kind, terminal: terminal))
            if frame.kind != .snapshot { queued += bytes.count }
        }
        queue.async { self.writePending() }
    }

    /// Bytes the other side has not received yet, apart from snapshots: they have their own limit and are never dropped.
    public var queuedBytes: Int {
        lock.withLock { queued }
    }

    /// The other side has room for a snapshot: the previous one went out whole and, after a discard, it reads again.
    public var canTakeSnapshot: Bool {
        lock.withLock { !awaitingRoom && !outgoing.contains { $0.kind == .snapshot } }
    }

    /// Drops the output that has not started to go out, and returns the terminals that lost some. Everything else stays:
    /// a snapshot dropped again and again would never arrive.
    public func discardOutput() -> Set<TerminalID> {
        let lost: Set<TerminalID> = lock.withLock {
            let inProgress = outgoing.prefix(sentOfFirst > 0 ? 1 : 0)
            let waiting = outgoing.dropFirst(inProgress.count)
            let dropped = waiting.filter { $0.kind == .output }
            outgoing = inProgress + waiting.filter { $0.kind != .output }
            queued -= dropped.reduce(0) { $0 + $1.bytes.count }
            awaitingRoom = true
            return Set(dropped.compactMap(\.terminal))
        }
        // An empty queue is not enough to report: small frames enter the socket whole or not at all, so the discard
        // may leave nothing here while the other side is still stalled. This pass only starts waiting for room.
        queue.async { self.writePending() }
        return lost
    }

    /// Called every time the other side takes a snapshot or all that was in the queue, or reads again after a discard.
    public func whenDrained(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { onDrain = action }
    }

    private func writePending(hasRoom: Bool = false) {
        guard end == nil else { return }
        var failed = false
        var blocked = false
        let drained: (@Sendable () -> Void)? = lock.withLock {
            var progressed = hasRoom && awaitingRoom
            if hasRoom { awaitingRoom = false }
            guard !awaitingRoom else {
                blocked = true
                return nil
            }
            var completed = 0
            defer { outgoing.removeFirst(completed) }
            while completed < outgoing.count {
                let bytes = outgoing[completed].bytes
                // Without a signal when the other side has closed. `SO_NOSIGPIPE` does not do: macOS refuses it after that.
                let written = bytes.withUnsafeBytes { bytes in
                    Darwin.send(descriptor, bytes.baseAddress! + sentOfFirst, bytes.count - sentOfFirst, Int32(MSG_NOSIGNAL))
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    blocked = errno == EAGAIN
                    failed = !blocked
                    return progressed ? onDrain : nil
                }
                let isSnapshot = outgoing[completed].kind == .snapshot
                sentOfFirst += written
                if !isSnapshot { queued -= written }
                if sentOfFirst == bytes.count {
                    if isSnapshot { progressed = true }
                    completed += 1
                    sentOfFirst = 0
                }
            }
            return onDrain
        }
        if failed {
            shutDown(.success(()))
            deliver()
        } else if blocked, writePaused {
            writePaused = false
            writeSource?.resume()
        } else if !blocked, !writePaused {
            writePaused = true
            writeSource?.suspend()
        }
        drained?()
    }

    // MARK: Close

    /// Asks the system now, because the end of the other side may still be waiting to be read. A signal in the middle is no
    /// answer: taken for the end, it would leave out who is still there.
    package var peerIsConnected: Bool {
        lock.withLock {
            guard !closed else { return false }
            // With something still to read, the end of the other side shows only here.
            var status = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            var found: Int32
            repeat { found = poll(&status, 1, 0) } while found < 0 && errno == EINTR
            guard found >= 0, status.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0 else { return false }
            var byte: UInt8 = 0
            var count: Int
            repeat { count = recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) } while count < 0 && errno == EINTR
            return count > 0 || (count < 0 && errno == EAGAIN)
        }
    }

    /// Who used the other side last, as long as that process opened it by itself. `nil` when it did not, which is how one gets a
    /// socket from another, and when it has exited.
    package var ownPeer: ProcessToken? {
        lock.withLock {
            // As in `closeNow`, the number is still of this socket.
            guard !closed, let peer = ProcessToken(peerOf: descriptor), peer.opened(peerOf: descriptor) else { return nil }
            return peer
        }
    }

    /// Whether macOS confirms that who used the other side last runs this code, and that this very program opened it. Without the
    /// second, another one could write here and then become the expected one with `exec`.
    package func isPeer(running code: CodeHash) -> Bool {
        lock.withLock {
            var identity = audit_token_t()
            guard !closed, nexo_peer_token(descriptor, &identity) == 0 else { return false }
            let peer = ProcessToken(identity)
            // The last look is for what may have changed since the first.
            return peer.opened(peerOf: descriptor) && code.isRunning(in: identity) && ProcessToken(peerOf: descriptor) == peer
        }
    }

    /// By the time this returns, the other side already finds the connection over. What is still in the queue is lost: for who
    /// has nothing more to say, and cannot have the other side act for it later.
    package func closeNow() {
        lock.withLock {
            // Until `closed`, which this lock guards, nobody lets go of the descriptor: the number is still of this socket.
            if !closed { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
        }
        close()
    }

    /// What was sent before still goes out, as far as the other side has room for it.
    public func close() {
        queue.async {
            self.shutDown(.success(()))
            self.deliver()
        }
    }

    private func shutDown(_ result: Result<Void, any Error>) {
        guard end == nil else { return }
        end = result
        lock.withLock {
            closed = true
            outgoing = []
            queued = 0
            onDrain = nil
        }
        // Cancelling a suspended source does not trigger its cancel handler: it has to be active.
        readSource?.cancel()
        writeSource?.cancel()
        if readPaused { readSource?.resume() }
        if writePaused { writeSource?.resume() }
        readSource = nil
        writeSource = nil
    }
}
