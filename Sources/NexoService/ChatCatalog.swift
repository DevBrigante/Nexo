import Foundation
import NexoChat

enum ChatReasoningLevel: String, CaseIterable, Codable, Sendable {
    case low, medium, high, extra
}

struct ChatCLIReasoningOffer: Equatable, Sendable {
    let level: ChatReasoningLevel
    let id: String
}

struct ChatCLIModel: Equatable, Sendable {
    let id: String
    let name: String
    let reasoning: [ChatCLIReasoningOffer]
}

struct ChatCLICatalog: Equatable, Sendable {
    /// Nil means this CLI cannot discover the list. An empty list is a successful discovery.
    let models: [ChatCLIModel]?
    let defaultModelID: String?
    let provenPermissionModes: Set<ChatPermissionMode>
}

enum ChatCLICatalogReply: Sendable {
    case catalog(ChatCLICatalog)
    case unavailable(ChatAccountState)
}

/// P3 strips all unrelated fields and bounds native payloads while decoding. This request does not send a prompt.
/// The source resolves the official executable and confirms the account and version for this launch profile.
protocol ChatCatalogSource: Sendable {
    func readCatalog(
        profile: ChatLaunchProfile, version: String, deadline: ContinuousClock.Instant
    ) async -> ChatCLICatalogReply
}

struct ChatModelOffer: Equatable, Sendable {
    let id: String
    let name: String
    let reasoning: [ChatReasoningLevel: String]

    fileprivate init?(_ model: ChatCLIModel) {
        guard ChatSettings.isSafeIdentifier(model.id), ChatSettings.isSafeLabel(model.name),
              model.reasoning.count <= ChatReasoningLevel.allCases.count else { return nil }
        var reasoning: [ChatReasoningLevel: String] = [:]
        var ids: Set<String> = []
        for offer in model.reasoning {
            guard ChatSettings.isSafeIdentifier(offer.id), reasoning[offer.level] == nil,
                  ids.insert(offer.id).inserted else { return nil }
            reasoning[offer.level] = offer.id
        }
        self.id = model.id
        self.name = model.name
        self.reasoning = reasoning
    }
}

struct ChatCatalogSnapshot: Equatable, Sendable {
    let profile: ChatLaunchProfile
    let version: String
    let offers: [ChatModelOffer]?
    let defaultModelID: String?
    let provenPermissionModes: Set<ChatPermissionMode>
    let expiresAt: ContinuousClock.Instant

    fileprivate init?(
        profile: ChatLaunchProfile, version: String, raw: ChatCLICatalog, expiresAt: ContinuousClock.Instant
    ) {
        guard (raw.models?.count ?? 0) <= 256,
              raw.defaultModelID.map(ChatSettings.isSafeIdentifier) ?? true else { return nil }
        var offers: [ChatModelOffer] = []
        var ids: Set<String> = []
        for model in raw.models ?? [] {
            guard let offer = ChatModelOffer(model), ids.insert(offer.id).inserted else { return nil }
            offers.append(offer)
        }
        self.profile = profile
        self.version = version
        self.offers = raw.models == nil ? nil : offers
        defaultModelID = raw.defaultModelID
        provenPermissionModes = raw.provenPermissionModes
        self.expiresAt = expiresAt
    }
}

enum ChatCatalogResult: Equatable, Sendable {
    case fresh(ChatCatalogSnapshot)
    case stale(ChatCatalogSnapshot, reason: ChatAccountState)
    case unavailable(ChatAccountState)
}

actor ChatCatalog {
    private struct Key: Hashable {
        let profile: ChatLaunchProfile
        let version: String
    }

    private struct Flight {
        let id: UUID
        let work: ChatCLIWork
        var waiters: [CheckedContinuation<ChatCatalogResult, Never>]
        var stopped = false
    }

    private struct Cached {
        let snapshot: ChatCatalogSnapshot
        var failure: ChatAccountState?
    }

    private let lifetime: Duration
    private let timeout: Duration
    private var cache: [Key: Cached] = [:]
    private var flights: [Key: Flight] = [:]

    init(lifetime: Duration = .seconds(300), timeout: Duration = .seconds(5)) {
        self.lifetime = lifetime
        self.timeout = timeout
    }

    func models(profile: ChatLaunchProfile, version: String, from source: any ChatCatalogSource, refresh: Bool = false) async -> ChatCatalogResult {
        guard ChatSettings.isSafeIdentifier(version) else { return .unavailable(.incompatibleVersion) }
        let key = Key(profile: profile, version: version)
        if let flight = flights[key] {
            guard !flight.stopped, flight.waiters.count < 32 else { return staleOrUnavailable(key, .failed) }
            return await withCheckedContinuation { flights[key, default: flight].waiters.append($0) }
        }
        if !refresh, let cached = cache[key], cached.snapshot.expiresAt > .now {
            if let failure = cached.failure { return .stale(cached.snapshot, reason: failure) }
            return .fresh(cached.snapshot)
        }
        guard flights.count < 4 else { return staleOrUnavailable(key, .failed) }
        return await withCheckedContinuation { continuation in
            let id = UUID()
            let work = ChatCLIWork(
                timeout: timeout,
                request: { await source.readCatalog(profile: profile, version: version, deadline: $0) },
                finished: { await self.finished(key, id: id, $0) },
                expired: { await self.expired(key, id: id) }
            )
            flights[key] = Flight(id: id, work: work, waiters: [continuation])
        }
    }

    func invalidate(accountID: UUID) {
        cache = cache.filter { $0.key.profile.binding.accountID != accountID }
        for key in Array(flights.keys) where key.profile.binding.accountID == accountID { stop(key, reason: .unknown) }
    }

    private func finished(_ key: Key, id: UUID, _ reply: ChatCLICatalogReply?) {
        guard flights[key]?.id == id, let flight = flights.removeValue(forKey: key) else { return }
        flight.work.cancel()
        guard !flight.stopped else { return }
        let result: ChatCatalogResult
        switch reply {
        case .catalog(let raw):
            if let snapshot = ChatCatalogSnapshot(profile: key.profile, version: key.version, raw: raw, expiresAt: .now + lifetime) {
                if !cache.keys.contains(key), cache.count >= 32,
                   let oldest = cache.min(by: { $0.value.snapshot.expiresAt < $1.value.snapshot.expiresAt })?.key {
                    cache.removeValue(forKey: oldest)
                }
                cache[key] = Cached(snapshot: snapshot)
                result = .fresh(snapshot)
            } else {
                result = failed(key, .failed)
            }
        case .unavailable(let state):
            switch state {
            case .failed, .unknown: result = failed(key, state)
            default:
                cache.removeValue(forKey: key)
                result = .unavailable(state)
            }
        case nil:
            result = failed(key, .failed)
        }
        for waiter in flight.waiters { waiter.resume(returning: result) }
    }

    private func expired(_ key: Key, id: UUID) {
        if flights[key]?.id == id { stop(key, reason: .failed) }
    }

    private func stop(_ key: Key, reason: ChatAccountState) {
        guard var flight = flights[key], !flight.stopped else { return }
        let result = failed(key, reason)
        for waiter in flight.waiters { waiter.resume(returning: result) }
        flight.waiters.removeAll()
        flight.stopped = true
        flights[key] = flight
        flight.work.cancel()
    }

    private func failed(_ key: Key, _ state: ChatAccountState) -> ChatCatalogResult {
        cache[key]?.failure = state
        return staleOrUnavailable(key, state)
    }

    private func staleOrUnavailable(_ key: Key, _ state: ChatAccountState) -> ChatCatalogResult {
        if let snapshot = cache[key]?.snapshot, snapshot.expiresAt + lifetime * 2 > .now {
            return .stale(snapshot, reason: state)
        }
        return .unavailable(state)
    }
}

/// The caller gets its timeout even if the adapter is late. The owner keeps the slot until the adapter returns.
private struct ChatCLIWork: Sendable {
    private let task: Task<Void, Never>
    private let timer: Task<Void, Never>

    init<Reply: Sendable>(
        timeout: Duration, request: @escaping @Sendable (ContinuousClock.Instant) async -> Reply,
        finished: @escaping @Sendable (Reply?) async -> Void, expired: @escaping @Sendable () async -> Void
    ) {
        let deadline: ContinuousClock.Instant = .now + timeout
        task = Task {
            let reply = await request(deadline)
            await finished(.now < deadline && !Task.isCancelled ? reply : nil)
        }
        timer = Task {
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            await expired()
        }
    }

    func cancel() {
        task.cancel()
        timer.cancel()
    }
}

enum ChatModelChoice: Codable, Equatable, Sendable {
    case id(String)
    case cliDefault
}

struct ChatSelection: Codable, Equatable, Sendable {
    let accountID: UUID
    let model: ChatModelChoice
    let reasoning: ChatReasoningLevel?
    let permission: ChatPermissionMode
}

struct ChatSelectionSession: Equatable, Sendable {
    let id: UUID
    let profile: ChatLaunchProfile
    let version: String
}

struct ChatCLISelection: Equatable, Sendable {
    enum Reasoning: Equatable, Sendable {
        case modelDefault
        case level(String)
    }

    let modelID: String
    let reasoning: Reasoning
    let permission: ChatPermissionMode
}

enum ChatSelectionFailure: Error, Equatable, Sendable {
    case outdated, conflictingOperation, invalidChoice, confirmationRequired, sessionUnavailable
    case unsupported, policyBlocked, mismatch, failed
}

enum ChatCLISelectionReply: Sendable {
    case confirmed(connectionID: UUID, effective: ChatCLISelection)
    case refused(ChatSelectionFailure)
    case unknown
}

/// P3 supplies evidence of all effective settings on this connection. An ACK, omitted field or old connection is insufficient.
/// A read only inspects the effective settings, including whether the model default for reasoning is in effect.
protocol ChatSelectionSource: Sendable {
    func applySelection(
        _ selection: ChatCLISelection, in session: ChatSelectionSession, deadline: ContinuousClock.Instant
    ) async -> ChatCLISelectionReply

    func readSelection(in session: ChatSelectionSession, deadline: ContinuousClock.Instant) async -> ChatCLISelectionReply
}

struct ChatSelectionResult: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case pending, applying, confirmed, uncertain, rejected(ChatSelectionFailure)
    }

    fileprivate(set) var revision = UUID()
    fileprivate(set) var desired: ChatSelection?
    fileprivate(set) var lastConfirmed: ChatCLISelection?
    fileprivate(set) var state = State.pending
}

/// One per chat. P4 persists the intent and binding, and revalidates the profile before starting a turn.
actor ChatSelectionController {
    private struct Operation {
        let id: UUID
        let expected: UUID
        let selection: ChatSelection
        let fullAccessConfirmed: Bool
    }

    private struct Flight {
        let id: UUID
        let revision: UUID
        let session: ChatSelectionSession
        let expected: ChatCLISelection
        let work: ChatCLIWork
        var waiter: CheckedContinuation<ChatSelectionResult, Never>?
    }

    private let timeout: Duration
    private var result = ChatSelectionResult()
    private var session: ChatSelectionSession?
    private var retiredConnections: [UUID] = []
    private var activeTurn: UUID?
    private var operations: [Operation] = []
    private var flight: Flight?
    private var uncertainSelection: ChatCLISelection?

    init(desired: ChatSelection? = nil, timeout: Duration = .seconds(5)) {
        result.desired = desired
        self.timeout = timeout
    }

    func snapshot() -> ChatSelectionResult { result }

    @discardableResult
    func stage(
        _ selection: ChatSelection, id: UUID, expecting revision: UUID, fullAccessConfirmed: Bool = false
    ) throws(ChatSelectionFailure) -> ChatSelectionResult {
        if let operation = operations.first(where: { $0.id == id }) {
            guard operation.expected == revision, operation.selection == selection,
                  operation.fullAccessConfirmed == fullAccessConfirmed else { throw .conflictingOperation }
            return result
        }
        guard result.revision == revision else { throw .outdated }
        let switchesAccount = result.desired?.accountID != nil && result.desired?.accountID != selection.accountID
        let desired: ChatSelection
        if switchesAccount {
            desired = ChatSelection(accountID: selection.accountID, model: selection.model, reasoning: selection.reasoning, permission: .ask)
            disconnect()
        } else {
            guard selection.permission != .fullAccess || result.desired?.permission == .fullAccess || fullAccessConfirmed else {
                throw .confirmationRequired
            }
            desired = selection
        }
        result.desired = desired
        result.revision = UUID()
        result.state = .pending
        uncertainSelection = nil
        operations.append(Operation(id: id, expected: revision, selection: selection, fullAccessConfirmed: fullAccessConfirmed))
        if operations.count > 32 { operations.removeFirst() }
        return result
    }

    /// Takes back a choice that could not be saved, so that it can be asked again. What the CLI confirmed before still holds, unless
    /// its connection is gone.
    func undo(_ id: UUID, to before: ChatSelectionResult) -> ChatSelectionResult {
        operations.removeAll { $0.id == id }
        result = before
        if session == nil {
            result.lastConfirmed = nil
            result.state = .pending
        }
        return result
    }

    func bind(_ connection: ChatSelectionSession) throws(ChatSelectionFailure) {
        guard activeTurn == nil, result.desired?.accountID == connection.profile.binding.accountID else { throw .sessionUnavailable }
        if session == connection { return }
        guard session?.id != connection.id, !retiredConnections.contains(connection.id) else { throw .sessionUnavailable }
        disconnect()
        session = connection
    }

    func connectionLost(_ connectionID: UUID) {
        if session?.id == connectionID { disconnect() }
    }

    private func disconnect() {
        if let id = session?.id {
            retiredConnections.append(id)
            if retiredConnections.count > 32 { retiredConnections.removeFirst() }
        }
        session = nil
        result.lastConfirmed = nil
        result.state = .pending
        uncertainSelection = nil
        stopWaiting()
    }

    /// Stale or unavailable discovery cannot authorize selection. During an active turn only the intent can change.
    func confirm(using catalog: ChatCatalogResult, from source: any ChatSelectionSource) async -> ChatSelectionResult {
        guard activeTurn == nil, flight == nil else { return result }
        switch result.state {
        case .confirmed, .rejected, .applying: return result
        case .pending, .uncertain: break
        }
        guard let desired = result.desired, let session,
              case .fresh(let snapshot) = catalog, snapshot.expiresAt > .now,
              snapshot.profile == session.profile, snapshot.version == session.version else { return result }
        guard snapshot.provenPermissionModes.contains(desired.permission) else {
            result.state = .rejected(.unsupported)
            return result
        }
        guard let selection = Self.resolve(desired, in: snapshot) else {
            result.state = .rejected(.invalidChoice)
            return result
        }
        let readOnly = result.state == .uncertain
        guard !readOnly || uncertainSelection == selection else { return result }
        result.state = .applying
        return await withCheckedContinuation { continuation in
            let id = UUID()
            let work = ChatCLIWork(
                timeout: timeout,
                request: { deadline in
                    if readOnly { return await source.readSelection(in: session, deadline: deadline) }
                    return await source.applySelection(selection, in: session, deadline: deadline)
                },
                finished: { await self.finished(id: id, $0) },
                expired: { await self.expired(id: id) }
            )
            flight = Flight(id: id, revision: result.revision, session: session, expected: selection, work: work, waiter: continuation)
        }
    }

    func beginTurn(_ turnID: UUID, on connectionID: UUID) -> ChatCLISelection? {
        guard session?.id == connectionID, result.state == .confirmed, activeTurn == nil,
              let confirmed = result.lastConfirmed else { return nil }
        activeTurn = turnID
        return confirmed
    }

    func endTurn(_ turnID: UUID) {
        if activeTurn == turnID { activeTurn = nil }
    }

    /// `nil` when the catalog does not have this choice.
    static func resolve(_ selection: ChatSelection, in catalog: ChatCatalogSnapshot) -> ChatCLISelection? {
        let modelID: String
        let offer: ChatModelOffer?
        switch selection.model {
        case .id(let id):
            guard ChatSettings.isSafeIdentifier(id), let found = catalog.offers?.first(where: { $0.id == id }) else { return nil }
            modelID = found.id
            offer = found
        case .cliDefault:
            guard let id = catalog.defaultModelID else { return nil }
            modelID = id
            offer = catalog.offers?.first { $0.id == id }
        }
        let reasoning: ChatCLISelection.Reasoning
        if let level = selection.reasoning {
            guard let id = offer?.reasoning[level] else { return nil }
            reasoning = .level(id)
        } else {
            reasoning = .modelDefault
        }
        return ChatCLISelection(modelID: modelID, reasoning: reasoning, permission: selection.permission)
    }

    private func finished(id: UUID, _ reply: ChatCLISelectionReply?) {
        guard let flight, flight.id == id else { return }
        self.flight = nil
        flight.work.cancel()
        guard let waiter = flight.waiter else { return }
        if flight.revision == result.revision, flight.session == session {
            switch reply {
            case .confirmed(let id, let effective) where id == flight.session.id && effective == flight.expected:
                result.state = .confirmed
                result.lastConfirmed = effective
                uncertainSelection = nil
            case .confirmed: result.state = .rejected(.mismatch)
            case .refused(let reason): result.state = .rejected(reason)
            case .unknown, nil:
                result.state = .uncertain
                uncertainSelection = flight.expected
            }
        }
        waiter.resume(returning: result)
    }

    private func expired(id: UUID) {
        guard let flight, flight.id == id else { return }
        if flight.revision == result.revision, flight.session == session {
            result.state = .uncertain
            uncertainSelection = flight.expected
        }
        stopWaiting()
    }

    private func stopWaiting() {
        guard var flight, let waiter = flight.waiter else { return }
        flight.waiter = nil
        self.flight = flight
        flight.work.cancel()
        waiter.resume(returning: result)
    }
}
