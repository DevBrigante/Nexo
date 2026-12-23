import Dispatch
import Foundation

/// A connection between window and service, over a Unix socket or one side of a `socketpair`.
///
/// The receiver pulls one frame at a time. While nobody pulls, the channel reads a little ahead, and the other side waits.
public final class Channel: @unchecked Sendable {
    private static let readAhead = 1 << 20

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
    }

    /// Takes ownership of the descriptor. `inputLimit` is the largest body accepted from the other side.
    public init(descriptor: Int32, inputLimit: Int) {
        self.descriptor = descriptor
        reader = FrameReader(limit: inputLimit)

        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))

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
            outgoing.append(PendingFrame(bytes: bytes, kind: frame.kind))
            queued += bytes.count
        }
        queue.async { self.writePending() }
    }

    /// Bytes the other side has not received yet.
    public var queuedBytes: Int {
        lock.withLock { queued }
    }

    /// Drops the terminal text that has not started to go out. Responses and events stay.
    public func discardText() {
        lock.withLock {
            let inProgress = sentOfFirst > 0 ? 1 : 0
            let kept = outgoing.prefix(inProgress) + outgoing.dropFirst(inProgress).filter { $0.kind == .control }
            outgoing = Array(kept)
            queued = outgoing.reduce(0) { $0 + $1.bytes.count } - sentOfFirst
            awaitingRoom = true
        }
        // An empty queue is not enough to report: small frames enter the socket whole or not at all, so the discard
        // may leave nothing here while the other side is still stalled. This pass only starts waiting for room.
        queue.async { self.writePending() }
    }

    /// Called every time the queue becomes empty because the other side took what was in it.
    public func whenDrained(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { onDrain = action }
    }

    private func writePending(hasRoom: Bool = false) {
        guard end == nil else { return }
        var failed = false
        var blocked = false
        let drained: (@Sendable () -> Void)? = lock.withLock {
            if hasRoom { awaitingRoom = false }
            guard !awaitingRoom else {
                blocked = true
                return nil
            }
            var completed = 0
            defer { outgoing.removeFirst(completed) }
            while completed < outgoing.count {
                let bytes = outgoing[completed].bytes
                let written = bytes.withUnsafeBytes { bytes in
                    write(descriptor, bytes.baseAddress! + sentOfFirst, bytes.count - sentOfFirst)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    blocked = errno == EAGAIN
                    failed = !blocked
                    return nil
                }
                sentOfFirst += written
                queued -= written
                if sentOfFirst == bytes.count {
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
