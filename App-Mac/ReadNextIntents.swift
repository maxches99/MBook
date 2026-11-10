import AppIntents
import MBookLibrary
import MBookSharedUI

// «Что почитать» (ADR-121) на Mac: Siri, Команды и Spotlight. Те же команды, что на iPhone
// (App/ReadNextIntents.swift): у Mac своя цель сборки, файлы iOS в неё не входят.
// Книги в ответе — названиями: сущности книги у Mac-приложения нет.

enum ReadNextTimeOption: String, AppEnum {
    case quarter, halfHour, hour, evening, any

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Время на чтение"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .quarter: "15 минут", .halfHour: "30 минут", .hour: "Час", .evening: "Вечер", .any: "Не важно",
    ]

    var value: ReadNextRequest.Time { ReadNextRequest.Time(rawValue: rawValue) ?? .any }
}

enum ReadNextMoodOption: String, AppEnum {
    case lighter, serious, shorter, continueStarted, series, foreign

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Настроение"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .lighter: "Полегче", .serious: "Посерьёзнее", .shorter: "Покороче",
        .continueStarted: "Продолжить начатое", .series: "Из цикла", .foreign: "На иностранном",
    ]

    var value: ReadNextRequest.Mood? { ReadNextRequest.Mood(rawValue: rawValue) }
}

struct WhatToReadIntent: AppIntent {
    static let title: LocalizedStringResource = "Что почитать"
    static let description = IntentDescription("Подбирает три книги с полки под время и настроение и говорит, почему они.")

    @Parameter(title: "Время") var time: ReadNextTimeOption?
    @Parameter(title: "Настроение") var mood: ReadNextMoodOption?

    static var parameterSummary: some ParameterSummary {
        Summary("Что почитать: \(\.$time), \(\.$mood)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog {
        let answer = await ReadNextAnswer.pick(time: time?.value, mood: mood?.value)
        let text = ReadNextAnswer.dialog(answer.result)
        return .result(value: answer.result.picks.map(\.book.title), dialog: "\(text)")
    }
}

struct ShowReadNextIntent: AppIntent {
    static let title: LocalizedStringResource = "Открыть «Что почитать»"
    static let description = IntentDescription("Открывает подбор книг с полки в приложении.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        ReadNextRouter.shared.showSheet = true
        return .result()
    }
}

struct MacShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: WhatToReadIntent(),
            phrases: ["Что почитать в \(.applicationName)", "Подбери книгу в \(.applicationName)"],
            shortTitle: "Что почитать",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: ShowReadNextIntent(),
            phrases: ["Открой подбор книг в \(.applicationName)"],
            shortTitle: "Подбор книг",
            systemImageName: "books.vertical"
        )
    }
}
