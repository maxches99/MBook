import AppIntents
import MBookLibrary
import MBookSharedUI

// Команды и Siri: открыть книгу, читать вслух с таймером, спросить, сколько
// прочитано сегодня. Выполняются в процессе приложения.

/// Книга полки — для «Открой книгу…» и выбора в Командах.
struct BookEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Книга"
    static let defaultQuery = BookQuery()

    let id: UUID
    let title: String
    let author: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(author)")
    }

    init(_ record: BookRecord) {
        id = record.id
        title = record.title
        author = record.authorLine
    }
}

struct BookQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [BookEntity] {
        await LibraryStore().books().filter { identifiers.contains($0.id) }.map(BookEntity.init)
    }

    func entities(matching string: String) async throws -> [BookEntity] {
        await LibraryStore().books()
            .filter { $0.title.localizedStandardContains(string) || $0.authorLine.localizedStandardContains(string) }
            .map(BookEntity.init)
    }

    func suggestedEntities() async throws -> [BookEntity] {
        Array(await LibraryStore().books().prefix(10)).map(BookEntity.init)
    }
}

/// Последняя книга — та, что открывали последней.
private func lastBook() async -> BookRecord? {
    await LibraryStore().books().max { ($0.openedAt ?? .distantPast) < ($1.openedAt ?? .distantPast) }
}

struct OpenLastBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Продолжить чтение"
    static let description = IntentDescription("Открывает книгу, которую вы читали последней, на том же месте.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let book = await lastBook() else { return .result(dialog: "На полке пока нет книг.") }
        IntentRouter.shared.openBook = book.id
        return .result(dialog: "Открываю «\(book.title)».")
    }
}

struct OpenBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Открыть книгу"
    static let openAppWhenRun = true

    @Parameter(title: "Книга") var book: BookEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentRouter.shared.openBook = book.id
        return .result()
    }
}

struct ReadAloudIntent: AppIntent {
    static let title: LocalizedStringResource = "Читать вслух"
    static let description = IntentDescription("Открывает последнюю книгу и читает вслух — если нужно, с таймером сна.")
    static let openAppWhenRun = true

    @Parameter(title: "Минут", description: "Через сколько минут остановиться. Пусто — без таймера.", inclusiveRange: (1, 180))
    var minutes: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("Читать вслух \(\.$minutes) минут")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let book = await lastBook() else { return .result(dialog: "На полке пока нет книг.") }
        IntentRouter.shared.readAloudMinutes = minutes ?? 0
        IntentRouter.shared.openBook = book.id
        if let minutes { return .result(dialog: "Читаю «\(book.title)», остановлюсь через \(minutes) мин.") }
        return .result(dialog: "Читаю «\(book.title)».")
    }
}

struct TodayReadingIntent: AppIntent {
    static let title: LocalizedStringResource = "Сколько я прочитал сегодня"
    static let description = IntentDescription("Минуты чтения сегодня, цель на день и серия дней.")

    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let sessions = await LibraryStore().readingSessions()
        let now = Date()
        let seconds = ReadingStats.days(sessions, count: 1, now: now).first?.seconds ?? 0
        let minutes = Int(seconds / 60)
        let goal = await MainActor.run { WidgetPublisher.goalMinutes }
        let streak = ReadingStats.streak(sessions, now: now)
        var text = minutes == 0 ? "Сегодня вы ещё не читали." : "Сегодня — \(minutes) мин из \(goal)."
        if minutes >= goal { text += " Цель выполнена." }
        if streak > 1 { text += " Серия: \(streak) дн. подряд." }
        return .result(value: minutes, dialog: "\(text)")
    }
}

struct MBookShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenLastBookIntent(),
            phrases: ["Продолжить чтение в \(.applicationName)", "Открой последнюю книгу в \(.applicationName)"],
            shortTitle: "Продолжить чтение",
            systemImageName: "book"
        )
        AppShortcut(
            intent: OpenBookIntent(),
            phrases: ["Открой \(\.$book) в \(.applicationName)"],
            shortTitle: "Открыть книгу",
            systemImageName: "books.vertical"
        )
        AppShortcut(
            intent: ReadAloudIntent(),
            phrases: ["Почитай вслух в \(.applicationName)", "Читай книгу вслух в \(.applicationName)"],
            shortTitle: "Читать вслух",
            systemImageName: "speaker.wave.2"
        )
        AppShortcut(
            intent: TodayReadingIntent(),
            phrases: ["Сколько я прочитал сегодня в \(.applicationName)"],
            shortTitle: "Чтение сегодня",
            systemImageName: "chart.bar"
        )
    }
}
