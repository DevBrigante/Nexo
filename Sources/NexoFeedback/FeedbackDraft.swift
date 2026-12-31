import Foundation

/// What the person has written so far. It stays in the memory of the window, and never goes to the disk.
public struct FeedbackDraft: Equatable, Sendable {
    public static let maxTitle = 120
    public static let maxDescription = 4000

    public var title: String
    public var description: String
    public var attachment: FeedbackAttachment?

    public init(title: String = "", description: String = "", attachment: FeedbackAttachment? = nil) {
        self.title = title
        self.description = description
        self.attachment = attachment
    }

    /// What goes out: what the server would keep of it. Something else here could be refused there.
    var sentTitle: String {
        FeedbackText.clean(title).split(whereSeparator: FeedbackText.isSpace).map { String($0) }.joined(separator: " ")
    }
    var sentDescription: String { FeedbackText.trimmed(FeedbackText.clean(description)) }

    public var hasText: Bool { !sentTitle.isEmpty || !sentDescription.isEmpty }
    /// Whether closing would lose something.
    public var isEmpty: Bool { !hasText && attachment == nil }

    /// How many more characters fit, below zero when there are too many. Counted as the server does, by Unicode
    /// scalars: some emoji are more than one.
    public var titleRoom: Int { Self.maxTitle - sentTitle.unicodeScalars.count }
    public var descriptionRoom: Int { Self.maxDescription - sentDescription.unicodeScalars.count }

    public var canBeSent: Bool { !sentDescription.isEmpty && titleRoom >= 0 && descriptionRoom >= 0 }
}
