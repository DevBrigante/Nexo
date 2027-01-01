import Foundation

/// How much of one window of an account was used, as its CLI told. Nexo never adds it up from what the chats spent.
public struct ChatUsageWindow: Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case fiveHours, week, other }

    /// Of one account. More than this is not a list of windows.
    static let maximum = 32

    /// The same one in each reading of the same account.
    public let id: String
    /// The models that it is of, when the CLI tells them apart.
    public let group: String?
    public let kind: Kind
    public let minutes: Int?
    /// From 0 to 100.
    public let usedPercent: Double
    /// `nil` when the CLI did not say.
    public let resetsAt: Date?

    /// `nil` for what cannot be a part of a window. Nothing is brought into the range.
    package init?(id: String, group: String? = nil, kind: Kind, minutes: Int? = nil, usedPercent: Double, resetsAt: Date? = nil) {
        guard Wire.isID(id), (0...100).contains(usedPercent), minutes.map({ (1...527_040).contains($0) }) ?? true,
              resetsAt.map(Self.isPossible) ?? true else { return nil }
        self.id = id
        self.group = group
        self.kind = kind
        self.minutes = minutes
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }

    /// Between 2000 and 2100: a date in another unit falls outside.
    private static func isPossible(_ date: Date) -> Bool { (946_684_800...4_102_444_800).contains(date.timeIntervalSince1970) }
}

/// What each CLI says of its account. `nil` when it is not what this version is known to say, and empty when it has no window at all.
/// One bad value takes the whole answer away: nobody can tell which of the others is right.
enum ChatUsageReader {
    private static func date(seconds value: Any?) -> Date? {
        guard case .number(let seconds) = WireID(value) else { return nil }
        return Date(timeIntervalSince1970: Double(seconds))
    }

    private static func isAbsent(_ value: Any?) -> Bool { value == nil || value is NSNull }

    // MARK: Codex

    /// Of `account/rateLimits/read`.
    static func codex(_ result: WireObject) -> [ChatUsageWindow]? {
        var limits: [(id: String, limit: WireObject)] = []
        if !isAbsent(result["rateLimitsByLimitId"]) {
            guard let byID = result["rateLimitsByLimitId"] as? [String: WireObject], byID.count <= ChatUsageWindow.maximum / 2 else { return nil }
            limits = byID.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        }
        if limits.isEmpty {
            guard let limit = result["rateLimits"] as? WireObject else { return isAbsent(result["rateLimits"]) ? [] : nil }
            limits = [("codex", limit)]
        }
        var windows: [ChatUsageWindow] = []
        for (id, limit) in limits {
            for name in ["primary", "secondary"] where !isAbsent(limit[name]) {
                guard let found = limit[name] as? WireObject, let used = Wire.amount(found["usedPercent"]) else { return nil }
                var minutes: Int?
                if !isAbsent(found["windowDurationMins"]) {
                    guard case .number(let number) = WireID(found["windowDurationMins"]) else { return nil }
                    minutes = Int(exactly: number)
                }
                let resets = date(seconds: found["resetsAt"])
                guard resets != nil || isAbsent(found["resetsAt"]), let window = ChatUsageWindow(
                    id: id + "." + name, group: Wire.label(limit["limitName"], limit: 128),
                    kind: minutes == 300 ? .fiveHours : minutes == 10_080 ? .week : .other, minutes: minutes, usedPercent: used, resetsAt: resets
                ) else { return nil }
                windows.append(window)
            }
        }
        return windows
    }

    // MARK: Claude Code

    /// Of `rate_limit_event`, which comes with the answers. It tells of one window each time, and not always how much was used.
    static func claude(_ info: WireObject) -> ChatUsageWindow? {
        guard let type = try? Wire.id(info["rateLimitType"]), let used = Wire.amount(info["utilization"]), (0...1).contains(used) else { return nil }
        let kind: ChatUsageWindow.Kind, group: String?
        switch type {
        case "five_hour": (kind, group) = (.fiveHours, nil)
        case "seven_day": (kind, group) = (.week, nil)
        case "seven_day_opus": (kind, group) = (.week, "Opus")
        case "seven_day_sonnet": (kind, group) = (.week, "Sonnet")
        default: (kind, group) = (.other, nil)
        }
        let resets = date(seconds: info["resetsAt"])
        guard resets != nil || isAbsent(info["resetsAt"]) else { return nil }
        return ChatUsageWindow(
            id: type, group: group, kind: kind, minutes: kind == .fiveHours ? 300 : kind == .week ? 10_080 : nil,
            usedPercent: used * 100, resetsAt: resets
        )
    }

    // MARK: Antigravity

    /// Of `agy usage --json`, which tells what is left and not what was used.
    static func antigravity(_ object: WireObject) -> [ChatUsageWindow]? {
        guard let groups = object["groups"] as? [WireObject], groups.count <= ChatUsageWindow.maximum else { return nil }
        var windows: [ChatUsageWindow] = [], ids: Set<String> = []
        for group in groups where Wire.flag(group["disabled"]) != true {
            guard let buckets = group["buckets"] as? [WireObject] else { return nil }
            for bucket in buckets where Wire.flag(bucket["disabled"]) != true {
                guard windows.count < ChatUsageWindow.maximum, let id = try? Wire.id(bucket["id"]), ids.insert(id).inserted,
                      let left = Wire.amount(bucket["remaining_fraction"]), (0...1).contains(left) else { return nil }
                var resets: Date?
                if let text = bucket["reset_time"] as? String {
                    guard let date = date(text) else { return nil }
                    // The first day of the calendar is how it says that there is none.
                    resets = date.timeIntervalSince1970 < 0 ? nil : date
                } else if !isAbsent(bucket["reset_time"]) { return nil }
                let name = bucket["window"] as? String
                let kind: ChatUsageWindow.Kind = name == "5h" ? .fiveHours : name == "weekly" ? .week : .other
                guard let window = ChatUsageWindow(
                    id: id, group: Wire.label(group["name"], limit: 128), kind: kind,
                    minutes: kind == .fiveHours ? 300 : kind == .week ? 10_080 : nil, usedPercent: (1 - left) * 100, resetsAt: resets
                ) else { return nil }
                windows.append(window)
            }
        }
        return windows
    }

    private static func date(_ text: String) -> Date? {
        guard text.utf8.count <= 64 else { return nil }
        return (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

extension Wire {
    /// A number that is not a flag nor something without an end.
    static func amount(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, flag(value) == nil, number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    /// One line for the person to read. `nil` when there is nothing in it that may be shown.
    static func label(_ value: Any?, limit: Int) -> String? {
        guard let text = value as? String else { return nil }
        // Only what is going to be looked at is worked on.
        let words = withoutControls(String(text.prefix(limit * 4))).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let line = ChatLimits.cut(words, toBytes: limit)
        return line.isEmpty || PrivateText.hasSecret(line) || PrivateText.hasEmail(line) ? nil : line
    }
}
