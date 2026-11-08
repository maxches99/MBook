import Foundation

/// Какие серии полка собирает в одну стопку (ADR-115).
public enum SeriesStacking: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Каждая книга отдельно, как раньше.
    case off
    /// Только комиксы и манга: у них выпусков десятки и сотни.
    case comics
    /// Любые серии, где на полке хотя бы две книги.
    case all

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: String(localized: "Не собирать")
        case .comics: String(localized: "Комиксы и манга")
        case .all: String(localized: "Все серии")
        }
    }

    /// Выбор хранится на устройстве, как порядок полки.
    public static var current: SeriesStacking {
        get { SeriesStacking(rawValue: UserDefaults.standard.string(forKey: "library.seriesStacking") ?? "") ?? .comics }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "library.seriesStacking") }
    }

    func stacks(_ book: BookRecord) -> Bool {
        switch self {
        case .off: false
        case .comics: book.isComic
        case .all: true
        }
    }
}

/// Серия на полке одной ячейкой: обложка первого выпуска, сколько прочитано,
/// с какого продолжать (ADR-115). Выпуски — по порядку серии.
public struct SeriesStack: Identifiable, Hashable, Sendable {
    /// Название, как у первого выпуска.
    public let name: String
    public let books: [BookRecord]

    public var id: String { "series:" + Shelf.seriesKey(name)! }

    public init(name: String, books: [BookRecord]) {
        self.name = name
        self.books = books
    }

    /// Обложка — первого выпуска, у которого она есть.
    public var cover: BookRecord { books.first(where: \.hasCover) ?? books[0] }

    public var finishedCount: Int { books.filter(\.isFinished).count }
    public var isFinished: Bool { finishedCount == books.count }
    /// Доля прочитанных выпусков — полоса на обложке стопки.
    public var progression: Double { Double(finishedCount) / Double(books.count) }

    public var authors: [String] {
        var seen = Set<String>()
        return books.flatMap(\.authors).filter { seen.insert($0).inserted }
    }

    /// Номер выпуска для подписи и для диапазона: из записи, иначе — место в серии.
    public func number(of book: BookRecord) -> Double {
        book.seriesIndex ?? Double((books.firstIndex { $0.id == book.id } ?? 0) + 1)
    }

    /// С какого выпуска продолжать: начатый последним, иначе первый непрочитанный после
    /// последнего открытого, иначе первый непрочитанный. nil — прочитано всё.
    public var next: BookRecord? {
        let opened = books.enumerated().filter { $0.element.openedAt != nil }
            .max { $0.element.openedAt! < $1.element.openedAt! }
        if let opened {
            if !opened.element.isFinished { return opened.element }
            if let after = books[(opened.offset + 1)...].first(where: { !$0.isFinished }) { return after }
        }
        return books.first { !$0.isFinished }
    }

    /// Пропуски в нумерации: целые номера от первого до последнего, которых нет на полке, —
    /// «не хватает 4, 7». Дробные выпуски (10.5) пропуском не считаются и не закрывают его.
    public var missingNumbers: [Int] {
        let numbers = Set(books.compactMap(\.seriesIndex).filter { $0 == $0.rounded() }.map { Int($0) })
        guard let low = numbers.min(), let high = numbers.max(), high > low else { return [] }
        return (low...high).filter { !numbers.contains($0) }
    }

    /// Выпуски, чьи номера попали в диапазон.
    public func books(in range: IssueRange) -> [BookRecord] {
        books.filter { range.contains(number(of: $0)) }
    }
}

/// Откуда выпуск серии (ADR-115): источник по правилам, страница серии и сама глава.
public struct SeriesOrigin: Codable, Hashable, Sendable {
    /// `id` правил источника.
    public var source: String
    public var series: URL
    public var chapter: URL

    public init(source: String, series: URL, chapter: URL) {
        self.source = source
        self.series = series
        self.chapter = chapter
    }
}

extension SeriesStack {
    /// Источник, с которого качали выпуски, — если он у серии один.
    public var origin: SeriesOrigin? {
        let origins = books.compactMap(\.seriesOrigin)
        guard let first = origins.first, origins.allSatisfy({ $0.source == first.source && $0.series == first.series }) else {
            return nil
        }
        return first
    }
}

/// Ячейка полки: книга или стопка серии.
public enum ShelfItem: Identifiable, Hashable, Sendable {
    case book(BookRecord)
    case series(SeriesStack)

    public var id: String {
        switch self {
        case .book(let book): book.id.uuidString
        case .series(let stack): stack.id
        }
    }
}

extension Shelf {
    /// Ключ серии: без пробелов по краям и лишних внутри, без учёта регистра и «ё».
    /// nil — серии нет.
    public static func seriesKey(_ name: String?) -> String? {
        guard let name else { return nil }
        let words = name.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        return words.joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Полку в уже выбранном порядке — в ячейки: выпуски одной серии собираются в стопку
    /// на месте первого из них (при «Недавних» стопка там, где последний открытый выпуск).
    /// Одинокий выпуск остаётся книгой.
    public static func stack(_ arranged: [BookRecord], mode: SeriesStacking) -> [ShelfItem] {
        guard mode != .off else { return arranged.map(ShelfItem.book) }
        var groups: [String: [BookRecord]] = [:]
        for book in arranged where mode.stacks(book) {
            if let key = seriesKey(book.series) { groups[key, default: []].append(book) }
        }
        var emitted = Set<String>()
        var items: [ShelfItem] = []
        for book in arranged {
            guard mode.stacks(book), let key = seriesKey(book.series), let members = groups[key], members.count > 1 else {
                items.append(.book(book))
                continue
            }
            guard emitted.insert(key).inserted else { continue }
            let ordered = seriesBooks(of: members[0], in: members)
            items.append(.series(SeriesStack(name: displayName(ordered), books: ordered)))
        }
        return items
    }

    /// Название стопки — как пишется у большинства выпусков; поровну — с заглавной
    /// («Берсерк», а не «берсерк» у главы с другого сайта), дальше — как у первого.
    static func displayName(_ books: [BookRecord]) -> String {
        let names = books.compactMap { $0.series?.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        var counts: [String: Int] = [:]
        for name in names { counts[name, default: 0] += 1 }
        func rank(_ name: String) -> (Int, Int) { (counts[name]!, name.first?.isUppercase == true ? 1 : 0) }
        var best = names.first ?? ""
        for name in names where rank(name) > rank(best) { best = name }
        return best
    }

    /// Стопка серии по имени — для экрана серии: собирается заново из всей полки, чтобы
    /// показать и выпуски, которых нет в текущем отборе.
    public static func stack(named name: String, in books: [BookRecord]) -> SeriesStack? {
        guard let key = seriesKey(name) else { return nil }
        let members = books.filter { seriesKey($0.series) == key }
        guard let first = members.first else { return nil }
        let ordered = seriesBooks(of: first, in: members)
        return SeriesStack(name: displayName(ordered), books: ordered)
    }
}

/// Номера выпусков, набранные человеком: «1-10», «5–10», «1, 3, 7-9», «12-» (с 12-го до конца).
public struct IssueRange: Hashable, Sendable {
    public var parts: [ClosedRange<Double>]

    public init(_ parts: [ClosedRange<Double>]) { self.parts = parts }

    public init(from low: Double, to high: Double) {
        parts = [min(low, high)...max(low, high)]
    }

    /// nil — не разобрать ни одного куска.
    public init?(_ text: String) {
        var parts: [ClosedRange<Double>] = []
        let pieces = text.split(whereSeparator: { ",;".contains($0) })
        for piece in pieces {
            let piece = piece.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-")
                .replacingOccurrences(of: "…", with: "-").replacingOccurrences(of: "..", with: "-")
                .trimmingCharacters(in: .whitespaces)
            if piece.isEmpty { continue }
            let ends = piece.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let low = Double(ends[0]) else { return nil }
            if ends.count == 1 {
                parts.append(low...low)
            } else if ends[1].isEmpty {
                parts.append(low...Double.greatestFiniteMagnitude)
            } else if let high = Double(ends[1]) {
                parts.append(min(low, high)...max(low, high))
            } else {
                return nil
            }
        }
        guard !parts.isEmpty else { return nil }
        self.parts = parts
    }

    public func contains(_ number: Double) -> Bool { parts.contains { $0.contains(number) } }
}
