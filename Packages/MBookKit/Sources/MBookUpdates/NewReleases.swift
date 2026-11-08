import Foundation
import MBookLibrary
import MBookOPDS

// Новинки любимых авторов и продолжения циклов (ADR-116): модели. Что отслеживать —
// `ReleaseTargets`, сопоставление и расписание — `ReleaseMatching`, сеть — `ReleaseChecker`,
// хранение — `ReleaseWatchStore`.

/// Что искать: только продолжения циклов или ещё и новые книги авторов.
/// «Хочу прочитать» ищется в обоих случаях.
public enum ReleaseScope: String, CaseIterable, Codable, Identifiable, Sendable {
    case series
    case seriesAndAuthors

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .series: String(localized: "Только циклы")
        case .seriesAndAuthors: String(localized: "Циклы и авторы")
        }
    }

    public var includesAuthors: Bool { self == .seriesAndAuthors }
}

/// Явный выбор об авторе: «Следить за автором» или «Не следить». Без записи — решает
/// полка (`ReleaseTargets.authorRule`). Синхронизируется профилем по `id` с метками
/// удаления (ADR-074): удалённая запись — «как решит полка».
public struct FollowedAuthor: Codable, Hashable, Identifiable, Sendable {
    /// `AuthorName.key` — одинаковый для «Лукьяненко, Сергей» и «Сергей Лукьяненко».
    public var id: String
    public var name: String
    public var isFollowed: Bool
    public var modifiedAt: Date

    public init(name: String, isFollowed: Bool, at date: Date = Date()) {
        id = AuthorName(name).key
        self.name = name
        self.isFollowed = isFollowed
        modifiedAt = date
    }
}

/// Отметки находок, общие для устройств: что скрыли и о чём уже уведомили. Ключ —
/// `ReleaseFinding.id`. Слияние — объединение по максимуму дат, как у отметок
/// подписок (`SubscriptionMarks`): коммутативно и идемпотентно.
public struct ReleaseMarks: Codable, Hashable, Sendable {
    public var hidden: [String: Date] = [:]
    public var announced: [String: Date] = [:]

    public static let limit = 3000

    public init(hidden: [String: Date] = [:], announced: [String: Date] = [:]) {
        self.hidden = hidden
        self.announced = announced
    }

    public var isEmpty: Bool { hidden.isEmpty && announced.isEmpty }

    public static func merged(_ a: ReleaseMarks, _ b: ReleaseMarks) -> ReleaseMarks {
        ReleaseMarks(hidden: union(a.hidden, b.hidden), announced: union(a.announced, b.announced))
    }

    static func union(_ a: [String: Date], _ b: [String: Date]) -> [String: Date] {
        var result = a
        for (key, date) in b { result[key] = max(date, result[key] ?? date) }
        guard result.count > limit else { return result }
        let kept = result.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    public mutating func hide(_ keys: [String], at date: Date) {
        hidden = Self.union(hidden, Dictionary(keys.map { ($0, date) }, uniquingKeysWith: max))
    }

    public mutating func announce(_ keys: [String], at date: Date) {
        announced = Self.union(announced, Dictionary(keys.map { ($0, date) }, uniquingKeysWith: max))
    }
}

/// Почему книга в списке «Новое для вас».
public enum ReleaseReason: Codable, Hashable, Sendable {
    /// Следующая в цикле: номер и, если известен, сколько в цикле книг.
    case nextInSeries(series: String, index: Int, total: Int?)
    /// Новая книга автора, которого вы читаете.
    case newByAuthor(author: String, year: Int?)
    /// Книга из «Хочу прочитать» появилась в каталоге.
    case wishlist

    /// Порядок разделов: циклы, авторы, «Хочу прочитать».
    public var rank: Int {
        switch self {
        case .nextInSeries: 0
        case .newByAuthor: 1
        case .wishlist: 2
        }
    }

    /// Строка причины: «4-я книга цикла „Дозоры“ (из 7)», «Новая книга автора · 2025».
    public var text: String {
        switch self {
        case .nextInSeries(let series, let index, let total):
            if let total { return String(localized: "\(index)-я книга цикла «\(series)» (всего \(total))") }
            return String(localized: "\(index)-я книга цикла «\(series)»")
        case .newByAuthor(let author, let year):
            if let year { return String(localized: "Новая книга автора \(author) · \(String(year))") }
            return String(localized: "Новая книга автора \(author)")
        case .wishlist:
            return String(localized: "Из «Хочу прочитать»")
        }
    }
}

/// Откуда скачать находку: каталог, ссылка и формат. Лучший формат — первым
/// (порядок `FederatedSearch.Merged.offers`).
public struct ReleaseOffer: Codable, Hashable, Identifiable, Sendable {
    public var catalog: OPDSCatalog
    public var url: URL
    /// «EPUB», «FB2.ZIP», «FB2».
    public var format: String
    /// Название, как в каталоге, — для очереди загрузок.
    public var title: String

    public init(catalog: OPDSCatalog, url: URL, format: String, title: String) {
        self.catalog = catalog
        self.url = url
        self.format = format
        self.title = title
    }

    public var id: String { url.absoluteString }
}

/// Находка: книга, которой нет на полке, есть в каталоге, и почему она вам.
public struct ReleaseFinding: Codable, Hashable, Identifiable, Sendable {
    /// `ReleaseMatching.key` — название без приписок, том и фамилия: по нему скрытое и
    /// уведомлённое узнаются на всех устройствах.
    public var id: String
    public var title: String
    public var authors: [String]
    public var reasons: [ReleaseReason]
    public var offers: [ReleaseOffer]
    /// Когда нашли впервые.
    public var foundAt: Date
    /// Когда находилась последний раз: давно не находившееся уходит из списка.
    public var seenAt: Date?
    /// Страница книги на FantLab — если нашли через неё.
    public var link: URL?

    public init(id: String, title: String, authors: [String], reasons: [ReleaseReason], offers: [ReleaseOffer],
                foundAt: Date, link: URL? = nil) {
        self.id = id
        self.title = title
        self.authors = authors
        self.reasons = reasons
        self.offers = offers
        self.foundAt = foundAt
        self.link = link
    }

    public var primaryReason: ReleaseReason { reasons.min { $0.rank < $1.rank } ?? .wishlist }

    public var authorLine: String {
        authors.isEmpty ? String(localized: "Автор неизвестен") : authors.joined(separator: ", ")
    }

    /// «„Флибуста“ (FB2)», «„Флибуста“ (FB2), „Calibre“ (EPUB)».
    public var catalogLine: String {
        var seen = Set<UUID>()
        return offers.filter { seen.insert($0.catalog.id).inserted }
            .map { offer in String(localized: "«\(offer.catalog.title)» (\(offer.format))") }
            .joined(separator: ", ")
    }

    /// Строка уведомления: «Вышла 4-я книга цикла „Дозоры“ — есть в каталоге „Флибуста“ (FB2)».
    public var noticeLine: String {
        let place = catalogLine
        switch primaryReason {
        case .nextInSeries(let series, let index, _):
            return String(localized: "Вышла \(index)-я книга цикла «\(series)»: «\(title)» — есть в каталоге \(place)")
        case .newByAuthor(let author, _):
            return String(localized: "Новая книга автора \(author): «\(title)» — есть в каталоге \(place)")
        case .wishlist:
            return String(localized: "«\(title)» из «Хочу прочитать» появилась в каталоге \(place)")
        }
    }
}

/// Своё у устройства: когда и что проверяли, кто есть кто на FantLab, что из
/// библиографий уже видели. Не синхронизируется — каждое устройство проверяет само,
/// а не повторять уведомления помогают общие `ReleaseMarks`.
public struct ReleaseCheckState: Codable, Hashable, Sendable {
    /// Последний полный проход: все цели проверены.
    public var completedAt: Date?
    /// Последний проход вообще — в том числе прерванный сроком.
    public var ranAt: Date?
    /// Цель → когда её проверяли.
    public var checked: [String: Date] = [:]
    /// Ключ автора (`AuthorName.key`) → номер на FantLab; пустая строка — FantLab его не знает.
    public var fantLabIDs: [String: String] = [:]
    /// Ключ автора → номера произведений, которые уже были в его библиографии: новое — то,
    /// чего здесь не было.
    public var knownWorks: [String: [String]] = [:]
    /// Ключ цикла (`Shelf.seriesKey`) → что ждём: следующая книга цикла по FantLab, даже
    /// если её ещё нет ни в одном каталоге или она не издана, — для списка «Кого отслеживаем».
    public var waiting: [String: SeriesWait] = [:]

    public init() {}

    public struct SeriesWait: Codable, Hashable, Sendable {
        public var title: String
        public var index: Int
        public var total: Int?
        public var isPublished: Bool

        public init(title: String, index: Int, total: Int?, isPublished: Bool) {
            self.title = title
            self.index = index
            self.total = total
            self.isPublished = isPublished
        }
    }
}
