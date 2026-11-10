import AppIntents
import MBookLibrary
import MBookSharedUI

// «Что почитать» (ADR-121) для Siri и Команд: ответ фразой и книгами — или лист в приложении.
// Тот же подбор, что на полке; время и настроение не заданы — последний выбор на устройстве.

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
    func perform() async throws -> some IntentResult & ReturnsValue<[BookEntity]> & ProvidesDialog {
        let answer = await ReadNextAnswer.pick(time: time?.value, mood: mood?.value)
        let text = ReadNextAnswer.dialog(answer.result)
        return .result(value: answer.result.picks.map { BookEntity($0.book) }, dialog: "\(text)")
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
