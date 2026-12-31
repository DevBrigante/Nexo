import CNexoPosix
import Foundation
import Security

/// Which build an executable is: the hash macOS computes of its signed code. A local signature is enough, and any change in
/// the program changes it.
public struct CodeHash: Equatable, Sendable {
    private let bytes: Data

    public init?(hex: String) {
        let digits = Array(hex.utf8)
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[i...(i + 1)], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.bytes = bytes
    }

    private init?(_ code: SecStaticCode) {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(), &information) == errSecSuccess,
              let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty
        else { return nil }
        bytes = hash
    }

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }

    public static func ofFile(_ url: URL) -> CodeHash? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess else { return nil }
        return code.flatMap(CodeHash.init)
    }

    public static func ofSelf() -> CodeHash? {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess else { return nil }
        return code.flatMap(of)
    }

    private static func of(_ running: SecCode) -> CodeHash? {
        var code: SecStaticCode?
        guard SecCodeCopyStaticCode(running, SecCSFlags(), &code) == errSecSuccess else { return nil }
        return code.flatMap(CodeHash.init)
    }

    /// Whether macOS confirms that the process runs this code, intact and without a debugger. Any doubt is a no.
    public func isRunning(in identity: audit_token_t) -> Bool {
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: identity) { Data($0) }] as CFDictionary
        var found: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &found) == errSecSuccess, let code = found,
              // The cheap comparison first: checking a large program of someone else takes a while.
              Self.of(code) == self
        else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
        else { return false }
        return !Self.isDebugged(code) && nexo_is_traced(ProcessToken(identity).pid) == 0
    }

    /// Also when it was, and the debugger has left.
    private static func isDebugged(_ code: SecCode) -> Bool {
        var information: CFDictionary?
        // The function takes both kinds of code. Only the running one has a status.
        let flags = SecCSFlags(rawValue: kSecCSDynamicInformation)
        guard SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self), flags, &information) == errSecSuccess,
              let status = (information as? [String: Any])?[kSecCodeInfoStatus as String] as? UInt32
        else { return true }
        return SecCodeStatus(rawValue: status).contains(.debugged)
    }
}

/// A process and the program in it: `exec` keeps the number and changes the version.
public struct ProcessToken: Equatable, Sendable {
    public var pid: pid_t
    public var version: UInt32

    public init(pid: pid_t, version: UInt32) {
        self.pid = pid
        self.version = version
    }

    public init(_ identity: audit_token_t) {
        // The order of the fields of the kernel, the same `audit_token_to_pid` reads.
        self.init(pid: pid_t(bitPattern: identity.val.5), version: identity.val.7)
    }

    /// Whether this process opened the other side of the socket, and did not get it from whoever started it.
    func opened(peerOf descriptor: Int32) -> Bool { nexo_peer_opened_socket(descriptor, pid) == 1 }

    /// Who used the other side of the socket last.
    public init?(peerOf descriptor: Int32) {
        var identity = audit_token_t()
        guard nexo_peer_token(descriptor, &identity) == 0 else { return nil }
        self.init(identity)
    }
}

/// How window and service make sure, before anything else, that the other one is of the same build.
///
/// macOS tells who used the other side of the socket last. That alone does not do: a program could connect, write, and then
/// become the real Nexo with `exec`, or share the socket with it. So the secret of each side goes out only when the other
/// is already the expected program, and who sends it back has to be the same process, still with the same program in it.
///
/// The answer ends with the secret, and nothing may come after it. Otherwise a program could write the secret itself and
/// have the real Nexo, sharing the socket, write anything later and pass for the author.
///
/// Not every use leaves something behind: a write with no room for it, or a reading, also counts as the last. And the
/// libraries of the system write to the standard error before the first line of the program, when the environment asks. So
/// each side also has to have opened its own end of the socket. Nexo hands it to nobody, and then nobody else has it.
public struct PeerCheck: Sendable {
    public enum Result: Equatable, Sendable {
        case sameBuild
        case other(ProcessToken)
    }

    // Neither starts a frame, which always starts with zero, nor appears in UTF-8 text.
    static let call: UInt8 = 0xFF
    static let refusal: UInt8 = 0xFE
    static let secretSize = 32

    /// For the first thing a program does. Whoever starts it could share a socket with it as its input or output, and have it
    /// be the last to use that socket. False when the system refuses.
    public static func dropStandardSockets() -> Bool { nexo_drop_standard_sockets() == 0 }

    private let expected: CodeHash?
    private let limit: Duration

    /// Without `expected`, nobody is of the same build.
    public init(expected: CodeHash?, limit: Duration = .seconds(2)) {
        self.expected = expected
        self.limit = limit
    }

    /// Sends nothing to a service that is not the expected one. The connection goes on with whoever is `other`. When this
    /// throws, it is of no more use. The caller still owns the descriptor.
    public func confirmAsWindow(_ descriptor: Int32) async throws -> Result {
        try await run(descriptor, asWindow)
    }

    /// The connection of who is `other` goes on from the first frame.
    public func confirmAsService(_ descriptor: Int32) async throws -> Result {
        try await run(descriptor, asService)
    }

    /// It waits for the other side, so it never holds a thread that others share. Nor does it wait for one: with the
    /// processors busy, the system may take many seconds to give it, and the limit is about the other side.
    private func run(_ descriptor: Int32, _ confirm: @escaping @Sendable (Exchange) throws -> Result) async throws -> Result {
        // The other side looks for this, and no program started from now on gets the socket.
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let exchange = Exchange(descriptor: descriptor, deadline: .now + limit)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "nexo.peer-check").async {
                continuation.resume(with: Swift.Result { try exchange.withoutBlocking { try confirm(exchange) } })
            }
        }
    }

    private func asWindow(_ exchange: Exchange) throws -> Result {
        let identity = try exchange.peer(), service = ProcessToken(identity)
        guard let expected, expected.isRunning(in: identity) else { return .other(service) }
        try exchange.send([Self.call])
        switch try exchange.receive(1) {
        case [Self.call]: break
        // The service is the same and the window is not: a change in the looks alone does that.
        case [Self.refusal]: return .other(service)
        default: throw NexoError.invalidResponse
        }
        let theirs = try exchange.receive(Self.secretSize), mine = Self.secret()
        // Not before it answers: until the service takes the connection, no process has the other side.
        guard ProcessToken(try exchange.peer()) == service, service.opened(peerOf: exchange.descriptor)
        else { throw NexoError.invalidResponse }
        try exchange.send(mine + theirs)
        guard try exchange.receive(Self.secretSize) == mine, ProcessToken(try exchange.peer()) == service
        else { throw NexoError.invalidResponse }
        return .sameBuild
    }

    private func asService(_ exchange: Exchange) throws -> Result {
        let first = try exchange.peek()
        let identity = try exchange.peer(), window = ProcessToken(identity)
        // A Nexo from before this check, or anyone who does not know it, starts with a frame.
        guard first == Self.call else { return .other(window) }
        _ = try exchange.receive(1)
        guard let expected, expected.isRunning(in: identity) else {
            try exchange.send([Self.refusal])
            return .other(window)
        }
        guard window.opened(peerOf: exchange.descriptor) else { throw NexoError.invalidResponse }
        let mine = Self.secret()
        try exchange.send([Self.call] + mine)
        let answer = try exchange.receive(2 * Self.secretSize)
        // In this order: whoever wrote after the answer left it behind.
        guard Array(answer.suffix(Self.secretSize)) == mine, ProcessToken(try exchange.peer()) == window,
              try !exchange.hasMore()
        else { throw NexoError.invalidResponse }
        try exchange.send(Array(answer.prefix(Self.secretSize)))
        return .sameBuild
    }

    private static func secret() -> [UInt8] {
        (0..<secretSize).map { _ in UInt8.random(in: .min ... .max) }
    }

    /// Both sides of the socket, until the deadline. Nothing beyond what was asked is taken out of it.
    private struct Exchange: Sendable {
        let descriptor: Int32
        let deadline: ContinuousClock.Instant

        /// `send` ignores `MSG_DONTWAIT` in these sockets: without room, only this keeps it within the deadline. The
        /// descriptor then goes back to how it was.
        func withoutBlocking<T>(_ work: () throws -> T) throws -> T {
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw NexoError.channelClosed }
            defer { _ = fcntl(descriptor, F_SETFL, flags) }
            return try work()
        }

        func peer() throws -> audit_token_t {
            var identity = audit_token_t()
            guard nexo_peer_token(descriptor, &identity) == 0 else { throw NexoError.channelClosed }
            return identity
        }

        func peek() throws -> UInt8 {
            var byte: UInt8 = 0
            _ = try transfer(for: POLLIN) { recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) }
            return byte
        }

        func hasMore() throws -> Bool {
            var byte: UInt8 = 0
            let count = recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if count < 0, errno == EAGAIN { return false }
            guard count > 0 else { throw NexoError.channelClosed }
            return true
        }

        func receive(_ count: Int) throws -> [UInt8] {
            var bytes: [UInt8] = []
            while bytes.count < count {
                var part = [UInt8](repeating: 0, count: count - bytes.count)
                let read = try transfer(for: POLLIN) { recv(descriptor, &part, part.count, MSG_DONTWAIT) }
                bytes += part.prefix(read)
            }
            return bytes
        }

        func send(_ bytes: [UInt8]) throws {
            var rest = bytes[...]
            while !rest.isEmpty {
                rest = rest.dropFirst(try transfer(for: POLLOUT) {
                    rest.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                })
            }
        }

        private func transfer(for event: Int32, _ operation: () -> Int) throws -> Int {
            while true {
                let count = operation()
                if count > 0 { return count }
                guard count < 0, errno == EAGAIN || errno == EINTR else { throw NexoError.channelClosed }
                let left = ContinuousClock.now.duration(to: deadline) / .milliseconds(1)
                guard left > 0 else { throw NexoError.tooLate }
                var wait = pollfd(fd: descriptor, events: Int16(event), revents: 0)
                _ = poll(&wait, 1, Int32(left.rounded(.up)))
            }
        }
    }
}
