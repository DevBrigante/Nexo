import NexoProtocol

/// The only connection to the service, shared by all the projects, and what it says about their terminals.
@MainActor
final class ServiceConnection {
    private enum State {
        case disconnected
        case connected(NexoClient)
        /// Nothing is tried again until the person asks.
        case failed
    }

    /// Returns a channel to the service, starting it if needed. Cancelled when the timeout expires.
    private let openChannel: @Sendable () async throws -> Channel
    var timeout: Duration
    private let theme: () -> Theme
    private var state = State.disconnected
    private var attempt: Task<NexoClient?, Never>?
    /// Each connection has a number: whatever still arrives from an old one is ignored.
    private var generation = 0
    /// What changed between the list of terminals leaving the service and this connection being ready.
    private var earlyEvents: [Event] = []

    /// Every live terminal, of every project, in the order they were opened.
    private(set) var terminals: [TerminalState] = []

    /// `terminals` is ready, and `connect` has not returned yet.
    var onConnect: (() -> Void)?
    /// Whenever `terminals` changes (open, exit, foreground program change, disconnect).
    var onTerminalsChange: (() -> Void)?
    /// `terminals` already counts on it. After `.disconnected` there is no client and no terminal.
    var onNotice: ((ServiceNotice) -> Void)?
    /// With `.noService` or `.otherVersion`.
    var onFailure: ((CanvasNotice) -> Void)?

    init(openChannel: @escaping @Sendable () async throws -> Channel, timeout: Duration, theme: @escaping () -> Theme) {
        self.openChannel = openChannel
        self.timeout = timeout
        self.theme = theme
    }

    var client: NexoClient? {
        if case .connected(let client) = state { client } else { nil }
    }

    /// The client in use, or a new one. `nil` when it failed, now or before.
    func connect() async -> NexoClient? {
        switch state {
        case .connected(let client): return client
        case .failed: return nil
        case .disconnected: break
        }
        if let attempt { return await attempt.value }
        let newAttempt = Task { await tryConnecting() }
        attempt = newAttempt
        defer { attempt = nil }
        return await newAttempt.value
    }

    /// The person asked for another try.
    func retry() async {
        if case .failed = state { state = .disconnected }
        _ = await connect()
    }

    /// The terminals stay in the service.
    func close() {
        generation += 1
        client?.close()
        state = .disconnected
        terminals = []
        onTerminalsChange?()
    }

    /// The service is gone, and the terminals with it. Does nothing the second time.
    func lost() {
        guard client != nil else { return }
        state = .disconnected
        terminals = []
        onTerminalsChange?()
        onNotice?(.disconnected)
    }

    /// Fetches the current list of terminals from the service, if connected.
    func refreshTerminals() async {
        guard let client, let alive = try? await client.request(.list, as: [TerminalState].self),
              self.client === client
        else { return }
        terminals = alive
        onTerminalsChange?()
    }

    /// Goes out in the same turn as the change: a key typed next may make a program ask for the colors, and the
    /// service has to know the new ones by then.
    func sendTheme() {
        client?.post(.appearance(TerminalPalette.of(theme())))
    }

    /// A terminal that was just opened. Returns what is known of it now, which may be newer than the answer.
    func add(_ state: TerminalState) -> TerminalState {
        if let known = terminals.first(where: { $0.id == state.id }) { return known }
        terminals.append(state)
        onTerminalsChange?()
        return state
    }

    /// The service says it does not have this one.
    func forget(_ id: TerminalID) {
        terminals.removeAll { $0.id == id }
        onTerminalsChange?()
    }

    private func tryConnecting() async -> NexoClient? {
        generation += 1
        earlyEvents = []
        let generation = generation
        let openChannel = openChannel
        let receive: @Sendable (ServiceNotice) async -> Void = { [weak self] notice in await self?.receive(notice, generation) }
        let theme = theme()

        let found = await Self.withTimeout(timeout) {
            while true {
                let client = NexoClient(channel: try await openChannel(), receive: receive)
                do {
                    let alive = try await withTaskCancellationHandler {
                        try await Self.handshake(client, theme)
                    } onCancel: {
                        client.close()
                    }
                    return (client, alive)
                } catch NexoError.channelClosed {
                    // The service was exiting for lack of use. The next one will answer.
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }

        guard generation == self.generation else {
            found?.0.close()
            return nil
        }
        guard let (client, alive) = found else { return fail(.noService) }
        guard let alive else {
            client.close()
            return fail(.otherVersion)
        }
        state = .connected(client)
        terminals = alive
        for event in earlyEvents {
            // Of a terminal that is not in the list, it came from a service that closed before answering.
            if case .changed(let state) = event, !alive.contains(where: { $0.id == state.id }) { continue }
            update(event)
        }
        earlyEvents = []
        if theme != self.theme() { sendTheme() }
        onTerminalsChange?()
        onConnect?()
        return client
    }

    private func fail(_ reason: CanvasNotice) -> NexoClient? {
        state = .failed
        onFailure?(reason)
        return nil
    }

    /// The live terminals, or `nil` when the service is of another version. In that case nothing else is asked of it.
    private static func handshake(_ client: NexoClient, _ theme: Theme) async throws -> [TerminalState]? {
        guard try await client.hello().version == protocolVersion else { return nil }
        _ = try await client.request(.appearance(TerminalPalette.of(theme)), as: Done.self)
        return try await client.request(.list, as: [TerminalState].self)
    }

    private static func withTimeout<R: Sendable>(
        _ timeout: Duration, _ work: @escaping @Sendable () async throws -> R
    ) async -> R? {
        await withTaskGroup(of: R?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func receive(_ notice: ServiceNotice, _ sourceGeneration: Int) {
        guard sourceGeneration == generation else { return }
        guard client != nil else {
            if case .event(let event) = notice { earlyEvents.append(event) }
            return
        }
        switch notice {
        case .disconnected: return lost()
        case .event(let event): update(event)
        case .snapshot, .output: break
        }
        onNotice?(notice)
    }

    private func update(_ event: Event) {
        switch event {
        case .changed(let state):
            if let i = terminals.firstIndex(where: { $0.id == state.id }) {
                terminals[i] = state
            } else {
                terminals.append(state)
            }
            onTerminalsChange?()
        case .ended(let id): forget(id)
        }
    }
}
