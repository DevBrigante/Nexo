import Foundation
import NexoProtocol
import Synchronization

/// The disk, asked after an integration started to write. The service does not end before that is over, and a disk that went
/// away may never answer.
enum IntegrationDisk {
    private static let queue = DispatchQueue(label: "nexo.integration.disk", attributes: .concurrent)

    private final class Said<Answer: Sendable>: Sendable {
        let answer = Mutex<Answer?>(nil)
    }

    /// `nil` when it is late. Nobody waits for that thread anymore, so `question` only reads, or changes nothing that is not
    /// as it saw it right before.
    @discardableResult
    static func ask<Answer: Sendable>(until deadline: GitCommand.Deadline, _ question: @escaping () -> Answer) -> Answer? {
        let ended = DispatchSemaphore(value: 0), said = Said<Answer>()
        // Whoever asks does nothing until this ends, or never looks at it again.
        nonisolated(unsafe) let question = question
        queue.async {
            let answer = question()
            said.answer.withLock { $0 = answer }
            ended.signal()
        }
        guard ended.wait(timeout: .now() + max(0, deadline.remaining())) == .success else { return nil }
        return said.answer.withLock { $0 }
    }

    /// Of an ordinary file, a little at a time. Answers how much it was, or `nil` when that is not known.
    static func read(
        _ path: Data, in folder: String, until deadline: GitCommand.Deadline, _ each: (UnsafeRawBufferPointer) -> Void
    ) -> Int? {
        let name = Array(folder.utf8) + [UInt8(ascii: "/")] + Array(path) + [0]
        let descriptor = name.withUnsafeBufferPointer {
            $0.withMemoryRebound(to: CChar.self) { open($0.baseAddress!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        }
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat(), size = 0
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var bytes = [UInt8](repeating: 0, count: 64 << 10)
        while deadline.remaining() > 0 {
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return size }
            bytes.withUnsafeBytes { each(UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            size += count
        }
        return nil
    }
}

/// What Git keeps of a worktree, for a branch that no worktree has, in a folder of ours that goes away with this. Asked from
/// where the repository keeps everything, Git would go by the settings that are only of its main worktree.
final class LoneRecord {
    private var folder: URL?

    deinit { if let folder { try? FileManager.default.removeItem(at: folder) } }

    /// Always the same one. `nil` when the disk refuses.
    func path(in common: String, at commit: String) -> String? {
        if let folder { return folder.path(percentEncoded: false) }
        let new = FileManager.default.temporaryDirectory.appending(path: "nexo-\(UUID().uuidString)", directoryHint: .notDirectory)
        guard mkdir(new.path(percentEncoded: false), 0o700) == 0 else { return nil }
        for (name, text) in [("HEAD", commit), ("commondir", common)] {
            guard (try? Data((text + "\n").utf8).write(to: new.appending(path: name))) != nil else {
                try? FileManager.default.removeItem(at: new)
                return nil
            }
        }
        folder = new
        return new.path(percentEncoded: false)
    }
}
