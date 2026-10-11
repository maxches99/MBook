import Foundation
import MBookTypeset
import Observation

/// Фильтр режима фокусировки (ADR-066): что показывать на полке и что приглушать,
/// пока включён системный Focus, например «Чтение». Только представление: книги,
/// записи и подписки не удаляются и не прячутся навсегда — выйдя из фокуса, полка
/// выглядит как прежде.
public struct FocusFilter: Codable, Hashable, Sendable {
    /// Какую полку показывать вместо всей библиотеки.
    public enum Target: Codable, Hashable, Sendable {
        case collection(UUID)
        case smart(UUID)
    }

    /// Чьи уведомления приглушать: баннера и звука нет, в списке уведомлений они остаются.
    public enum Notice: String, Codable, CaseIterable, Hashable, Sendable {
        case bookUpdates, subscriptions, inbox

        public var title: String {
            switch self {
            case .bookUpdates: String(localized: "Обновления книг")
            case .subscriptions: String(localized: "Подписки на каталоги")
            case .inbox: String(localized: "Входящие")
            }
        }
    }

    public var shelf: Target?
    public var hideArticles: Bool
    public var hideFanfics: Bool
    /// Книги, скачанные по ссылке или из каталога: у них есть адрес источника.
    public var hideDownloads: Bool
    public var mutedNotices: Set<Notice>
    /// Тёмная тема читалки и приложения, пока идёт фокус.
    public var forceDark: Bool
    /// Тёплый оттенок страницы, 0 — не менять.
    public var warmth: Double

    public init(
        shelf: Target? = nil,
        hideArticles: Bool = false,
        hideFanfics: Bool = false,
        hideDownloads: Bool = false,
        mutedNotices: Set<Notice> = [],
        forceDark: Bool = false,
        warmth: Double = 0
    ) {
        self.shelf = shelf
        self.hideArticles = hideArticles
        self.hideFanfics = hideFanfics
        self.hideDownloads = hideDownloads
        self.mutedNotices = mutedNotices
        self.forceDark = forceDark
        self.warmth = min(max(warmth, 0), 1)
    }

    /// Фильтр ничего не меняет.
    public var isNeutral: Bool { self == FocusFilter() }

    /// Фанфик: страница источника — фикбук или AO3.
    public static func isFanfic(_ book: BookRecord) -> Bool {
        guard let host = book.sourceURL?.host()?.lowercased() else { return false }
        return host.contains("ficbook") || host.contains("archiveofourown") || host.hasSuffix("ao3.org")
    }

    /// Скрыта ли книга отбором «статьи, фанфики, загрузки» (полка — отдельно).
    public func hides(_ book: BookRecord) -> Bool {
        if hideArticles, book.isArticle == true { return true }
        if hideFanfics, Self.isFanfic(book) { return true }
        if hideDownloads, book.sourceURL != nil { return true }
        return false
    }

    /// Книги для показа: без скрытых. Порядок сохраняется. Это представление —
    /// данные на месте.
    public func apply(to books: [BookRecord]) -> [BookRecord] {
        books.filter { !hides($0) }
    }

    /// Отбор полки: если читатель ничего не выбрал сам (вся библиотека), а фокус
    /// назвал полку — она. Выбранное вручную не трогаем. Исчезнувшая полка — вся библиотека.
    public func filter(_ current: Shelf.Filter, collections: [BookCollection], smart: [SmartCollection]) -> Shelf.Filter {
        guard current == .all, let shelf else { return current }
        switch shelf {
        case .collection(let id): return collections.contains { $0.id == id } ? .collection(id) : .all
        case .smart(let id): return smart.contains { $0.id == id } ? .smart(id) : .all
        }
    }

    /// Полка целиком: отбор фокуса, затем порядок и поиск, как обычно.
    public func arrange(
        _ books: [BookRecord],
        sort: Shelf.Sort,
        filter current: Shelf.Filter = .all,
        query: String = "",
        collections: [BookCollection] = [],
        smart: [SmartCollection] = [],
        now: Date = Date(),
        context: SmartShelfContext = SmartShelfContext()
    ) -> [BookRecord] {
        Shelf.arrange(
            apply(to: books), sort: sort,
            filter: filter(current, collections: collections, smart: smart),
            query: query, collections: collections, smart: smart, now: now, context: context
        )
    }

    public func mutes(_ notice: Notice) -> Bool { mutedNotices.contains(notice) }
}

/// Состояние фильтра в общем контейнере App Group — как снимок виджетов: намерение
/// системы пишет сюда, приложение читает при запуске и при смене. Нет файла — фокус
/// не включён, всё как обычно.
public enum FocusFilterStore {
    public static let didChange = Notification.Name("MBookFocusFilterDidChange")

    public static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedInbox.groupID)?
            .appendingPathComponent("Focus", isDirectory: true)
    }

    public static func load(from directory: URL? = directory) -> FocusFilter? {
        guard let directory, let data = try? Data(contentsOf: directory.appendingPathComponent("filter.json")),
              let filter = try? JSONDecoder().decode(FocusFilter.self, from: data), !filter.isNeutral
        else { return nil }
        return filter
    }

    /// Записать (nil — фокус выключен). Возвращает, изменилось ли состояние.
    @discardableResult
    public static func save(_ filter: FocusFilter?, to directory: URL? = directory) -> Bool {
        guard let directory else { return false }
        let old = load(from: directory)
        let new = filter.flatMap { $0.isNeutral ? nil : $0 }
        let url = directory.appendingPathComponent("filter.json")
        if let new {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(new), (try? data.write(to: url, options: .atomic)) != nil else { return false }
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        return old != new
    }
}

extension ReaderSettings {
    /// Настройки страницы в фокусе: тёмная ночная тема и тёплый оттенок, если так
    /// выбрано. Вёрстка не меняется, сохранённые настройки — тоже.
    public func focused(by filter: FocusFilter?) -> ReaderSettings {
        guard let filter else { return self }
        var copy = self
        if filter.forceDark { copy.theme = nightTheme }
        if filter.warmth > 0 { copy.warmth = max(copy.warmth, filter.warmth) }
        return copy
    }
}

/// Текущее состояние фокуса для интерфейса: читается из общего контейнера при запуске,
/// при выходе на передний план и когда его меняет намерение системы.
@MainActor
@Observable
public final class FocusFilterState {
    public static let shared = FocusFilterState()

    public private(set) var filter: FocusFilter?
    @ObservationIgnored private var observer: NSObjectProtocol?

    public init() {
        filter = FocusFilterStore.load()
        observer = NotificationCenter.default.addObserver(forName: FocusFilterStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    public func reload() {
        let loaded = FocusFilterStore.load()
        if loaded != filter { filter = loaded }
    }

    /// Намерение системы: записать в контейнер и обновить интерфейс.
    public func set(_ new: FocusFilter?) {
        FocusFilterStore.save(new)
        reload()
    }
}
