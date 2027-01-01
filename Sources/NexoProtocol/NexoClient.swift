import Foundation

/// What the service sends without being asked, in the order it was sent.
public enum ServiceNotice: Sendable {
    case event(Event)
    /// Replaces everything the window had for that terminal.
    case snapshot(TerminalID, Data)
    case output(TerminalID, Data)
    /// The service stopped or closed the connection. Always the last one.
    case disconnected
}

/// The window side of a connection: matches requests with responses and delivers the notices in order.
public actor NexoClient {
    private let channel: Channel
    private let receive: @Sendable (ServiceNotice) async -> Void
    private var lastNumber = 0
    private struct Waiter {
        let continuation: CheckedContinuation<Data, any Error>
        let onAnswer: (@Sendable (Data) async -> Void)?
    }

    private var waiters: [Int: Waiter] = [:]
    private var disconnected = false
    /// The last list of local files that came, while the service may still have it. It goes by the number of its request.
    var localFiles: (ticket: UUID, number: Int)?
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    /// The channel reads the next frame only after `receive` returns. That is what holds back a service faster than the screen.
    /// So `receive` must not wait for a `request`: the response would never arrive.
    public init(channel: Channel, receive: @escaping @Sendable (ServiceNotice) async -> Void) {
        self.channel = channel
        self.receive = receive
        Task { await self.readLoop() }
    }

    /// `onAnswer` gets the answer when it arrives, before anything the service sent after it is received, and nothing when
    /// the request failed. What comes after `request` returns has no such order: what events also tell belongs here, or it
    /// may take the place of something newer. Like `receive`, it must not wait for a `request`.
    ///
    /// With `isCancellable`, cancelling the task ends the wait, and an answer that comes later is ignored. Only for what
    /// changes nothing: only a local file inspection also stops its work.
    public func request<R: Decodable & Sendable>(
        _ request: Request, as type: R.Type, isCancellable: Bool = false, onAnswer: (@Sendable (R) async -> Void)? = nil
    ) async throws -> R {
        try await numbered(request, as: type, isCancellable: isCancellable, onAnswer: onAnswer).answer
    }

    /// The same, for whoever has to speak of the request later.
    func numbered<R: Decodable & Sendable>(
        _ request: Request, as type: R.Type, isCancellable: Bool = false, onAnswer: (@Sendable (R) async -> Void)? = nil
    ) async throws -> (answer: R, number: Int) {
        guard !disconnected else { throw NexoError.channelClosed }
        lastNumber += 1
        let n = lastNumber
        let frame = try Message.encode(request, n: n)
        // The service would end the connection, and everything else in it.
        guard frame.body.count <= Frame.windowToServiceLimit else { throw NexoError.invalidFrame }
        let readAnswer: (@Sendable (Data) async -> Void)?
        if let onAnswer {
            readAnswer = { body in
                if let answer = try? Message.readResponse(body, as: R.self) { await onAnswer(answer) }
            }
        } else {
            readAnswer = nil
        }
        if isCancellable { try Task.checkCancellation() }
        let body = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[n] = Waiter(continuation: continuation, onAnswer: readAnswer)
                channel.send(frame)
            }
        } onCancel: {
            // It gets its turn only after the waiter is there.
            if isCancellable { Task { await self.stopWaiting(for: n, request) } }
        }
        return (try Message.readResponse(body, as: type), n)
    }

    /// The answer takes the waiter away too, and whoever does it first is the one that goes on with it.
    private func stopWaiting(for n: Int, _ request: Request) {
        guard let waiter = waiters.removeValue(forKey: n) else { return }
        switch request {
        case .countLocalFiles, .inspectLocalFiles: post(.cancelLocalFiles(request: n))
        default: break
        }
        waiter.continuation.resume(throwing: CancellationError())
    }

    /// Who the service is, when it was not confirmed to be of the same build.
    public nonisolated var otherProcess: ProcessToken? { channel.otherProcess }

    /// Program names and folders may come from a service of another version: they arrive without controls, and the names
    /// short. A service takes from a window that says another version only what every version has.
    public func hello(as version: Int = protocolVersion) async throws -> HelloResponse {
        var response = try await request(.hello(version: version), as: HelloResponse.self)
        for i in response.terminals.indices {
            response.terminals[i].program = response.terminals[i].program.map(CleanName.clean)
            response.terminals[i].folder = CleanName.withoutControls(response.terminals[i].folder)
        }
        return response
    }

    /// Whoever asks stops waiting at `deadline`, but the request may stay in the queue of a service that stopped for a
    /// while. So the service gets the deadline too, in its own clock: it may be in another computer. The time its answer took
    /// to come only makes the deadline earlier.
    public func quit(
        confirmed: [TerminalID], chats: [RunningChat.Identity] = [], saving: Bool, before deadline: ContinuousClock.Instant
    ) async throws -> QuitResult {
        let until = try await serviceClock(at: deadline)
        return try await request(.quit(confirmed: confirmed, chats: chats, saving: saving, until: until), as: QuitResult.self)
    }

    /// What the clock of the service will say at `deadline`, or a little before.
    public func serviceClock(at deadline: ContinuousClock.Instant) async throws -> Int {
        let clock = try await request(.clock, as: Int.self)
        return clock + Int((ContinuousClock.now.duration(to: deadline) / .milliseconds(1)).rounded(.down))
    }

    /// What the person said. False when it came too late, and nothing goes out because of it.
    public func answer(_ question: HandoffQuestion, allow: Bool) async throws -> Bool {
        try await isInTime(.answerHandoff(question.id, allow: allow))
    }

    /// What the person allowed between two terminals. With the `id` of a wire that is there, changes it.
    public func connect(_ wire: Wire) async throws -> WireOutcome { try await request(.connectWire(wire), as: WireOutcome.self) }

    public func disconnect(wire id: UUID) async throws -> WireCut { try await request(.disconnectWire(id), as: WireCut.self) }

    /// Of a wire or of a group. False when it had already gone.
    public func cancel(question id: UUID) async throws -> Bool { try await isInTime(.cancelQuestion(id)) }

    /// Lets the agents go on after a pause. False when the wire is gone.
    public func goOn(wire id: UUID) async throws -> Bool { try await isInTime(.continueWire(id)) }

    /// What the person allowed among these terminals.
    public func form(_ group: AgentGroup) async throws -> GroupOutcome { try await request(.formGroup(group), as: GroupOutcome.self) }

    /// Another terminal, or the agent that is now in one that was already there.
    public func join(_ member: GroupMember, group id: UUID) async throws -> GroupOutcome {
        try await request(.joinGroup(id, member), as: GroupOutcome.self)
    }

    public func leave(_ terminal: TerminalID, group id: UUID) async throws -> GroupLeaving {
        try await request(.leaveGroup(id, terminal), as: GroupLeaving.self)
    }

    public func dissolve(group id: UUID) async throws -> WireCut { try await request(.dissolveGroup(id), as: WireCut.self) }

    /// Lets the agents go on after a pause. False when the group is gone.
    public func goOn(group id: UUID) async throws -> Bool { try await isInTime(.continueGroup(id)) }

    /// What was said in a group that ended.
    public func erase(group id: UUID) async throws { _ = try await request(.eraseGroup(id), as: Done.self) }

    /// After `chatAttach`, take the snapshot in `onAnswer`: the updates that follow it may come before this returns.
    public func chat(_ request: ChatRequest, onAnswer: (@Sendable (ChatReply) async -> Void)? = nil) async throws -> ChatReply {
        guard request.isValid else { return .refused(.invalid) }
        // A draft may have more text than a frame takes.
        switch request {
        case .saveDraft, .send:
            guard try Message.encode(.chat(request), n: .max).body.count <= Frame.windowToServiceLimit else { return .refused(.tooLarge) }
        default: break
        }
        return try await self.request(.chat(request), as: ChatReply.self, onAnswer: onAnswer)
    }

    private func isInTime(_ call: Request) async throws -> Bool {
        do {
            _ = try await request(call, as: Done.self)
            return true
        } catch NexoError.tooLate {
            return false
        }
    }

    /// Sends right away, before anything sent after this call. Nobody waits for the response, and it is ignored.
    public nonisolated func post(_ request: Request) {
        // Requests that wait start at 1.
        if let frame = try? Message.encode(request, n: 0) { channel.send(frame) }
    }

    public nonisolated func sendInput(_ id: TerminalID, _ bytes: Data) {
        // Pasted text may exceed the limit of one frame.
        let maximum = Frame.windowToServiceLimit - Frame.idSize
        var rest = bytes[...]
        while !rest.isEmpty {
            channel.send(Frame(kind: .input, terminal: id, bytes: rest.prefix(maximum)))
            rest = rest.dropFirst(maximum)
        }
    }

    public nonisolated func close() {
        channel.close()
    }

    /// Returns when the service, or this side, closes the connection.
    public func waitUntilClosed() async {
        guard !disconnected else { return }
        await withCheckedContinuation { closeWaiters.append($0) }
    }

    private func readLoop() async {
        while let frame = try? await channel.next() {
            if frame.kind == .control {
                await handleControl(frame.body)
            } else if let (id, bytes) = frame.terminal {
                await receive(frame.kind == .snapshot ? .snapshot(id, bytes) : .output(id, bytes))
            }
        }
        channel.close()
        disconnected = true
        for waiter in waiters.values { waiter.continuation.resume(throwing: NexoError.channelClosed) }
        waiters = [:]
        closeWaiters.forEach { $0.resume() }
        closeWaiters = []
        await receive(.disconnected)
    }

    private func handleControl(_ body: Data) async {
        guard let n = try? Message.readNumber(body) else { return }
        if let waiter = waiters.removeValue(forKey: n) {
            await waiter.onAnswer?(body)
            waiter.continuation.resume(returning: body)
        } else if let event = try? Message.readEvent(body) {
            await receive(.event(event))
        }
    }
}

/// Process names come from outside: no control characters and at most 80 characters.
public enum CleanName {
    public static func clean(_ name: String) -> String {
        String(withoutControls(name).prefix(80))
    }

    public static func withoutControls(_ text: String) -> String {
        String(text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        })
    }

    /// All of it, with a sign in the place of each one that is not seen, for when leaving it out would say something else.
    public static func withSigns(_ text: String) -> String {
        var signs = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            // Unicode has a picture for each of the first ones.
            case .control where scalar.value < 0x20: signs.append(Unicode.Scalar(0x2400 + scalar.value) ?? "\u{FFFD}")
            case .control, .format, .lineSeparator, .paragraphSeparator: signs.append("\u{FFFD}")
            default: signs.append(scalar)
            }
        }
        return String(signs)
    }
}
