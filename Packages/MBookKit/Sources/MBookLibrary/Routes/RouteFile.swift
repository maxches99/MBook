import Foundation

/// Свой маршрут файлом `.mbookroute` (ADR-108): JSON с книгой (название, авторы,
/// отпечаток файла) и элементами — названием главы и кусками. Книги в файле нет:
/// маршрут ложится на свою копию. Тот же файл книги — куски как есть; другое издание
/// (другой отпечаток или нарезка) — элементы ищутся по названиям глав.
public struct RouteFile: Codable, Sendable, Equatable {
    public static let fileExtension = "mbookroute"
    public static let formatName = "mbook.route"

    public struct Book: Codable, Sendable, Equatable {
        public var title: String
        public var authors: [String]
        public var contentHash: String
    }

    public struct Item: Codable, Sendable, Equatable {
        public var title: String
        public var spans: [RouteSpan]
        /// Какая по счёту глава с таким названием в книге (с нуля): «Арья» — много раз.
        public var occurrence: Int?
    }

    public var format: String
    public var version: Int
    public var book: Book
    public var title: String
    public var items: [Item]

    public init(route: ReadingRoute, units: [RouteUnit], title bookTitle: String, authors: [String], contentHash: String) {
        format = Self.formatName
        version = 1
        book = Book(title: bookTitle, authors: authors, contentHash: contentHash)
        title = route.title
        items = route.items.map { item in
            let key = AuthorRoutes.entryKey(item.title)
            let same = units.filter { AuthorRoutes.entryKey($0.title) == key }
            return Item(title: item.title, spans: item.spans, occurrence: same.firstIndex { $0.spans.first == item.spans.first })
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public enum ReadError: Error, Equatable {
        case notRoute
        case newerVersion
    }

    public static func decode(_ data: Data) throws -> RouteFile {
        guard let file = try? JSONDecoder().decode(RouteFile.self, from: data), file.format == formatName else {
            throw ReadError.notRoute
        }
        guard file.version <= 1 else { throw ReadError.newerVersion }
        return file
    }

    /// Имя файла: «Маршрут — Название.mbookroute».
    public var suggestedFileName: String {
        let safe = "\(title) — \(book.title)".replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: " ")
        return "\(safe.prefix(80)).\(Self.fileExtension)"
    }

    /// Что вышло при наложении на свою книгу.
    public struct Resolution: Sendable, Equatable {
        public var route: ReadingRoute
        /// Элементов не нашлось (другое издание, глава названа иначе).
        public var missing: [String]
        /// Тот же файл книги — куски перенесены как есть.
        public var exact: Bool
    }

    /// Наложить на книгу: `units` — её главы, `lengths` — длины файлов. nil — ни один
    /// элемент не нашёлся: это маршрут другой книги.
    public func resolve(units: [RouteUnit], lengths: [Int], contentHash: String, now: Date = Date()) -> Resolution? {
        let fits = items.allSatisfy { item in
            item.spans.allSatisfy { lengths.indices.contains($0.spine) && $0.end <= lengths[$0.spine] }
        }
        if contentHash == book.contentHash, fits {
            let resolved = items.map { item in
                RouteItem(id: units.first { $0.spans.first == item.spans.first }?.id ?? "f\(item.spans.first?.spine ?? 0)",
                          title: item.title, spans: item.spans)
            }
            let route = CustomRoutes.make(title: title, items: resolved, spineCharacters: lengths, now: now)
            return Resolution(route: route, missing: [], exact: true)
        }
        var byTitle: [String: [RouteUnit]] = [:]
        for unit in units { byTitle[AuthorRoutes.entryKey(unit.title), default: []].append(unit) }
        var resolved: [RouteItem] = []
        var missing: [String] = []
        for item in items {
            // Одноимённые главы («Арья» много раз): n-я «Арья» той книги — n-я в этой.
            let candidates = byTitle[AuthorRoutes.entryKey(item.title)] ?? []
            let index = item.occurrence ?? 0
            if candidates.indices.contains(index) {
                resolved.append(candidates[index].item)
            } else {
                missing.append(item.title)
            }
        }
        guard !resolved.isEmpty else { return nil }
        let route = CustomRoutes.make(title: title, items: resolved, spineCharacters: lengths, now: now)
        return Resolution(route: route, missing: missing, exact: false)
    }
}
