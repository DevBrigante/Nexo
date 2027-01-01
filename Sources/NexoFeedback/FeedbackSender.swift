/// Why a feedback did not go.
public enum FeedbackError: Error, Equatable, Sendable, CaseIterable {
    case offline
    /// Too many in a short time.
    case rateLimited
    case serverError
    /// This copy of the app does not know where to send it.
    case notConfigured
    /// The person gave up waiting. It may have arrived.
    case cancelled
}

public enum FeedbackResult: Equatable, Sendable {
    case sent
    case failed(FeedbackError)

    /// What an answer of the server means.
    public init(status: Int) {
        self = switch status {
        case 200, 201: .sent
        case 429: .failed(.rateLimited)
        default: .failed(.serverError)
        }
    }
}

/// Takes a feedback out of this Mac.
public protocol FeedbackSender: Sendable {
    /// Ends soon after its task is cancelled.
    func send(_ submission: FeedbackSubmission) async -> FeedbackResult
}

/// For an app without an address, and for whatever must not reach the outside.
public struct UnconfiguredFeedbackSender: FeedbackSender {
    public init() {}
    public func send(_ submission: FeedbackSubmission) async -> FeedbackResult { .failed(.notConfigured) }
}
