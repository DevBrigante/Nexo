import Foundation

/// Which Nexo this is. Each one is an app of its own, with its own data, and `scripts/info-plist.sh` writes it in the bundle.
public enum AppChannel: String, CaseIterable, Sendable {
    case production, staging, debug

    /// In the `Info.plist`.
    static let key = "NexoChannel"

    public static let current = AppChannel(info: Bundle.main.infoDictionary)

    /// Of the app this program is in, even when it was started through a link somewhere else. `program` is where it really is.
    public static func of(program: URL) -> AppChannel {
        let app = program.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return AppChannel(info: Bundle(url: app)?.infoDictionary)
    }

    /// Whatever does not say which one it is, such as a program outside a bundle, never gets to the data of production.
    init(info: [String: Any]?) {
        self = (info?[Self.key] as? String).flatMap(Self.init(rawValue:)) ?? .debug
    }

    /// The name of the app, for the person. The scripts give the same one to the bundle.
    public var name: String {
        switch self {
        case .production: "Nexo"
        case .staging: "Nexo Homologação"
        case .debug: "Nexo Debug"
        }
    }

    /// Of what it installs in each agent.
    public var pluginName: String {
        switch self {
        case .production: "nexo"
        case .staging: "nexo-staging"
        case .debug: "nexo-debug"
        }
    }

    /// In Application Support.
    var folderName: String {
        switch self {
        case .production: "Nexo"
        case .staging: "Nexo Staging"
        case .debug: "Nexo Debug"
        }
    }
}
