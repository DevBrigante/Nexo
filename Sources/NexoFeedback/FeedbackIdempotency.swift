#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation

/// Which number each attempt has. The same feedback keeps it, so that one that arrived without the window knowing is not
/// registered twice. Another text or another picture is another feedback.
public struct FeedbackIdempotency: Sendable {
    /// Compared by bytes: two texts that look the same may not be the same for the server.
    private struct Content: Equatable {
        let title: Data, description: Data
        let picture: Data?

        init(_ draft: FeedbackDraft) {
            title = Data(draft.sentTitle.utf8)
            description = Data(draft.sentDescription.utf8)
            picture = draft.attachment.map { Self.digest(of: $0.data) }
        }

        /// So that a picture the person took away does not stay in memory. Off the Mac, where only tests run, it is the picture.
        private static func digest(of data: Data) -> Data {
            #if canImport(CryptoKit)
            Data(SHA256.hash(data: data))
            #else
            data
            #endif
        }
    }

    private var last: (id: UUID, content: Content)?
    private let makeID: @Sendable () -> UUID

    public init(makeID: @escaping @Sendable () -> UUID = { UUID() }) {
        self.makeID = makeID
    }

    public mutating func submission(of draft: FeedbackDraft, from origin: FeedbackOrigin) -> FeedbackSubmission {
        let content = Content(draft)
        let id = if let last, last.content == content { last.id } else { makeID() }
        last = (id, content)
        return FeedbackSubmission(id: id, draft: draft, origin: origin)
    }

    /// It arrived. The next one is new, even with the same words.
    public mutating func finish() { last = nil }
}
