import Foundation

/// A moment as the clock on the wall shows it. It is of no time zone: 16:00 is 16:00 wherever the Mac is.
public struct WallTime: Codable, Hashable, Comparable, Sendable {
    public var year, month, day, hour, minute: Int

    public init(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
    }

    public init(_ date: Date, in zone: TimeZone) {
        self.init(sameAs: date.addingTimeInterval(TimeInterval(zone.secondsFromGMT(for: date))))
    }

    private init(sameAs date: Date) {
        let parts = Self.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        self.init(
            year: parts.year ?? 0, month: parts.month ?? 0, day: parts.day ?? 0, hour: parts.hour ?? 0, minute: parts.minute ?? 0
        )
    }

    /// Days and hours are all of the same length in it.
    private static let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// Where it would be if the wall were in Greenwich. Only for counting from one to another.
    private var counted: Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)) ?? .distantPast
    }

    /// There is no February 30. The numbers may be any, and the calendar only gets the ones it can count with.
    public var isValid: Bool {
        (1970...9999).contains(year) && (1...12).contains(month) && (1...31).contains(day) && (0..<24).contains(hour)
            && (0..<60).contains(minute) && WallTime(sameAs: counted) == self
    }

    public static func < (a: WallTime, b: WallTime) -> Bool {
        (a.year, a.month, a.day, a.hour, a.minute) < (b.year, b.month, b.day, b.hour, b.minute)
    }

    /// From 1, Sunday, to 7.
    public var weekday: Int { Self.calendar.component(.weekday, from: counted) }

    public func at(_ hour: Int, _ minute: Int = 0) -> WallTime {
        WallTime(year: year, month: month, day: day, hour: hour, minute: minute)
    }

    public func adding(days: Int = 0, minutes: Int = 0) -> WallTime {
        WallTime(sameAs: counted.addingTimeInterval(TimeInterval(days * 24 * 60 + minutes) * 60))
    }

    /// In a month without this day, the last one it has.
    public func adding(months: Int) -> WallTime {
        WallTime(sameAs: Self.calendar.date(byAdding: .month, value: months, to: counted) ?? .distantFuture)
    }

    /// Of the calendar, whatever the hours.
    public func days(to other: WallTime) -> Int {
        Int((other.at(0).counted.timeIntervalSince(at(0).counted) / (24 * 60 * 60)).rounded())
    }

    /// How long until the clock may show it. The clock may jump before that, and then it is time to ask again.
    public func wait(from date: Date, in zone: TimeZone) -> TimeInterval {
        let shown = date.addingTimeInterval(TimeInterval(zone.secondsFromGMT(for: date)))
        let left = max(0, counted.timeIntervalSince(shown))
        guard let jump = zone.nextDaylightSavingTimeTransition(after: date), jump > date else { return left }
        return min(left, jump.timeIntervalSince(date))
    }
}

/// When the person wants to hear of a note. It tells them, and nobody else.
///
/// Each time it comes counts once: what was told stays told, even if the clock or the time zone goes back.
public struct NoteReminder: Codable, Equatable, Sendable {
    public enum Repetition: String, Codable, Sendable, CaseIterable {
        case never, daily, weekly, monthly
    }

    /// What the person chose, which the repetitions count from.
    public private(set) var start: WallTime
    public private(set) var repetition: Repetition
    /// Also as a notification of the Mac.
    public private(set) var alsoOnMac: Bool
    /// The time it is about now, which only changes when it is done.
    private var occurrence: WallTime
    /// The same, or later when the person put it off.
    public private(set) var next: WallTime
    /// The person heard of this one, and did nothing about it yet.
    public private(set) var wasTold = false

    public init(at start: WallTime, repeating repetition: Repetition = .never, alsoOnMac: Bool = false) {
        self.start = start
        self.repetition = repetition
        self.alsoOnMac = alsoOnMac
        occurrence = start
        next = start
    }

    /// What the person left in the form. With the time and the repetition as they were, it goes on counting from where it did,
    /// and they already heard of it if they had.
    public func changed(to time: WallTime, repeating repetition: Repetition, alsoOnMac: Bool) -> NoteReminder {
        guard time == next, repetition == self.repetition else {
            return NoteReminder(at: time, repeating: repetition, alsoOnMac: alsoOnMac)
        }
        var same = self
        same.alsoOnMac = alsoOnMac
        return same
    }

    var isValid: Bool { start.isValid && occurrence.isValid && next.isValid }

    public func isDue(at now: WallTime) -> Bool { wasTold || next <= now }

    public mutating func told() { wasTold = true }

    /// Only one time stays, the new one.
    public mutating func postpone(minutes: Int = 15, from date: Date, in zone: TimeZone) {
        let now = WallTime(date, in: zone)
        let later = WallTime(date.addingTimeInterval(TimeInterval(minutes * 60)), in: zone)
        // When the clock goes back an hour meanwhile, that time has already been.
        next = later > now ? later : now.adding(minutes: minutes)
        wasTold = false
    }

    /// The next one, when it repeats. However many went by with nobody there, there is only one to do.
    public func done(at now: WallTime) -> NoteReminder? {
        let last = max(now, occurrence)
        func time(_ count: Int) -> WallTime {
            switch repetition {
            case .never: start
            case .daily: start.adding(days: count)
            case .weekly: start.adding(days: count * 7)
            case .monthly: start.adding(months: count)
            }
        }
        var count = switch repetition {
        case .never: 0
        case .daily: start.days(to: last)
        case .weekly: start.days(to: last) / 7
        case .monthly: (last.year - start.year) * 12 + last.month - start.month
        }
        guard repetition != .never else { return nil }
        count = max(0, count)
        while time(count) <= last { count += 1 }
        var following = self
        following.occurrence = time(count)
        following.next = following.occurrence
        following.wasTold = false
        return following.next.isValid ? following : nil
    }
}
