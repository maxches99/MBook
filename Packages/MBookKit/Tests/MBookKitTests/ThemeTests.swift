import Foundation
import Testing
@testable import MBookTypeset

@Suite("Темы и время суток")
struct ThemeTests {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }

    static func at(_ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: hour, minute: minute))!
    }

    @Test("Расписание через полночь и в пределах суток")
    func schedule() {
        var settings = ReaderSettings(theme: .sepia)
        settings.autoTheme = .schedule
        settings.nightStart = 22 * 60
        settings.nightEnd = 7 * 60
        #expect(settings.isNight(systemIsDark: false, now: Self.at(23), calendar: Self.calendar))
        #expect(settings.isNight(systemIsDark: false, now: Self.at(3), calendar: Self.calendar))
        #expect(!settings.isNight(systemIsDark: false, now: Self.at(7), calendar: Self.calendar))
        #expect(!settings.isNight(systemIsDark: true, now: Self.at(12), calendar: Self.calendar), "расписанию всё равно, что у системы")

        settings.nightStart = 60
        settings.nightEnd = 5 * 60
        #expect(settings.isNight(systemIsDark: false, now: Self.at(2), calendar: Self.calendar))
        #expect(!settings.isNight(systemIsDark: false, now: Self.at(23), calendar: Self.calendar))
    }

    @Test("Действующая тема: ночью — ночная, тёплый оттенок только ночью")
    func resolved() {
        var settings = ReaderSettings(theme: .sepia)
        settings.warmth = 0.6
        #expect(settings.resolved(systemIsDark: true).theme == .sepia, "автосмена выключена — тема как выбрана")
        #expect(settings.resolved(systemIsDark: true).warmth == 0.6, "без автосмены оттенок всегда")

        settings.autoTheme = .system
        settings.nightTheme = .black
        let night = settings.resolved(systemIsDark: true)
        #expect(night.theme == .black)
        #expect(night.warmth == 0.6)
        let day = settings.resolved(systemIsDark: false)
        #expect(day.theme == .sepia)
        #expect(day.warmth == 0)
        // Тема не входит в разбивку: смена дня и ночи не пересобирает книгу.
        #expect(night.layout == day.layout)
    }

    @Test("Старые настройки без автосмены читаются")
    func legacy() throws {
        let json = #"{"fontFamily":"Georgia","theme":"dark"}"#
        let settings = try JSONDecoder().decode(ReaderSettings.self, from: Data(json.utf8))
        #expect(settings.autoTheme == .off)
        #expect(settings.theme == .dark)
        #expect(settings.warmth == 0)
    }
}
