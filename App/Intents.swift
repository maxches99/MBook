import AppIntents
import MBookLibrary
import MBookReader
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

// MARK: - Отметить момент (ADR-117)

/// Закладка на звучащем предложении аудиокниги или чтения вслух — без открытия
/// приложения: Siri, кнопка действия, Команды. По настройке следом — диктовка
/// заметки; готовый текст из Команд встаёт заметкой без диктовки.
struct MarkMomentIntent: AppIntent {
    static let title: LocalizedStringResource = "Отметить момент"
    static let description = IntentDescription("Закладка на том, что сейчас звучит, и заметка к ней голосом.")
    static let openAppWhenRun = false

    @Parameter(title: "Заметка", description: "Готовый текст заметки. Пусто — по настройке: только закладка или диктовка.")
    var note: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = await MomentCenter.shared.mark(source: .intent, note: note)
        if result.failed { return .result(dialog: "\(result.message ?? String(localized: "Не получилось поставить закладку."))") }
        if MomentCenter.shared.isDictating { return .result(dialog: "Закладка поставлена. Заметку — после сигнала.") }
        return .result(dialog: "Закладка: «\(result.preview)».")
    }
}

// MARK: - Умные полки (ADR-082)

/// Умная полка — для «Открыть умную полку» в Командах и Siri.
struct SmartShelfEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Умная полка"
    static let defaultQuery = SmartShelfQuery()

    let id: UUID
    let name: String
    let icon: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: icon))
    }

    init(_ shelf: SmartCollection) {
        id = shelf.id
        name = shelf.name
        icon = shelf.symbol
    }

    static func all() async -> [SmartShelfEntity] {
        await LibraryStore().smartCollections().map(SmartShelfEntity.init)
    }
}

struct SmartShelfQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [SmartShelfEntity] {
        await SmartShelfEntity.all().filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [SmartShelfEntity] {
        await SmartShelfEntity.all().filter { $0.name.localizedStandardContains(string) }
    }

    func suggestedEntities() async throws -> [SmartShelfEntity] { await SmartShelfEntity.all() }
}

struct OpenSmartShelfIntent: AppIntent {
    static let title: LocalizedStringResource = "Открыть умную полку"
    static let description = IntentDescription("Показывает полку с книгами, которые подходят под её условия.")
    static let openAppWhenRun = true

    @Parameter(title: "Полка") var shelf: SmartShelfEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentRouter.shared.openSmartShelf = shelf.id
        return .result()
    }
}

// MARK: - Режим фокусировки (ADR-066)

/// Полка для фильтра фокуса: своя коллекция или умная.
struct FocusShelfEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Полка"
    static let defaultQuery = FocusShelfQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    var target: FocusFilter.Target? {
        let parts = id.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let uuid = UUID(uuidString: String(parts[1])) else { return nil }
        return parts[0] == "c" ? .collection(uuid) : .smart(uuid)
    }

    static func all() async -> [FocusShelfEntity] {
        let store = LibraryStore()
        let collections = await store.collections().map { FocusShelfEntity(id: "c:\($0.id.uuidString)", name: $0.name) }
        let smart = await store.smartCollections().map { FocusShelfEntity(id: "s:\($0.id.uuidString)", name: $0.name) }
        return collections + smart
    }
}

struct FocusShelfQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [FocusShelfEntity] {
        await FocusShelfEntity.all().filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [FocusShelfEntity] {
        await FocusShelfEntity.all().filter { $0.name.localizedStandardContains(string) }
    }

    func suggestedEntities() async throws -> [FocusShelfEntity] { await FocusShelfEntity.all() }
}

/// Фильтр в настройках Focus («Чтение» и др.): какую полку показать, что скрыть,
/// какие уведомления приглушить, включить ли тёмную тему и тёплый оттенок. Система
/// вызывает `perform` при включении и выключении фокуса; приложение читает результат
/// из общего контейнера ещё и при запуске.
struct MBookFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Полка и уведомления MBook"
    static let description = IntentDescription("Какие книги показывать и что приглушать, пока включён этот режим фокусировки.")

    @Parameter(title: "Полка", description: "Показывать только эту коллекцию. Пусто — вся библиотека.")
    var shelf: FocusShelfEntity?

    @Parameter(title: "Скрыть статьи", default: false) var hideArticles: Bool
    @Parameter(title: "Скрыть фанфики", default: false) var hideFanfics: Bool
    @Parameter(title: "Скрыть загрузки", default: false) var hideDownloads: Bool
    @Parameter(title: "Приглушить обновления книг", default: false) var muteUpdates: Bool
    @Parameter(title: "Приглушить подписки", default: false) var muteSubscriptions: Bool
    @Parameter(title: "Приглушить «Входящие»", default: false) var muteInbox: Bool
    @Parameter(title: "Тёмная тема", default: false) var darkTheme: Bool
    @Parameter(title: "Тёплый оттенок", default: false) var warmTint: Bool

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "Фильтр MBook", subtitle: shelf.map { "\($0.name)" } ?? "Вся библиотека")
    }

    var filter: FocusFilter {
        var muted: Set<FocusFilter.Notice> = []
        if muteUpdates { muted.insert(.bookUpdates) }
        if muteSubscriptions { muted.insert(.subscriptions) }
        if muteInbox { muted.insert(.inbox) }
        return FocusFilter(
            shelf: shelf?.target, hideArticles: hideArticles, hideFanfics: hideFanfics, hideDownloads: hideDownloads,
            mutedNotices: muted, forceDark: darkTheme, warmth: warmTint ? 0.5 : 0
        )
    }

    /// При запуске и выходе на передний план: спросить систему, какой фильтр действует
    /// сейчас; если фокус не включён — вернуть всё как было.
    @MainActor
    static func refresh() async {
        let old = FocusFilterState.shared.filter
        if let active = try? await MBookFocusFilter.current {
            FocusFilterState.shared.set(active.filter)
        } else {
            FocusFilterState.shared.set(nil)
        }
        WidgetPublisher.focusDidChange(from: old, to: FocusFilterState.shared.filter)
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Выключение фокуса приходит с настройками «по умолчанию» — пустой фильтр,
        // и он же стирает состояние: полка возвращается как была.
        let old = FocusFilterState.shared.filter
        FocusFilterState.shared.set(filter)
        // Виджеты чтения сами выбирают книгу под фильтр (ADR-080).
        WidgetPublisher.focusDidChange(from: old, to: FocusFilterState.shared.filter)
        return .result()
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
        AppShortcut(
            intent: MarkMomentIntent(),
            phrases: ["Отметь момент в \(.applicationName)", "Закладка в \(.applicationName)",
                      "Заметка голосом в \(.applicationName)"],
            shortTitle: "Отметить момент",
            systemImageName: "bookmark"
        )
        AppShortcut(
            intent: OpenSmartShelfIntent(),
            phrases: ["Открой умную полку в \(.applicationName)", "Открой полку \(\.$shelf) в \(.applicationName)"],
            shortTitle: "Умная полка",
            systemImageName: "gearshape.2"
        )
        // «Что почитать» (ADR-121): ответ фразой, без открытия приложения.
        AppShortcut(
            intent: WhatToReadIntent(),
            phrases: ["Что почитать в \(.applicationName)", "Подбери книгу в \(.applicationName)"],
            shortTitle: "Что почитать",
            systemImageName: "sparkles"
        )
    }
}
