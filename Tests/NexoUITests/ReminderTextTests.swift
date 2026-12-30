import Foundation
import NexoCanvas
@testable import NexoUI
import Testing

/// Monday, January 4, 2027, at 15:20.
private let now = WallTime(year: 2027, month: 1, day: 4, hour: 15, minute: 20)

private func day(_ month: Int, _ day: Int, year: Int = 2027) -> WallTime { WallTime(year: year, month: month, day: day) }

@Suite struct ReminderTextTests {
    @Test(arguments: [
        (day(1, 4).at(16), "Hoje às 16:00"), (day(1, 5).at(1), "Amanhã à 01:00"), (day(1, 3).at(9, 5), "Ontem às 09:05"),
        (day(1, 9).at(9), "Sábado, 9 de janeiro às 09:00"), (day(3, 1, year: 2028).at(0), "Quarta, 1 de março de 2028 às 00:00"),
    ])
    func `a time says which day it is`(time: WallTime, text: String) {
        #expect(ReminderText.moment(time, now: now) == text)
    }

    @Test func `the note says that it comes again`() {
        #expect(ReminderText.label(NoteReminder(at: now.at(16)), now: now) == "Hoje às 16:00")
        #expect(ReminderText.label(NoteReminder(at: now.at(16), repeating: .daily), now: now) == "Hoje às 16:00 · todos os dias")
    }

    @Test(arguments: [
        ("16:00", 16, 0), ("16h", 16, 0), ("16h30", 16, 30), (" 9 ", 9, 0), ("09:05", 9, 5), ("0:00", 0, 0), ("23:59", 23, 59),
        ("", 9, 0),
    ])
    func `an hour is read as people write it`(text: String, hour: Int, minute: Int) throws {
        let read = try #require(ReminderText.readTime(text))
        #expect(read.hour == hour && read.minute == minute)
    }

    @Test(arguments: ["24:00", "16:60", "16:", "16:5", "-1", "tarde", "16:00:00", "160"])
    func `what is not an hour is refused`(text: String) { #expect(ReminderText.readTime(text) == nil) }

    @Test(arguments: [
        ("Hoje", day(1, 4)), (" amanha ", day(1, 5)), ("depois de amanhã", day(1, 6)), ("sexta", day(1, 8)),
        ("Terça-feira", day(1, 5)), ("segunda", day(1, 11)), ("domingo", day(1, 10)), ("4/1", day(1, 4)),
        ("3/1", day(1, 3, year: 2028)), ("31-12", day(12, 31)), ("5/2/28", day(2, 5, year: 2028)),
        ("1/1/2030", day(1, 1, year: 2030)), ("29/2", day(2, 29, year: 2028)), ("9 de março", day(3, 9)), ("9 mar", day(3, 9)),
        ("9 de março de 2028", day(3, 9, year: 2028)), ("3/1/2027", day(1, 3)),
    ])
    func `a day is read as people write it`(text: String, expected: WallTime) {
        #expect(ReminderText.readDay(text, today: now) == expected)
    }

    @Test(arguments: ["", "31/2", "30/2/2027", "0/1", "1/13", "ontem", "sextas", "9 de marte", "1"])
    func `what is not a day is refused`(text: String) { #expect(ReminderText.readDay(text, today: now) == nil) }

    @Test func `it reads back every day it says`() {
        for days in 0..<500 {
            let day = now.at(0).adding(days: days)
            #expect(ReminderText.readDay(ReminderText.day(day, now: now), today: now) == day)
        }
    }

    @Test func `the question starts from the title of the note`() {
        #expect(ReminderText.question(about: "Revisar o checkout") == "Lembrar de revisar o checkout")
        #expect(ReminderText.question(about: "Vender, hoje") == "Lembrar de vender, hoje")
        #expect(ReminderText.question(about: "Imprimir") == "Lembrar de imprimir")
        #expect(ReminderText.question(about: "REVISAR tudo") == "Lembrar de REVISAR tudo")
        // Nothing to do in the first word.
        for title in ["Antes de publicar", "API nova", "Reunião: revisar", "9h revisar"] {
            #expect(ReminderText.question(about: title) == "Lembrete: \(title)")
        }
        #expect(ReminderText.question(about: "") == "Novo lembrete")
    }

    @Test(arguments: [
        (1, "A tarefa foi concluída."), (2, "As duas tarefas foram concluídas."), (3, "As três tarefas foram concluídas."),
        (10, "As dez tarefas foram concluídas."), (11, "As 11 tarefas foram concluídas."),
    ])
    func `it counts the tasks that were done`(count: Int, text: String) { #expect(ReminderText.allDone(count) == text) }
}
