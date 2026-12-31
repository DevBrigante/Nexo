import CoreFoundation
import Foundation

/// Closed, bounded NDJSON protocol between the Nexo window and the dedicated `NexoUpdater` helper.
/// Every message from the helper is treated as untrusted input.
package enum UpdateHelperCommand: Equatable, Sendable {
    case search
    case download(version: String)
    case verify
    case install
    case discard

    package func encodeLine() -> Data? {
        let payload: [String: Any]
        switch self {
        case .search: payload = ["op": "search"]
        case .download(let version):
            guard UpdateRelease(version: version) != nil else { return nil }
            payload = ["op": "download", "version": version]
        case .verify: payload = ["op": "verify"]
        case .install: payload = ["op": "install"]
        case .discard: payload = ["op": "discard"]
        }
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              json.count + 1 <= UpdateHelperProtocol.maxLineBytes
        else { return nil }
        var line = json
        line.append(0x0A)
        return line
    }
}

package enum UpdateHelperEvent: Equatable, Sendable {
    case found(UpdateRelease)
    case noUpdate
    case progress(received: Int64, total: Int64)
    case downloaded(version: String)
    case verified
    case handoff
    case error(UpdateFailure)
}

package enum UpdateHelperProtocol {
    package static let maxLineBytes = 16_384

    package static func decodeEvent(_ line: Data) -> UpdateHelperEvent? {
        guard !line.isEmpty, line.count <= maxLineBytes,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let kind = object["event"] as? String
        else { return nil }

        switch kind {
        case "found":
            guard object.keys.allSatisfy({ $0 == "event" || $0 == "version" || $0 == "notes" }),
                  let version = object["version"] as? String
            else { return nil }
            let notes: String
            if let rawNotes = object["notes"] {
                guard let text = rawNotes as? String else { return nil }
                notes = text
            } else {
                notes = ""
            }
            guard let release = UpdateRelease(version: version, notes: notes) else { return nil }
            return .found(release)

        case "noUpdate":
            guard object.count == 1 else { return nil }
            return .noUpdate

        case "progress":
            guard object.count == 3,
                  let received = exactInt64(object["received"]),
                  let total = exactInt64(object["total"]),
                  received >= 0,
                  total == 0 || (total > 0 && received <= total)
            else { return nil }
            return .progress(received: received, total: total)

        case "downloaded":
            guard object.count == 2,
                  let version = object["version"] as? String,
                  UpdateRelease(version: version) != nil
            else { return nil }
            return .downloaded(version: version)

        case "verified":
            guard object.count == 1 else { return nil }
            return .verified

        case "handoff":
            guard object.count == 1 else { return nil }
            return .handoff

        case "error":
            guard object.count == 2, let code = object["code"] as? String else { return nil }
            return .error(UpdateFailure(rawValue: code) ?? .installation)

        default:
            return nil
        }
    }

    private static func exactInt64(_ raw: Any?) -> Int64? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number)
        else { return nil }
        return number.int64Value
    }
}
