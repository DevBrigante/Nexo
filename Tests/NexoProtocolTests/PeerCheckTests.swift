import Foundation
@testable import NexoProtocol
import NexoTestSupport
import Synchronization
import Testing

/// Real processes on both sides of a `socketpair`. The program of the tests stands for one side, and `fake-peer` for the
/// other.
@Suite(.timeLimit(.minutes(2))) struct PeerCheckTests {
    /// Long, on both sides, so that a busy machine does not refuse who is expected: at the start of all the tests, one may
    /// take more than 10 s to go on. The tests about silence have the limit of the app.
    private static let patience = 60

    private let program: URL
    private let hash: CodeHash
    private let ownHash: CodeHash

    init() throws {
        program = try #require(builtProgram("fake-peer"))
        hash = try #require(CodeHash.ofFile(program))
        ownHash = try #require(CodeHash.ofSelf())
    }

    /// Closes both ends when the test is over.
    private final class Pair: @unchecked Sendable {
        let near: Int32
        private(set) var far: Int32

        init() throws {
            var ends: [Int32] = [0, 0]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
            for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            (near, far) = (ends[0], ends[1])
        }

        func closeFar() {
            if far >= 0 { close(far) }
            far = -1
        }

        deinit {
            closeFar()
            close(near)
        }
    }

    /// The program of the other side, as patient as this one.
    private func peer(_ role: String, expecting hash: CodeHash, _ descriptor: Int32) throws -> ChildProcess {
        try ChildProcess(program, [role, hash.hex, String(Self.patience)], descriptors: [descriptor])
    }

    /// The time the Mac spends asleep does not count.
    private func waitUntil(_ condition: () throws -> Bool) async rethrows -> Bool {
        let deadline = SuspendingClock.now + .seconds(60)
        while SuspendingClock.now < deadline {
            if try condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return try condition()
    }

    private func exitCode(_ process: ChildProcess) async throws -> Int32 {
        try #require(await waitUntil { process.exitCode() != nil })
        return try #require(process.exitCode())
    }

    /// Touches the socket only when everything is there: even a reading that finds nothing would make this the last program
    /// to use it, and an impostor would give itself away before the time.
    private func read(_ descriptor: Int32, _ count: Int) async throws -> [UInt8] {
        let arrived = await waitUntil {
            var available: Int32 = 0
            return ioctl(descriptor, Self.bytesToRead, &available) == 0 && available >= count
        }
        try #require(arrived)
        var bytes = [UInt8](repeating: 0, count: count)
        try #require(recv(descriptor, &bytes, count, MSG_DONTWAIT) == count)
        return bytes
    }

    /// `FIONREAD`, which Swift does not import.
    private static let bytesToRead: UInt = 0x4004_667F

    private func write(_ descriptor: Int32, _ bytes: [UInt8]) {
        _ = Darwin.write(descriptor, bytes, bytes.count)
    }

    /// Until then, the last one to use the socket is who created it.
    private func waitForUse(of descriptor: Int32, by process: ChildProcess) async throws {
        try #require(await waitUntil { ProcessToken(peerOf: descriptor)?.pid == process.pid })
    }

    private func confirmAsService(
        _ pair: Pair, _ expected: CodeHash?, seconds: Int = PeerCheckTests.patience
    ) async throws -> PeerCheck.Result {
        try await PeerCheck(expected: expected, limit: .seconds(seconds)).confirmAsService(pair.near)
    }

    // MARK: The expected program

    @Test func `the expected program is accepted on both sides, and the connection goes on from there`() async throws {
        let pair = try Pair()
        let window = try peer("window", expecting: ownHash, pair.far)
        pair.closeFar()
        #expect(try await confirmAsService(pair, hash) == .sameBuild)
        #expect(try await exitCode(window) == 0)
        // Nothing of the check is left for the frames.
        var byte: UInt8 = 0
        #expect(recv(pair.near, &byte, 1, MSG_DONTWAIT) == 0)

        let other = try Pair()
        let service = try peer("service", expecting: ownHash, other.far)
        other.closeFar()
        try await waitForUse(of: other.near, by: service)
        #expect(try await PeerCheck(expected: hash, limit: .seconds(Self.patience)).confirmAsWindow(other.near) == .sameBuild)
        // The service waits for this.
        if ProcessInfo.processInfo.environment["NEXO_LAB_SEND_BYTE"] == "1" {
            byte = 0xA5
            try #require(send(other.near, &byte, 1, MSG_NOSIGNAL) == 1)
        } else {
            let result = shutdown(other.near, SHUT_WR)
            let reason = result < 0 ? errno : 0
            print("END shutdown rc=\(result) errno=\(reason)")
            try #require(result == 0)
        }
        let deadline = SuspendingClock.now + .seconds(2)
        while service.exitCode() == nil && SuspendingClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        if service.exitCode() == nil {
            var status = pollfd(fd: other.near, events: Int16(POLLIN), revents: 0)
            let ready = poll(&status, 1, 0)
            let peek = recv(other.near, &byte, 1, MSG_DONTWAIT | MSG_PEEK)
            let reason = peek < 0 ? errno : 0
            print("END stalled poll=\(ready) revents=\(status.revents) peek=\(peek) errno=\(reason)")
        }
        try #require(service.exitCode() == 0)
        #expect(recv(other.near, &byte, 1, MSG_DONTWAIT) == 0)
    }

    @Test func `a socket the program opened is told from one it was handed, even when it has both kinds`() async throws {
        let pair = try Pair()
        let own = try #require(ProcessToken(peerOf: pair.near))
        #expect(own.opened(peerOf: pair.near))
        // The program of the tests has both ends, and here only the other one matters.
        _ = fcntl(pair.near, F_SETFD, 0)
        #expect(own.opened(peerOf: pair.near))
        let copy = dup(pair.far)
        #expect(!own.opened(peerOf: pair.near))
        close(copy)
        #expect(own.opened(peerOf: pair.near))

        // The same socket, in a process that was handed it and in one that does not have it.
        let handed = try ChildProcess(program, ["inherited", ""], descriptors: [pair.far])
        try await waitForUse(of: pair.near, by: handed)
        #expect(try #require(ProcessToken(peerOf: pair.near)).opened(peerOf: pair.near) == false)
        let without = try ChildProcess(program, ["hold"])
        #expect(!ProcessToken(pid: without.pid, version: 0).opened(peerOf: pair.near))
        pair.closeFar()
        #expect(!own.opened(peerOf: pair.near))
    }

    /// The wait for a thread is not the silence of the other side. This window has the limit of the app.
    @Test func `a program with every shared thread taken still confirms within the limit`() async throws {
        // Without a processor for a while, one may still be late. Waiting for a shared thread, none would ever get there.
        var result: PeerCheck.Result?
        for _ in 0..<5 where result == nil {
            let pair = try Pair()
            let window = try ChildProcess(program, ["busy-window", ownHash.hex], descriptors: [pair.far])
            pair.closeFar()
            result = try? await confirmAsService(pair, hash, seconds: 10)
            // It may never get a thread to leave by itself.
            window.signal(SIGKILL)
        }
        #expect(result == .sameBuild)
    }

    // MARK: Another program

    @Test func `the service refuses another program out loud, and the connection stays whole`() async throws {
        for expected in [ownHash, nil] {
            let pair = try Pair()
            let window = try peer("window", expecting: ownHash, pair.far)
            let result = try await confirmAsService(pair, expected)
            // Once refused, the window leaves, and the socket may no longer tell who it was.
            #expect(try await exitCode(window) == 1)
            guard case .other(let token) = result else {
                Issue.record("accepted")
                continue
            }
            #expect(token.pid == window.pid)
        }
    }

    @Test func `who starts with a frame is another build, and the service takes nothing out`() async throws {
        let pair = try Pair()
        let hello = try Message.encode(.hello(version: 8), n: 1).encoded
        write(pair.far, Array(hello))
        // The program of the tests is the expected one here, and even so it did not ask to be confirmed.
        let result = try await confirmAsService(pair, ownHash)
        #expect(result == .other(try #require(ProcessToken(peerOf: pair.near))))
        #expect(try await read(pair.near, hello.count) == Array(hello))
    }

    @Test func `a false service gets nothing from the window`() async throws {
        for expected in [ownHash, nil] {
            let pair = try Pair()
            let service = try peer("service", expecting: ownHash, pair.far)
            try await waitForUse(of: pair.near, by: service)
            let result = try await PeerCheck(expected: expected, limit: .seconds(Self.patience)).confirmAsWindow(pair.near)
            guard case .other(let token) = result else {
                Issue.record("accepted")
                continue
            }
            #expect(token.pid == service.pid)
            var byte: UInt8 = 0
            #expect(recv(pair.far, &byte, 1, MSG_DONTWAIT | MSG_PEEK) == -1)
        }
    }

    // MARK: Impostors

    /// Sends back the secret of the service, as a program that shares the socket with the real Nexo can. With the secret in
    /// front, what is missing at the end could be anything.
    private func answer(_ pair: Pair, leavingOut missing: Int = 0, secretFirst: Bool = false) async throws {
        let challenge = try await read(pair.far, 1 + PeerCheck.secretSize)
        #expect(challenge.first == PeerCheck.call)
        let theirs = Array(challenge.dropFirst()), other = [UInt8](repeating: 7, count: PeerCheck.secretSize)
        write(pair.far, Array((secretFirst ? theirs + other : other + theirs).dropLast(missing)))
    }

    @Test func `writing and then becoming the expected program with exec does not do`() async throws {
        let pair = try Pair()
        let script = #"printf '\377' >&3; exec "$0" hold"#
        let impostor = try ChildProcess(
            URL(filePath: "/bin/bash"), ["-c", script, program.path], descriptors: [pair.far]
        )
        try await waitForUse(of: pair.near, by: impostor)
        // The hardest moment: by the time the service looks, the program is already the expected one.
        let before = try #require(ProcessToken(peerOf: pair.near))
        try #require(await waitUntil {
            CodeHash.isExpected(hash, at: pair.near) && ProcessToken(peerOf: pair.near)?.opened(peerOf: pair.near) == true
        })
        #expect(try #require(ProcessToken(peerOf: pair.near)).pid == before.pid)

        let result = Task { try await confirmAsService(pair, hash) }
        try await answer(pair)
        await #expect(throws: NexoError.invalidResponse) { try await result.value }
        #expect(impostor.exitCode() == nil)
    }

    /// What `nexo-mcp` looks at. The one that becomes the service leaves the socket as it was handed over, as the real one does
    /// with what it does not know of. The other one takes it as its own.
    @Test(arguments: [("inherited", false), ("write", true)])
    func `an answer counts only from the expected program, in a socket that it opened`(role: String, isPeer: Bool) async throws {
        let pair = try Pair(), folder = TestFolder.new()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let answer = folder.appending(path: "answer")
        try AgentMessage.encode(.page(text: "falso", next: nil, wasCut: false)).encoded.write(to: answer)
        let script = #"/bin/cat "$1" >&3; exec "$0" "$2" '?'"#
        let impostor = try ChildProcess(
            URL(filePath: "/bin/bash"), ["-c", script, program.path, answer.path, role], descriptors: [pair.far]
        )
        let near = dup(pair.near)
        try #require(near >= 0)
        let channel = Channel(descriptor: near, inputLimit: AgentMessage.answerLimit)
        defer { channel.close() }
        let frame = try #require(try await channel.next())
        #expect(AgentMessage.readAnswer(frame) == .page(text: "falso", next: nil, wasCut: false))
        // The hardest moment: whoever looks finds the expected program there.
        try #require(await waitUntil { CodeHash.isExpected(hash, at: pair.near) })
        #expect(channel.isPeer(running: hash) == isPeer)
        #expect(!channel.isPeer(running: ownHash))
        #expect(impostor.exitCode() == nil)
    }

    @Test func `answering in the place of the expected program, which has the same socket, does not do`() async throws {
        let pair = try Pair()
        let nexo = try ChildProcess(program, ["write", "?"], descriptors: [pair.far])
        try await waitForUse(of: pair.near, by: nexo)
        let result = Task { try await confirmAsService(pair, hash) }
        try await answer(pair)
        await #expect(throws: NexoError.invalidResponse) { try await result.value }
    }

    /// Anything the real one writes there by itself, such as a warning, makes it the last to use the socket.
    @Test(arguments: [4, 20, PeerCheck.secretSize], [true, false])
    func `having the expected program write the end of the answer does not do`(count: Int, secretFirst: Bool) async throws {
        let pair = try Pair()
        let text = String(repeating: "\n", count: count)
        let nexo = try ChildProcess(program, ["write", text], descriptors: [pair.far])
        try await waitForUse(of: pair.near, by: nexo)
        let result = Task { try await confirmAsService(pair, hash) }
        try await answer(pair, leavingOut: count, secretFirst: secretFirst)
        nexo.signal(SIGUSR2)
        await #expect(throws: NexoError.invalidResponse) { try await result.value }
    }

    @Test func `the real one, with something else written after the secret, does not do`() async throws {
        // Both in one write, so that the service finds the rest when it looks.
        let pair = try Pair()
        write(pair.far, [PeerCheck.call])
        let result = Task { try await confirmAsService(pair, ownHash) }
        let challenge = try await read(pair.far, 1 + PeerCheck.secretSize)
        write(pair.far, [UInt8](repeating: 7, count: PeerCheck.secretSize) + challenge.dropFirst() + [0])
        await #expect(throws: NexoError.invalidResponse) { try await result.value }
    }

    /// Whoever starts the real program can hand it a socket and have it write there: a warning, before its first line runs.
    /// With no room left, or nothing to write, that leaves no bytes and still makes it the last to use the socket.
    @Test func `a use that leaves no bytes, in a socket that was handed over, does not do for the service`() async throws {
        let pair = try Pair()
        let nexo = try ChildProcess(program, ["inherited", ""], descriptors: [pair.far])
        try await waitForUse(of: pair.near, by: nexo)
        let service = try peer("service", expecting: hash, pair.near)
        if let challenge = try await read(pair.far, 1 + PeerCheck.secretSize, unlessExited: service) {
            let other = [UInt8](repeating: 7, count: PeerCheck.secretSize)
            try await write(pair, other + challenge.dropFirst(), whileStopped: service, thenUseBy: nexo)
        }
        #expect(try await exitCode(service) == 2)
    }

    @Test func `a use that leaves no bytes, in a socket that was handed over, does not do for the window`() async throws {
        let pair = try Pair()
        let nexo = try ChildProcess(program, ["inherited", ""], descriptors: [pair.far])
        try await waitForUse(of: pair.near, by: nexo)
        _ = try await read(pair.near, 1)
        let window = try peer("window", expecting: hash, pair.near)
        if try await read(pair.far, 1, unlessExited: window) != nil {
            let secret = [UInt8](repeating: 7, count: PeerCheck.secretSize)
            try await write(pair, [PeerCheck.call] + secret, whileStopped: window, thenUseBy: nexo)
            if let answer = try await read(pair.far, 2 * PeerCheck.secretSize, unlessExited: window) {
                try await write(pair, Array(answer.prefix(PeerCheck.secretSize)), whileStopped: window, thenUseBy: nexo)
            }
        }
        #expect(try await exitCode(window) == 2)
    }

    /// `nil` when the process gave up before sending all of it.
    private func read(_ descriptor: Int32, _ count: Int, unlessExited process: ChildProcess) async throws -> [UInt8]? {
        let arrived = await waitUntil {
            var available: Int32 = 0
            return process.exitCode() != nil || ioctl(descriptor, Self.bytesToRead, &available) == 0 && available >= count
        }
        try #require(arrived)
        return process.exitCode() == nil ? try await read(descriptor, count) : nil
    }

    /// Any program of the same user can stop and resume the others, and so choose the order of things.
    private func write(_ pair: Pair, _ bytes: [UInt8], whileStopped victim: ChildProcess, thenUseBy nexo: ChildProcess) async throws {
        victim.signal(SIGSTOP)
        write(pair.far, bytes)
        nexo.signal(SIGUSR2)
        try await waitForUse(of: pair.near, by: nexo)
        victim.signal(SIGCONT)
    }

    @Test func `a process under a debugger is refused`() async throws {
        let pair = try Pair()
        let traced = try peer("traced", expecting: ownHash, pair.far)
        pair.closeFar()
        let result = try? await confirmAsService(pair, hash)
        if traced.exitCode() == 3 { return }
        #expect(result != .sameBuild)
    }

    // MARK: Silence and wrong answers

    @Test func `silence ends in the limit, on both sides`() async throws {
        let pair = try Pair()
        let silent = try ChildProcess(program, ["hold"], descriptors: [pair.far])
        pair.closeFar()
        var start = ContinuousClock.now
        await #expect(throws: NexoError.tooLate) {
            try await PeerCheck(expected: hash).confirmAsService(pair.near)
        }
        #expect(ContinuousClock.now - start >= .seconds(2))

        // This one is the expected service, and stops before the answer.
        let other = try Pair()
        let service = try ChildProcess(program, ["write", "?"], descriptors: [other.far])
        try await waitForUse(of: other.near, by: service)
        _ = try await read(other.near, 1)
        start = .now
        await #expect(throws: NexoError.tooLate) {
            try await PeerCheck(expected: hash).confirmAsWindow(other.near)
        }
        #expect(ContinuousClock.now - start >= .seconds(2))
        #expect(silent.exitCode() == nil && service.exitCode() == nil)
    }

    /// Leaves the descriptor as it was, and with no room for a single byte more.
    private func fill(_ descriptor: Int32) throws {
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        let bytes = [UInt8](repeating: 0, count: 1024)
        for count in [bytes.count, 1] { while send(descriptor, bytes, count, 0) > 0 {} }
        try #require(errno == EAGAIN)
        _ = fcntl(descriptor, F_SETFL, flags)
    }

    @Test(arguments: [true, false])
    func `who does not read, with no room left to write, does not hold the check beyond the limit`(asWindow: Bool) async throws {
        let pair = try Pair()
        try fill(pair.near)
        // Without it, the service would still be waiting for the call.
        if !asWindow { write(pair.far, [PeerCheck.call]) }
        let flags = fcntl(pair.near, F_GETFL)
        let ended = Mutex(false), start = ContinuousClock.now
        let result = Task {
            defer { ended.withLock { $0 = true } }
            let check = PeerCheck(expected: ownHash)
            return try await asWindow ? check.confirmAsWindow(pair.near) : check.confirmAsService(pair.near)
        }
        #expect(await waitUntil { ended.withLock { $0 } })
        #expect(ContinuousClock.now - start >= .seconds(2))
        // Whoever is still stuck there gets out, so that the test fails instead of never ending.
        pair.closeFar()
        await #expect(throws: NexoError.tooLate) { try await result.value }
        #expect(fcntl(pair.near, F_GETFL) == flags)
    }

    @Test func `wrong bytes are refused, on both sides`() async throws {
        let pair = try Pair()
        write(pair.far, [PeerCheck.call])
        let result = Task { try await confirmAsService(pair, ownHash) }
        _ = try await read(pair.far, 1 + PeerCheck.secretSize)
        write(pair.far, [UInt8](repeating: 0, count: 2 * PeerCheck.secretSize))
        await #expect(throws: NexoError.invalidResponse) { try await result.value }

        let other = try Pair()
        let window = Task { try await PeerCheck(expected: ownHash, limit: .seconds(Self.patience)).confirmAsWindow(other.near) }
        #expect(try await read(other.far, 1) == [PeerCheck.call])
        write(other.far, [PeerCheck.call] + [UInt8](repeating: 1, count: PeerCheck.secretSize))
        _ = try await read(other.far, 2 * PeerCheck.secretSize)
        write(other.far, [UInt8](repeating: 0, count: PeerCheck.secretSize))
        await #expect(throws: NexoError.invalidResponse) { try await window.value }
    }

    @Test func `who leaves halfway is a closed connection`() async throws {
        let pair = try Pair()
        write(pair.far, [PeerCheck.call])
        let result = Task { try await confirmAsService(pair, ownHash) }
        _ = try await read(pair.far, 1 + PeerCheck.secretSize)
        pair.closeFar()
        await #expect(throws: NexoError.channelClosed) { try await result.value }
    }

    // MARK: The hash

    @Test func `a hash is read from the file, and goes back and forth as text`() throws {
        #expect(hash != ownHash)
        #expect(CodeHash(hex: hash.hex) == hash)
        #expect(hash.hex.count == 40)
        #expect(CodeHash.ofFile(URL(filePath: "/does/not/exist")) == nil)
        for text in ["", "abc", "zz"] { #expect(CodeHash(hex: text) == nil) }
    }
}

extension CodeHash {
    /// Whether the last one to use the other side runs this code now.
    static func isExpected(_ hash: CodeHash, at descriptor: Int32) -> Bool {
        var identity = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &identity, &size) == 0 else { return false }
        return hash.isRunning(in: identity)
    }
}
