import Foundation
import NexoUpdate

/// Nothing in preferences authorizes installation. A receipt only explains the result on the next launch.
@MainActor
struct UpdateHistory {
    let defaults: UserDefaults
    var now: () -> Date = { Date() }

    private enum Key {
        static let choice = "updates.search"
        static let announced = "updates.announced"
        static let receipt = "updates.receipt"
    }

    var automatic: Bool? {
        get {
            switch defaults.string(forKey: Key.choice) {
            case "automatic": true
            case "menu": false
            default: nil
            }
        }
        nonmutating set { defaults.set(newValue.map { $0 ? "automatic" : "menu" }, forKey: Key.choice) }
    }

    var announced: String? {
        get { defaults.string(forKey: Key.announced) }
        nonmutating set { defaults.set(newValue, forKey: Key.announced) }
    }

    private struct Receipt: Codable {
        let from, to: String
        let date: Date
        let failure: String?
    }

    enum Outcome: Equatable {
        case updated
        case failed(UpdateRelease, UpdateFailure)
    }

    func record(from: String, to: String, failure: UpdateFailure? = nil) {
        let receipt = Receipt(from: from, to: to, date: now(), failure: failure?.rawValue)
        defaults.set(try? JSONEncoder().encode(receipt), forKey: Key.receipt)
    }

    func takeOutcome(current: String) -> Outcome? {
        defer { defaults.removeObject(forKey: Key.receipt) }
        guard let data = defaults.data(forKey: Key.receipt), data.count <= 1024,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              (0...604800).contains(now().timeIntervalSince(receipt.date)),
              receipt.from != receipt.to, UpdateRelease(version: receipt.from) != nil,
              let release = UpdateRelease(version: receipt.to) else { return nil }
        if current == receipt.to { return .updated }
        guard current == receipt.from else { return nil }
        let failure = receipt.failure.flatMap(UpdateFailure.init(rawValue:)) ?? .installation
        return .failed(release, failure == .noSpace || failure == .noAccess ? failure : .installation)
    }
}
