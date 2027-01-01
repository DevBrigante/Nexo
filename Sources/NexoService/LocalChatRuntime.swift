import Darwin
import Foundation
import NexoChat
import NexoProcess
import Synchronization

/// The CLIs of this Mac, each in a `ChatProcess`. A provider without proof is never looked for, and nothing of it starts.
final class LocalChatRuntime: ChatRuntime {
    /// One less than `ChatProcess` takes: the other is for the questions about an account.
    let capacity = 4

    /// A file as it is now. Another one in its place is another version until it says otherwise.
    private struct Program: Hashable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }

    private let keeper: String?
    private let proofs: [ChatProof]
    private let home: String
    private let versions = Mutex<[Program: String]>([:])

    init(keeper: URL?, proofs: [ChatProof], home: String = NSHomeDirectory()) {
        self.keeper = keeper?.path(percentEncoded: false)
        self.proofs = proofs
        self.home = home
    }

    func evidence(for installation: ChatInstallation, account: UUID) -> ChatControlEvidence? {
        proofs.first { $0.provider == installation.provider && $0.version == installation.version }?.evidence(account: account)
    }

    func installation(of provider: ChatProvider) async -> ChatInstallation? {
        guard proofs.contains(where: { $0.provider == provider }) else { return nil }
        for folder in [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] {
            guard let program = Self.program(at: folder + "/" + Self.name(of: provider)) else { continue }
            guard let version = await version(of: program) else { return nil }
            return ChatInstallation(provider: provider, executable: program.path, version: version)
        }
        return nil
    }

    func start(
        _ launch: ChatLaunch, onEvent: @escaping @Sendable (ChatProcessEvent) -> Void
    ) throws(ChatTransportFailure) -> any ChatTransport {
        guard let keeper, let process = try? ChatProcess(launch, supervisor: keeper, onEvent: onEvent) else { throw ChatTransportFailure() }
        return Transport(process: process)
    }

    private struct Transport: ChatTransport {
        let process: ChatProcess

        func send(_ json: Data, id: UInt64) -> ChatSubmission {
            switch process.send(json, id: id) {
            case .queued: .queued
            case .busy: .busy
            case .closed: .closed
            case .invalidLine: .invalidLine
            }
        }

        func stop() { process.stop() }
    }

    // MARK: Programs

    private static func name(of provider: ChatProvider) -> String {
        switch provider {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }

    /// One that somebody else can write may be anything by the time it runs.
    private static func program(at path: String) -> Program? {
        guard let real = GitCommand.resolved(path) else { return nil }
        var info = stat()
        guard lstat(real, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_uid == getuid() || info.st_uid == 0, access(real, X_OK) == 0 else { return nil }
        return Program(
            path: real, device: info.st_dev, inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec,
            nanoseconds: info.st_mtimespec.tv_nsec
        )
    }

    /// What it says of itself, in a process with nothing of the person.
    private func version(of program: Program) async -> String? {
        if let known = versions.withLock({ $0[program] }) { return known }
        let inbox = ChatInbox(limit: 64 << 10), starting = Mutex<(any ChatTransport)?>(nil)
        guard let transport = try? start(ChatLaunch(
            executable: program.path, arguments: ["--version"],
            environment: ["HOME": "/var/empty", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"], directory: "/"
        ), onEvent: { event in
            if !inbox.take(event) { starting.withLock { $0 }?.stop() }
        }) else { return nil }
        starting.withLock { $0 = transport }
        if inbox.overflowed { transport.stop() }
        let limit = Task {
            guard (try? await Task.sleep(for: .seconds(5), clock: .suspending)) != nil else { return }
            transport.stop()
        }
        defer { limit.cancel() }
        var found: String?
        for await event in inbox.events {
            switch event {
            case .line(let line) where found == nil: found = Self.version(in: String(decoding: line, as: UTF8.self))
            case .launchFailed, .outputFailed: found = nil
            default: break
            }
            inbox.handled(event)
        }
        // None of the versions that were proven says that much.
        guard !inbox.overflowed else { return nil }
        if let found { versions.withLock { $0[program] = found } }
        return found
    }

    /// The first three numbers, as in `codex-cli 0.180.0` and `2.1.358 (Claude Code)`.
    static func version(in line: String) -> String? {
        line.firstMatch(of: /(?:^|[ v])([0-9]+\.[0-9]+\.[0-9]+)(?:$|[ ])/).map { String($0.1) }
    }
}
