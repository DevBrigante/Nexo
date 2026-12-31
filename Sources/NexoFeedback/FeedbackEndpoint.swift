import Foundation

/// Where the feedback goes: an address in the `Info.plist`, which is public and holds no secret.
public struct FeedbackEndpoint: Equatable, Sendable {
    public static let infoKey = "NexoFeedbackURL"

    public let url: URL

    /// `nil` for anything but a plain address with HTTPS and a server.
    public init?(_ raw: Any?) {
        guard let text = raw as? String, !text.isEmpty, text.utf8.count <= 2048, !text.contains(where: \.isWhitespace),
              let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, parts.fragment == nil,
              let url = parts.url
        else { return nil }
        self.url = url
    }

    public init?(info: [String: Any]?) { self.init(info?[Self.infoKey]) }
}
