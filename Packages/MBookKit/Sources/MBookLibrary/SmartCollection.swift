import Foundation
import MBookDomain

/// Умная коллекция: книги по правилам, а не по списку — состав меняется сам.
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
            }
        }

        public func matches(_ book: BookRecord, now: Date) -> Bool {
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
            }
        }
    }

    public let id: UUID
    public var name: String
    public var rules: [Rule]
    /// Все правила сразу или хотя бы одно.
    public var matchAll: Bool

    public init(id: UUID = UUID(), name: String, rules: [Rule], matchAll: Bool = true) {
        self.id = id
        self.name = name
        self.rules = rules
        self.matchAll = matchAll
    }

    public func matches(_ book: BookRecord, now: Date = Date()) -> Bool {
        guard !rules.isEmpty else { return false }
        return matchAll ? rules.allSatisfy { $0.matches(book, now: now) } : rules.contains { $0.matches(book, now: now) }
    }

    /// «Статьи»: появляется сама, когда сохраняют первую статью.
    public static let articles = SmartCollection(name: String(localized: "Статьи"), rules: [.article])

    /// С чего начать: самые частые подборки.
    public static let presets: [SmartCollection] = [
        SmartCollection(name: String(localized: "Забытые"), rules: [.status(.reading), .notOpenedFor(days: 180)]),
        SmartCollection(name: String(localized: "Любимые"), rules: [.ratingAtLeast(5)]),
        SmartCollection(name: String(localized: "Фанфики"), rules: [.fromLink(host: "ficbook")]),
        SmartCollection(name: "AO3", rules: [.fromLink(host: "archiveofourown")]),
        SmartCollection.articles,
        SmartCollection(name: String(localized: "Новые за месяц"), rules: [.addedWithin(days: 30), .status(.unread)]),
    ]
}
