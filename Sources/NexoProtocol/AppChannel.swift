import Foundation

/// Which Nexo this is. Each one is an app of its own, with its own data, and `scripts/info-plist.sh` writes it in the bundle.
public enum AppChannel: String, CaseIterable, Sendable {
    case production, staging, debug

    /// In the `Info.plist`.
    static let key = "NexoChannel"

    public static let current = AppChannel(info: Bundle.main.infoDictionary)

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

    /// In Application Support.
    var folderName: String {
        switch self {
        case .production: "Nexo"
        case .staging: "Nexo Staging"
        case .debug: "Nexo Debug"
        }
    }
}
