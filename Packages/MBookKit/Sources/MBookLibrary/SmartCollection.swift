import Foundation
import MBookDomain

/// Умная полка (ADR-082): книги по правилам, а не по списку — состав меняется сам.
/// В коде — `SmartCollection`: так её звали до ADR-082, под этим именем она лежит
/// в `smart-collections.json` и в фильтре фокусировки.
public struct SmartCollection: Codable, Hashable, Identifiable, Sendable {
    public enum Status: String, Codable, CaseIterable, Sendable {
        case unread, reading, finished

        public var title: String {
            switch self {
            case .unread: String(localized: "не начата")
            case .reading: String(localized: "читаю")
            case .finished: String(localized: "прочитана")
            }
        }
    }

    /// Что это за чтение: книга, комикс, аудио, статья, фанфик.
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case book, comic, audio, article, fanfic

        public var title: String {
            switch self {
            case .book: String(localized: "книга")
            case .comic: String(localized: "комикс")
            case .audio: String(localized: "аудиокнига")
            case .article: String(localized: "статья")
            case .fanfic: String(localized: "фанфик")
            }
        }

        public static func of(_ book: BookRecord) -> Kind {
            if book.format.isAudio { return .audio }
            if book.isArticle == true || book.feedID != nil { return .article }
            if FocusFilter.isFanfic(book) { return .fanfic }
            if book.isComic { return .comic }
            return .book
        }
    }

    public enum Rule: Codable, Hashable, Sendable {
        case status(Status)
        /// Не открывали столько дней (не открытые ни разу — тоже).
        case notOpenedFor(days: Int)
        case addedWithin(days: Int)
        case ratingAtLeast(Int)
        /// Добавлена по ссылке; если указан сайт — с этого сайта.
        case fromLink(host: String?)
        case author(String)
        case series(String)
        case language(String)
        case format(BookFormat)
        /// Статья с сайта («прочитать позже»).
        case article
        // ADR-082
        case kind(Kind)
        case source(BookSource)
        /// Прочитано меньше или больше стольких процентов.
        case progressBelow(Int)
        case progressAbove(Int)
        /// Лежит в коллекции, имя которой содержит строку: по имени, а не по id — правило
        /// переезжает на другое устройство вместе с полкой.
        case collection(String)
        /// Тег книги (жанры и теги из «Найти сведения», ADR-059).
        case tag(String)
        case hasQuotes
        /// Нашлась новая версия или новые главы источника — ждёт «Обновить».
        case hasUpdate
        case fileSizeAbove(megabytes: Int)
        case fileSizeBelow(megabytes: Int)
        /// Файл выгружен в iCloud (ADR-069).
        case offloaded
        /// Осталось читать меньше стольких часов — по своему темпу (ADR-082).
        case readingTimeBelow(hours: Int)
        /// Полнотекстовый запрос по индексу ADR-051: ответ приходит асинхронно.
        case fullText(String)
        /// Сложность книги на иностранном языке для читателя (ADR-087): по его уровню
        /// и знакомым словам; книги на родном языке не подходят.
        case difficulty(ReadingDifficulty)
        /// Стоит срок «дочитать к» и книга не дочитана (ADR-088).
        case hasDeadline
        /// Бумажная (ADR-119): бумажная книга или книга полки, у которой есть бумажный экземпляр.
        /// Старая версия такое условие не знает и пропускает (`Lossy`).
        case paper

        public var title: String {
            switch self {
            case .status(let status): String(localized: "Статус: \(status.title)")
            case .notOpenedFor(let days): String(localized: "Не открывал \(days) дн.")
            case .addedWithin(let days): String(localized: "Добавлена за \(days) дн.")
            case .ratingAtLeast(let rating): String(localized: "Оценка не ниже \(rating)")
            case .fromLink(let host): host.map { String(localized: "По ссылке с \($0)") } ?? String(localized: "Добавлена по ссылке")
            case .author(let name): String(localized: "Автор: \(name)")
            case .series(let name): String(localized: "Серия: \(name)")
            case .language(let code): String(localized: "Язык: \(code)")
            case .format(let format): String(localized: "Формат: \(format.rawValue.uppercased())")
            case .article: String(localized: "Статья с сайта")
            case .kind(let kind): String(localized: "Тип: \(kind.title)")
            case .source(let source): String(localized: "Источник: \(source.title)")
            case .progressBelow(let percent): String(localized: "Прочитано меньше \(percent) %")
            case .progressAbove(let percent): String(localized: "Прочитано больше \(percent) %")
            case .collection(let name): String(localized: "Коллекция: \(name)")
            case .tag(let tag): String(localized: "Тег: \(tag)")
            case .hasQuotes: String(localized: "Есть цитаты")
            case .hasUpdate: String(localized: "Есть обновление")
            case .fileSizeAbove(let size): String(localized: "Файл больше \(size) МБ")
            case .fileSizeBelow(let size): String(localized: "Файл меньше \(size) МБ")
            case .offloaded: String(localized: "Выгружена в iCloud")
            case .readingTimeBelow(let hours): String(localized: "Читать меньше \(hours) ч")
            case .fullText(let query): String(localized: "В тексте: \(query)")
            case .difficulty(let level): String(localized: "Для меня: \(level.title)")
            case .hasDeadline: String(localized: "С дедлайном")
            case .paper: String(localized: "Бумажная")
            }
        }

        public var condition: Condition {
            switch self {
            case .status: .status
            case .notOpenedFor: .notOpenedFor
            case .addedWithin: .addedWithin
            case .ratingAtLeast: .rating
            case .fromLink: .fromLink
            case .author: .author
            case .series: .series
            case .language: .language
            case .format: .format
            case .article: .kind
            case .kind: .kind
            case .source: .source
            case .progressBelow: .progressBelow
            case .progressAbove: .progressAbove
            case .collection: .collection
            case .tag: .tag
            case .hasQuotes: .hasQuotes
            case .hasUpdate: .hasUpdate
            case .fileSizeAbove: .fileSizeAbove
            case .fileSizeBelow: .fileSizeBelow
            case .offloaded: .offloaded
            case .readingTimeBelow: .readingTime
            case .fullText: .fullText
            case .difficulty: .difficulty
            case .hasDeadline: .deadline
            case .paper: .paper
            }
        }

        /// Без сведений вне записи книги (цитаты, обновления, темп, индекс текста).
        public func matches(_ book: BookRecord, now: Date) -> Bool {
            matches(book, now: now, context: SmartShelfContext())
        }

        public func matches(_ book: BookRecord, now: Date, context: SmartShelfContext) -> Bool {
            switch self {
            case .status(.unread): return book.progression <= 0.001 && !book.isFinished
            case .status(.reading): return book.progression > 0.001 && !book.isFinished
            case .status(.finished): return book.isFinished
            case .notOpenedFor(let days):
                guard let opened = book.openedAt else { return true }
                return now.timeIntervalSince(opened) >= Double(days) * 86400
            case .addedWithin(let days): return now.timeIntervalSince(book.addedAt) <= Double(days) * 86400
            case .ratingAtLeast(let rating): return (book.rating ?? 0) >= rating
            case .fromLink(let host):
                guard let source = book.sourceURL else { return false }
                guard let host, !host.isEmpty else { return true }
                return source.host()?.localizedCaseInsensitiveContains(host) ?? false
            case .author(let name): return book.authors.contains { $0.localizedStandardContains(name) }
            case .series(let name): return book.series?.localizedStandardContains(name) ?? false
            case .language(let code): return book.language?.lowercased().hasPrefix(code.lowercased()) ?? false
            case .format(let format): return book.format == format
            case .article: return book.isArticle == true
            case .kind(let kind): return Kind.of(book) == kind
            case .source(let source): return book.source == source
            case .progressBelow(let percent): return book.progression * 100 < Double(percent) && !book.isFinished
            case .progressAbove(let percent): return book.progression * 100 > Double(percent) || (book.isFinished && percent < 100)
            case .collection(let name):
                let name = name.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return false }
                return context.collectionNames[book.id]?.contains { $0.localizedStandardContains(name) } ?? false
            case .tag(let tag):
                let tag = tag.trimmingCharacters(in: .whitespaces)
                guard !tag.isEmpty else { return false }
                return book.tags?.contains { $0.localizedStandardContains(tag) } ?? false
            case .hasQuotes: return context.quoted?.contains(book.id) ?? false
            case .hasUpdate: return context.updated.contains(book.id)
            case .fileSizeAbove(let size): return book.fileSize > size * 1_048_576
            case .fileSizeBelow(let size): return book.fileSize < size * 1_048_576
            case .offloaded: return book.isOffloaded
            case .readingTimeBelow(let hours):
                guard !book.isFinished, let left = context.reading.hoursLeft(book) else { return false }
                return left < Double(hours)
            case .fullText(let query):
                return context.fullText[SmartShelfContext.key(query)]?.contains(book.id) ?? false
            case .difficulty(let level):
                return context.difficulty[book.id] == level
            case .hasDeadline: return book.deadline != nil && !book.isFinished
            case .paper: return context.paperCopies.contains(book.contentHash)
            }
        }

        /// Бумажная книга (ADR-119) против правила: что знает её запись — статус, автор,
        /// оценка, теги, — как у книги полки; о файле, тексте и цитатах — не выполняется.
        public func matches(paper: PaperBook, now: Date) -> Bool {
            var record = paper.placeholderRecord
            record.openedAt = paper.pageUpdatedAt
            switch self {
            case .paper: return true
            case .kind(let kind): return kind == .book
            case .status, .notOpenedFor, .addedWithin, .ratingAtLeast, .author, .series, .language, .tag,
                 .progressBelow, .progressAbove:
                return matches(record, now: now)
            case .fromLink, .format, .article, .source, .collection, .hasQuotes, .hasUpdate, .fileSizeAbove, .fileSizeBelow,
                 .offloaded, .readingTimeBelow, .fullText, .difficulty, .hasDeadline:
                return false
            }
        }
    }

    /// Вид условия — для пикера в редакторе: у каждого своё значение по умолчанию.
    public enum Condition: String, CaseIterable, Identifiable, Sendable {
        case kind, source, status, progressBelow, progressAbove, notOpenedFor, addedWithin, rating
        case author, series, collection, tag, language, format, fromLink
        case hasQuotes, hasUpdate, fileSizeAbove, fileSizeBelow, offloaded, readingTime, fullText, difficulty, deadline
        case paper

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .kind: String(localized: "Тип")
            case .source: String(localized: "Источник")
            case .status: String(localized: "Статус")
            case .progressBelow: String(localized: "Прочитано меньше")
            case .progressAbove: String(localized: "Прочитано больше")
            case .notOpenedFor: String(localized: "Давно не открывал")
            case .addedWithin: String(localized: "Недавно добавлена")
            case .rating: String(localized: "Оценка")
            case .author: String(localized: "Автор")
            case .series: String(localized: "Серия")
            case .collection: String(localized: "Коллекция")
            case .tag: String(localized: "Тег")
            case .language: String(localized: "Язык")
            case .format: String(localized: "Формат")
            case .fromLink: String(localized: "По ссылке")
            case .hasQuotes: String(localized: "Есть цитаты")
            case .hasUpdate: String(localized: "Есть обновление")
            case .fileSizeAbove: String(localized: "Файл больше")
            case .fileSizeBelow: String(localized: "Файл меньше")
            case .offloaded: String(localized: "Выгружена в iCloud")
            case .readingTime: String(localized: "Короткая по темпу")
            case .fullText: String(localized: "Слова в тексте")
            case .difficulty: String(localized: "По сложности для меня")
            case .deadline: String(localized: "С дедлайном")
            case .paper: String(localized: "Бумажная")
            }
        }

        public var defaultRule: Rule {
            switch self {
            case .kind: .kind(.book)
            case .source: .source(.file)
            case .status: .status(.reading)
            case .progressBelow: .progressBelow(50)
            case .progressAbove: .progressAbove(50)
            case .notOpenedFor: .notOpenedFor(days: 30)
            case .addedWithin: .addedWithin(days: 7)
            case .rating: .ratingAtLeast(4)
            case .author: .author("")
            case .series: .series("")
            case .collection: .collection("")
            case .tag: .tag("")
            case .language: .language("ru")
            case .format: .format(.epub)
            case .fromLink: .fromLink(host: nil)
            case .hasQuotes: .hasQuotes
            case .hasUpdate: .hasUpdate
            case .fileSizeAbove: .fileSizeAbove(megabytes: 50)
            case .fileSizeBelow: .fileSizeBelow(megabytes: 5)
            case .offloaded: .offloaded
            case .readingTime: .readingTimeBelow(hours: 2)
            case .fullText: .fullText("")
            case .difficulty: .difficulty(.fit)
            case .deadline: .hasDeadline
            case .paper: .paper
            }
        }
    }

    public let id: UUID
    public var name: String
    /// Значок SF Symbols; nil — общий значок умных полок.
    public var icon: String?
    public var rules: [Rule]
    /// Все правила сразу или хотя бы одно.
    public var matchAll: Bool
    /// Свой порядок полки; nil — как выбран на полке.
    public var sort: Shelf.Sort?
    /// Для синхронизации (ADR-027): порядок в списке и «свежая правка побеждает».
    /// У полок до ADR-082 их нет.
    public var createdAt: Date?
    public var updatedAt: Date?

    public init(
        id: UUID = UUID(), name: String, icon: String? = nil, rules: [Rule], matchAll: Bool = true,
        sort: Shelf.Sort? = nil, createdAt: Date? = nil, updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.rules = rules
        self.matchAll = matchAll
        self.sort = sort
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Значок, если свой не выбран: отличает умную полку от коллекции (`rectangle.stack`).
    public static let defaultIcon = "gearshape.2"
    public var symbol: String { icon ?? Self.defaultIcon }

    /// Значки на выбор в редакторе.
    public static let icons = [
        "gearshape.2", "sparkles", "hourglass", "clock", "bolt", "flame", "star", "heart", "bell",
        "bookmark", "text.book.closed", "headphones", "newspaper", "globe", "quote.bubble", "leaf",
        "moon", "tray.full", "magnifyingglass", "icloud", "calendar", "books.vertical",
    ]

    public func matches(_ book: BookRecord, now: Date = Date()) -> Bool {
        matches(book, now: now, context: SmartShelfContext())
    }

    public func matches(_ book: BookRecord, now: Date = Date(), context: SmartShelfContext) -> Bool {
        guard !rules.isEmpty else { return false }
        return matchAll
            ? rules.allSatisfy { $0.matches(book, now: now, context: context) }
            : rules.contains { $0.matches(book, now: now, context: context) }
    }

    /// Бумажные книги, подходящие под полку (ADR-119): показываются отдельным блоком.
    public func matches(paper: PaperBook, now: Date = Date()) -> Bool {
        guard !rules.isEmpty else { return false }
        return matchAll
            ? rules.allSatisfy { $0.matches(paper: paper, now: now) }
            : rules.contains { $0.matches(paper: paper, now: now) }
    }

    public func paperBooks(_ items: [PaperBook], now: Date = Date()) -> [PaperBook] {
        items.filter { matches(paper: $0, now: now) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Книги полки в её порядке (свой или заданный).
    public func books(_ books: [BookRecord], sort fallback: Shelf.Sort, now: Date = Date(), context: SmartShelfContext) -> [BookRecord] {
        Shelf.arrange(books, sort: sort ?? fallback, filter: .smart(id), smart: [self], now: now, context: context)
    }

    /// Что нужно посчитать вне записей книг, прежде чем правила дадут ответ.
    public var needsQuotes: Bool { rules.contains(.hasQuotes) }
    public var needsReading: Bool { rules.contains { $0.condition == .readingTime } }
    public var needsDifficulty: Bool { rules.contains { $0.condition == .difficulty } }
    public var fullTextQueries: [String] {
        rules.compactMap {
            guard case .fullText(let query) = $0 else { return nil }
            let key = SmartShelfContext.key(query)
            return key.isEmpty ? nil : key
        }
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, rules, matchAll, sort, createdAt, updatedAt
    }

    /// Терпимо к будущим версиям: условие, которого эта версия не знает, пропускается,
    /// незнакомый порядок — как на полке. Иначе одна новая полка с другого устройства
    /// сломала бы чтение всего файла синхронизации.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        icon = try container.decodeIfPresent(String.self, forKey: .icon)
        rules = try container.decode([Lossy<Rule>].self, forKey: .rules).compactMap(\.value)
        matchAll = try container.decodeIfPresent(Bool.self, forKey: .matchAll) ?? true
        sort = (try? container.decodeIfPresent(Shelf.Sort.self, forKey: .sort)) ?? nil
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(icon, forKey: .icon)
        try container.encode(rules, forKey: .rules)
        try container.encode(matchAll, forKey: .matchAll)
        try container.encodeIfPresent(sort, forKey: .sort)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }

    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }

    // MARK: - Шаблоны

    /// «Статьи»: появляется сама, когда сохраняют первую статью. Id постоянный —
    /// созданная на двух устройствах, после синхронизации она одна.
    public static let articles = SmartCollection(
        id: UUID(uuidString: "5A3B1E2C-0A7F-4F3E-9C1D-A47C1E5B0082")!,
        name: String(localized: "Статьи"), icon: "newspaper", rules: [.article]
    )

    /// С чего начать: самые частые подборки. В редакторе шаблон копируется в новую полку.
    public static let presets: [SmartCollection] = [
        SmartCollection(name: String(localized: "Брошенные"), icon: "hourglass",
                        rules: [.status(.reading), .notOpenedFor(days: 30)], sort: .recent),
        SmartCollection(name: String(localized: "Фанфики в процессе"), icon: "text.book.closed",
                        rules: [.kind(.fanfic), .status(.reading)], sort: .recent),
        SmartCollection(name: String(localized: "Комиксы с новыми главами"), icon: "bell",
                        rules: [.kind(.comic), .hasUpdate]),
        SmartCollection(name: String(localized: "Короткие"), icon: "bolt",
                        rules: [.readingTimeBelow(hours: 2)]),
        SmartCollection(name: String(localized: "Добавлено за неделю"), icon: "sparkles",
                        rules: [.addedWithin(days: 7)], sort: .added),
        SmartCollection(name: String(localized: "Любимые"), icon: "heart", rules: [.ratingAtLeast(5)]),
        SmartCollection(name: String(localized: "Фанфики"), icon: "text.book.closed", rules: [.kind(.fanfic)]),
        SmartCollection(name: "AO3", icon: "globe", rules: [.source(.ao3)]),
        SmartCollection(name: String(localized: "С дедлайном"), icon: "calendar", rules: [.hasDeadline]),
        SmartCollection(name: String(localized: "На бумаге"), icon: "books.vertical", rules: [.paper]),
        SmartCollection.articles,
    ]

    /// Подпись шаблона в редакторе: что именно он отбирает.
    public var summary: String {
        rules.map(\.title).joined(separator: matchAll ? " · " : String(localized: " или "))
    }
}

/// Откуда книга на полке — для условия «Источник» (ADR-082).
public enum BookSource: String, Codable, CaseIterable, Sendable {
    /// Из файлов, «Поделиться», Wi-Fi, Calibre, папки «Входящие».
    case file
    /// Из каталога OPDS.
    case catalog
    case ao3
    case ficbook
    /// Из источника по правилам (главы комиксов и др., ADR-075).
    case rules
    /// Статьи и выпуски лент RSS/Atom.
    case article
    /// По ссылке с другого сайта.
    case link

    public var title: String {
        switch self {
        case .file: String(localized: "файл")
        case .catalog: String(localized: "каталог OPDS")
        case .ao3: "AO3"
        case .ficbook: String(localized: "Книга фанфиков")
        case .rules: String(localized: "источник по правилам")
        case .article: String(localized: "статьи и ленты")
        case .link: String(localized: "ссылка")
        }
    }
}

extension BookRecord {
    /// Откуда книга: каталог и правила отмечаются при скачивании (`origin`), остальное
    /// видно по записи. Книги из каталога и по правилам, скачанные до ADR-082, — «ссылка» или «файл».
    public var source: BookSource {
        if isArticle == true || feedID != nil { return .article }
        if let origin { return origin }
        guard let host = sourceURL?.host()?.lowercased() else { return .file }
        if host.contains("archiveofourown") || host.hasSuffix("ao3.org") { return .ao3 }
        if host.contains("ficbook") { return .ficbook }
        return .link
    }
}
