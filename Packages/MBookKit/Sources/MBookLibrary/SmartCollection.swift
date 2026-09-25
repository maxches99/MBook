import Foundation
import MBookDomain

/// Умная коллекция: книги по правилам, а не по списку — состав меняется сам.
public struct SmartCollection: Codable, Hashable, Identifiable, Sendable {
    public enum Status: String, Codable, CaseIterable, Sendable {
        case unread, reading, finished

        public var title: String {
            switch self {
            case .unread: "не начата"
            case .reading: "читаю"
            case .finished: "прочитана"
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

        public var title: String {
            switch self {
            case .status(let status): "Статус: \(status.title)"
            case .notOpenedFor(let days): "Не открывал \(days) дн."
            case .addedWithin(let days): "Добавлена за \(days) дн."
            case .ratingAtLeast(let rating): "Оценка не ниже \(rating)"
            case .fromLink(let host): host.map { "По ссылке с \($0)" } ?? "Добавлена по ссылке"
            case .author(let name): "Автор: \(name)"
            case .series(let name): "Серия: \(name)"
            case .language(let code): "Язык: \(code)"
            case .format(let format): "Формат: \(format.rawValue.uppercased())"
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

    /// С чего начать: самые частые подборки.
    public static let presets: [SmartCollection] = [
        SmartCollection(name: "Забытые", rules: [.status(.reading), .notOpenedFor(days: 180)]),
        SmartCollection(name: "Любимые", rules: [.ratingAtLeast(5)]),
        SmartCollection(name: "Фанфики", rules: [.fromLink(host: "ficbook")]),
        SmartCollection(name: "Новые за месяц", rules: [.addedWithin(days: 30), .status(.unread)]),
    ]
}
