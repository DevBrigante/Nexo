import CoreFoundation
import Foundation
import NexoProtocol

/// Validated update configuration read from the production bundle's `Info.plist`.
/// When any required setting is missing or invalid (including an absent public key), `from(info:)` returns `nil`
/// and the updater stays completely disabled so the app launches normally.
public struct UpdateConfiguration: Equatable, Sendable {
    public static let productionBundleIdentifier = "local.nexo.desktop"

    public let bundleIdentifier: String
    public let feedURL: URL
    public let publicEDKey: String

    public init(bundleIdentifier: String, feedURL: URL, publicEDKey: String) {
        self.bundleIdentifier = bundleIdentifier
        self.feedURL = feedURL
        self.publicEDKey = publicEDKey
    }

    public static func from(info: [String: Any]?) -> UpdateConfiguration? {
        guard let info,
              info["NexoChannel"] as? String == AppChannel.production.rawValue,
              let bundleIdentifier = info["CFBundleIdentifier"] as? String,
              bundleIdentifier == productionBundleIdentifier,
              let publicKey = validatedPublicEDKey(info["SUPublicEDKey"]),
              let feedURL = validatedFeedURL(info["SUFeedURL"]),
              isExactBool(info["SURequireSignedFeed"], expected: true),
              isExactBool(info["SUVerifyUpdateBeforeExtraction"], expected: true),
              isExactBool(info["SURequireFeedBundleIdentifier"], expected: true),
              isExactZeroInteger(info["SUSignedFeedFailureExpirationInterval"]),
              isExactBool(info["SUAllowsKeyRotationBeforeExtraction"], expected: false),
              isExactBool(info["SUAllowsPackageUpdates"], expected: false),
              isExactBool(info["SUAllowsAutomaticUpdates"], expected: false),
              isExactBool(info["SUEnableAutomaticChecks"], expected: false),
              isExactBool(info["SUEnableSystemProfiling"], expected: false)
        else { return nil }
        return UpdateConfiguration(bundleIdentifier: bundleIdentifier, feedURL: feedURL, publicEDKey: publicKey)
    }

    public static func validatedPublicEDKey(_ raw: Any?) -> String? {
        guard let text = raw as? String,
              text.utf8.count == 44,
              text.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                      || $0 == 43 || $0 == 47 || $0 == 61
              }),
              let decoded = Data(base64Encoded: text),
              decoded.count == 32
        else { return nil }
        return text
    }

    public static func validatedFeedURL(_ raw: Any?) -> URL? {
        guard let text = raw as? String,
              !text.isEmpty, text.utf8.count <= 2048,
              !text.contains(where: \.isWhitespace),
              let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url
        else { return nil }
        return url
    }

    private static func isExactBool(_ raw: Any?, expected: Bool) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue == expected
    }

    private static func isExactZeroInteger(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID() else { return false }
        return !CFNumberIsFloatType(number) && number.int64Value == 0
    }
}
