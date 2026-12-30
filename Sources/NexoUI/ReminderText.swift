import Foundation
import NexoCanvas

/// How the window says the times of the reminders, and how it reads the ones the person writes.
enum ReminderText {
    /// Of a reminder without a time.
    static let morning = 9

    private static let months = [
        "janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro",
        "dezembro",
    ]
    /// From Sunday, as in `WallTime.weekday`.
    private static let weekdays = ["domingo", "segunda", "terça", "quarta", "quinta", "sexta", "sábado"]

    // MARK: Saying

    static func time(_ time: WallTime) -> String { twoDigits(time.hour) + ":" + twoDigits(time.minute) }

    private static func twoDigits(_ number: Int) -> String { (number < 10 ? "0" : "") + String(number) }

    static func day(_ time: WallTime, now: WallTime) -> String {
        switch now.days(to: time) {
        case 0: return "Hoje"
        case 1: return "Amanhã"
        case -1: return "Ontem"
        default:
            let weekday = weekdays[time.weekday - 1], year = time.year == now.year ? "" : " de \(time.year)"
            return "\(weekday.prefix(1).uppercased())\(weekday.dropFirst()), \(time.day) de \(months[time.month - 1])\(year)"
        }
    }

    /// `Hoje às 16:00`
    static func moment(_ time: WallTime, now: WallTime) -> String {
        "\(day(time, now: now)) \(time.hour == 1 ? "à" : "às") \(self.time(time))"
    }

    /// What the note says of its reminder.
    static func label(_ reminder: NoteReminder, now: WallTime) -> String {
        let moment = moment(reminder.next, now: now)
        return reminder.repetition == .never ? moment : "\(moment) · \(name(reminder.repetition).lowercased())"
    }

    static func name(_ repetition: NoteReminder.Repetition) -> String {
        switch repetition {
        case .never: "Nunca"
        case .daily: "Todos os dias"
        case .weekly: "Toda semana"
        case .monthly: "Todo mês"
        }
    }

    /// `Lembrar de revisar o checkout` when the title says something to do, and `Lembrete: Antes de publicar` when it does not.
    static func question(about title: String) -> String {
        guard let first = title.first else { return "Novo lembrete" }
        let word = title.prefix { $0.isLetter }.lowercased()
        guard ["ar", "er", "ir"].contains(where: word.hasSuffix) else { return "Lembrete: " + title }
        // The first letter of a name in capitals is not the one of a sentence.
        let isName = title.dropFirst().first?.isUppercase == true
        return "Lembrar de " + (isName ? String(first) : first.lowercased()) + title.dropFirst()
    }

    static func allDone(_ count: Int) -> String {
        let words = ["duas", "três", "quatro", "cinco", "seis", "sete", "oito", "nove", "dez"]
        if count < 2 { return "A tarefa foi concluída." }
        return "As \(words.indices.contains(count - 2) ? words[count - 2] : String(count)) tarefas foram concluídas."
    }

    // MARK: Reading

    /// `16:00`, `16h`, `16h30`, `9`. An empty one is of the morning.
    static func readTime(_ text: String) -> (hour: Int, minute: Int)? {
        let text = plain(text)
        if text.isEmpty { return (morning, 0) }
        guard let match = text.wholeMatch(of: /(\d{1,2})(?:\s*(?::|h)\s*(\d{2})?)?/), let hour = Int(match.1), hour < 24
        else { return nil }
        if text.hasSuffix(":") { return nil }
        let minute = match.2.flatMap { Int($0) } ?? 0
        return minute < 60 ? (hour, minute) : nil
    }

    /// `hoje`, `amanhã`, `sexta`, `4/1`, `4/1/2027`, `4 de janeiro`, and whatever `day` says. Without the year, it is the next one.
    static func readDay(_ text: String, today: WallTime) -> WallTime? {
        let today = today.at(0)
        var text = plain(text)
        switch text {
        case "hoje": return today
        case "amanha": return today.adding(days: 1)
        case "depois de amanha": return today.adding(days: 2)
        default: break
        }
        for (i, name) in weekdays.map(plain).enumerated() where text.hasPrefix(name) {
            let rest = text.dropFirst(name.count).replacing("-feira", with: "", maxReplacements: 1)
            let after = (i + 1 - today.weekday + 7) % 7
            if rest.isEmpty { return today.adding(days: after == 0 ? 7 : after) }
            guard rest.hasPrefix(",") else { return nil }
            text = plain(String(rest.dropFirst()))
            break
        }
        let day: Int?, month: Int?, year: Int?
        if let match = text.wholeMatch(of: /(\d{1,2})\s*[\/.\-]\s*(\d{1,2})(?:\s*[\/.\-]\s*(\d{4}|\d{2}))?/) {
            (day, month, year) = (Int(match.1), Int(match.2), match.3.flatMap { Int($0) }.map { $0 < 100 ? 2000 + $0 : $0 })
        } else if let match = text.wholeMatch(of: /(\d{1,2})\s+(?:de\s+)?([a-z]+)(?:\s+(?:de\s+)?(\d{4}))?/) {
            let name = String(match.2)
            let found = months.map(plain).firstIndex { $0 == name || $0.prefix(3) == name }
            (day, month, year) = (Int(match.1), found.map { $0 + 1 }, match.3.flatMap { Int($0) })
        } else {
            return nil
        }
        guard let day, let month else { return nil }
        // February 29 may be some years away.
        for candidate in year.map({ $0...$0 }) ?? today.year...today.year + 8 {
            let found = WallTime(year: candidate, month: month, day: day)
            if found.isValid, year != nil || found >= today { return found }
        }
        return nil
    }

    private static func plain(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces).lowercased().folding(options: .diacriticInsensitive, locale: nil)
    }
}
