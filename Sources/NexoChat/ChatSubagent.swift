import Foundation

public struct ChatSubagent: Codable, Equatable, Identifiable, Sendable {
    public enum Origin: String, Codable, Sendable { case native, nexo }
    public enum ObservationLoss: String, Codable, Sendable { case parentTurnEnded, connectionEnded }

    public enum State: String, Codable, Sendable {
        case unknown, pending, running, waiting, idle, completed, failed, stopped

        public var isActive: Bool { self == .pending || self == .running || self == .waiting }
        var isTerminal: Bool { self == .completed || self == .failed || self == .stopped }
    }

    public let id: UUID
    public let turnID: UUID
    public let parentID: UUID?
    public let origin: Origin
    public let provider: ChatProvider
    public let nativeID: String
    public internal(set) var nativeRunID: String?
    public internal(set) var name: String?
    public internal(set) var agentType: String?
    /// Model identified on actual output.
    public internal(set) var model: String?
    /// Current session setting, when reported separately from actual output.
    public internal(set) var configuredModel: String?
    public internal(set) var configuredReasoningEffort: String?
    public internal(set) var accountID: String?
    public internal(set) var task: String?
    public internal(set) var result: String?
    public internal(set) var isBackground: Bool?
    public internal(set) var state: State = .unknown
    public internal(set) var observationLoss: ObservationLoss?
    /// Provider timestamps when present, otherwise the local observation of the transition.
    public internal(set) var startedAt: Date?
    public internal(set) var endedAt: Date?

    init(turnID: UUID, parentID: UUID?, provider: ChatProvider, nativeID: String) {
        self.id = UUID()
        self.turnID = turnID
        self.parentID = parentID
        self.origin = .native
        self.provider = provider
        self.nativeID = nativeID
    }

    mutating func recordObservation(at date: Date) {
        if state == .running || state == .waiting { startedAt = startedAt ?? date }
        if state.isTerminal { endedAt = endedAt ?? date }
    }

    static func preview(_ value: Any?, limit: Int = 4096) -> String? {
        Wire.permissionPreview(value as? String, limit: limit).text
    }

    var bytes: Int { fields.reduce(nativeID.utf8.count + (nativeRunID?.utf8.count ?? 0)) { $0 + $1.utf8.count } }
    var isValid: Bool {
        Wire.isID(nativeID) && (nativeRunID.map(Wire.isID) ?? true) && id != parentID && fields.allSatisfy {
            $0.utf8.count <= 4096 && Wire.withoutControls($0) == $0
        }
    }

    private var fields: [String] { [name, agentType, model, configuredModel, configuredReasoningEffort, accountID, task, result].compactMap { $0 } }
}

public struct ChatSubagentConversation: Equatable, Identifiable, Sendable {
    public let subagent: ChatSubagent
    public let entries: [ChatConversation.Entry]
    /// Monotonic conversation sequence of the latest observed change.
    public let lastActivity: UInt64

    public var id: UUID { subagent.id }
}

public struct ChatSubagentCapability: Equatable, Sendable {
    public enum Evidence: Equatable, Sendable { case measured, unverified }
    public enum Transcript: Equatable, Sendable { case messageSnapshots, streaming }

    public let evidence: Evidence
    public let transcript: Transcript
}
