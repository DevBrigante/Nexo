import Foundation

/// What is told about the app and the Mac. Nothing else is.
public struct FeedbackOrigin: Equatable, Sendable {
    public let appVersion: String
    public let appBuild: String
    public let macOSVersion: String

    public init(appVersion: String, appBuild: String, macOSVersion: String) {
        self.appVersion = Self.accepted(appVersion) ?? "dev"
        self.appBuild = Self.accepted(appBuild) ?? "0"
        self.macOSVersion = Self.accepted(macOSVersion) ?? "0"
    }

    /// The server refuses a feedback with anything else in one of these, or with one that is empty or longer. `nil` when nothing
    /// is left, as in an app that runs without its bundle.
    private static func accepted(_ text: String) -> String? {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", " ", ".", "_", "(", ")", "+", "-": true
            default: false
            }
        }
        let result = FeedbackText.trimmed(String.UnicodeScalarView(kept.prefix(32)))
        return result.isEmpty ? nil : result
    }

    /// From the `Info.plist` of the app. The third number of the system only comes when it is not zero, as macOS itself says it.
    public static func of(info: [String: Any]?, system: OperatingSystemVersion) -> FeedbackOrigin {
        func text(_ key: String) -> String { info?[key] as? String ?? "" }
        let patch = system.patchVersion == 0 ? "" : ".\(system.patchVersion)"
        return FeedbackOrigin(
            appVersion: text("CFBundleShortVersionString"), appBuild: text("CFBundleVersion"),
            macOSVersion: "\(system.majorVersion).\(system.minorVersion)\(patch)"
        )
    }
}

/// All of what leaves the Mac, as the server reads it.
public struct FeedbackSubmission: Equatable, Sendable, Encodable {
    public struct Screenshot: Equatable, Sendable, Encodable {
        public let contentType: String
        public let base64: String
    }

    /// The server takes two of them with the same one as a single feedback.
    public let clientRequestId: String
    /// Empty when there is none.
    public let title: String
    public let description: String
    public let appVersion: String
    public let appBuild: String
    public let macOSVersion: String
    public let screenshot: Screenshot?

    init(id: UUID, draft: FeedbackDraft, origin: FeedbackOrigin) {
        clientRequestId = id.uuidString.lowercased()
        title = draft.sentTitle
        description = draft.sentDescription
        appVersion = origin.appVersion
        appBuild = origin.appBuild
        macOSVersion = origin.macOSVersion
        screenshot = draft.attachment.map {
            Screenshot(contentType: $0.format.contentType, base64: $0.data.base64EncodedString())
        }
    }

    private enum Key: CodingKey {
        case clientRequestId, title, description, appVersion, appBuild, macOSVersion, screenshot
    }

    /// Without a picture the key is still there, as `null`.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(clientRequestId, forKey: .clientRequestId)
        try values.encode(title, forKey: .title)
        try values.encode(description, forKey: .description)
        try values.encode(appVersion, forKey: .appVersion)
        try values.encode(appBuild, forKey: .appBuild)
        try values.encode(macOSVersion, forKey: .macOSVersion)
        try values.encode(screenshot, forKey: .screenshot)
    }

    public func body() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
