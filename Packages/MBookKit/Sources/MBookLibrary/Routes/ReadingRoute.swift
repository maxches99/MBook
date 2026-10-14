import Foundation
import MBookDomain

// Порядок чтения как сущность (ADR-108): маршрут — своя последовательность кусков
// книги поверх spine. Здесь — чистые типы: куски, маршрут, место по маршруту и
// состояние маршрутов книги с правилами слияния для синхронизации.

/// Непрерывный кусок текста одной главы книги (файла spine): `[start, end)` в единицах
/// `ReadingLocator` — UTF-16 текста главы без переносов, как у поиска.
public struct RouteSpan: Codable, Hashable, Sendable {
    public var spine: Int
    public var start: Int
    public var end: Int

    public init(spine: Int, start: Int, end: Int) {
        self.spine = spine
        self.start = max(0, start)
        self.end = max(self.start, end)
    }

    public var length: Int { end - start }
}

/// Элемент маршрута — глава или её часть по якорю; бывает из нескольких файлов подряд
/// (глава, разрезанная издателем на два XHTML).
public struct RouteItem: Codable, Hashable, Sendable, Identifiable {
    /// Единица оглавления, из которой взят элемент (`RouteUnit.id`). В маршруте может
    /// повторяться: у Кортасара глава 131 читается дважды.
    public var id: String
    public var title: String
    public var spans: [RouteSpan]

    public init(id: String, title: String, spans: [RouteSpan]) {
        self.id = id
        self.title = title
        self.spans = spans.filter { $0.length > 0 }
    }

    public var length: Int { spans.reduce(0) { $0 + $1.length } }
}

public enum RouteKind: String, Codable, Sendable, CaseIterable {
    /// Главы одного персонажа: по заголовкам или по оценке модели.
    case character
    /// По времени действия — оценка модели.
    case chronology
    /// Известный авторский порядок: «Игра в классики», «Хазарский словарь».
    case author
    /// Собранный читателем.
    case custom
}

/// Маршрут: своя последовательность кусков книги.
public struct ReadingRoute: Codable, Hashable, Sendable, Identifiable {
    /// Устойчивый id: `character:арья`, `chronology`, `author:hopscotch`, свой — UUID.
    /// По нему хранится место чтения маршрута.
    public var id: String
    public var kind: RouteKind
    public var title: String
    /// Откуда порядок: «по заголовкам глав», «оценка модели», «Таблица для руководства».
    public var detail: String?
    public var items: [RouteItem]
    /// Порядок оценён моделью — показываем «оценка», а не выдаём за факт.
    public var isEstimate: Bool
    /// Маршрут проходит книгу целиком: его конец — конец книги.
    public var coversBook: Bool
    /// Длины глав книги, на которых маршрут построен: другие — маршрут устарел.
    public var spineCharacters: [Int]
    public var updatedAt: Date
    /// Нарезка книги (`BookRecord.layoutKey`), в знаках которой куски; другая —
    /// маршрут к этой копии не подходит.
    public var bookKey: String?

    public init(
        id: String, kind: RouteKind, title: String, detail: String? = nil, items: [RouteItem],
        isEstimate: Bool = false, coversBook: Bool = false, spineCharacters: [Int], updatedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.items = items.filter { !$0.spans.isEmpty }
        self.isEstimate = isEstimate
        self.coversBook = coversBook
        self.spineCharacters = spineCharacters
        self.updatedAt = updatedAt
    }

    /// Знаков текста в маршруте — для честного прогресса.
    public var length: Int { items.reduce(0) { $0 + $1.length } }

    /// Маршрут годится для этой нарезки книги: все куски внутри своих глав.
    public func fits(_ lengths: [Int]) -> Bool {
        items.allSatisfy { item in
            item.spans.allSatisfy { lengths.indices.contains($0.spine) && $0.end <= lengths[$0.spine] }
        }
    }
}

/// Где мы в маршруте: элемент и кусок внутри него.
public struct RouteCursor: Codable, Hashable, Sendable, Comparable {
    public var item: Int
    public var span: Int

    public init(item: Int, span: Int = 0) {
        self.item = item
        self.span = span
    }

    public static func < (lhs: RouteCursor, rhs: RouteCursor) -> Bool {
        (lhs.item, lhs.span) < (rhs.item, rhs.span)
    }
}

/// Место чтения одного маршрута: курсор и знак в главе куска.
public struct RoutePlace: Codable, Hashable, Sendable {
    public var cursor: RouteCursor
    public var offset: Int
    public var updatedAt: Date

    public init(cursor: RouteCursor, offset: Int, updatedAt: Date = Date()) {
        self.cursor = cursor
        self.offset = max(0, offset)
        self.updatedAt = updatedAt
    }
}

/// Маршруты книги на этом устройстве: выбранный (со снимком — читалке не нужно
/// ничего пересчитывать при открытии), места по каждому маршруту, свои маршруты.
/// Хранится файлом `routes.json` рядом с книгой и ходит в синхронизацию целиком.
public struct ReadingRoutes: Codable, Hashable, Sendable {
    /// Снимок выбранного маршрута; nil — порядок книги.
    public var active: ReadingRoute?
    /// Когда выбирали маршрут или порядок книги — побеждает свежий выбор.
    public var activeUpdatedAt: Date
    /// Место по маршруту: id маршрута → место.
    public var places: [String: RoutePlace]
    /// Место в порядке книги, с которого ушли на маршрут: «Порядок книги» вернёт туда.
    public var bookPlace: ReadingLocator?
    public var bookPlaceUpdatedAt: Date?
    /// Свои маршруты (`kind == .custom`), в том числе полученные файлом.
    public var custom: [ReadingRoute]
    /// Удалённые свои маршруты: id → когда. С другого устройства не возвращаются.
    public var deleted: [String: Date]

    public init(
        active: ReadingRoute? = nil, activeUpdatedAt: Date = .distantPast, places: [String: RoutePlace] = [:],
        bookPlace: ReadingLocator? = nil, bookPlaceUpdatedAt: Date? = nil,
        custom: [ReadingRoute] = [], deleted: [String: Date] = [:]
    ) {
        self.active = active
        self.activeUpdatedAt = activeUpdatedAt
        self.places = places
        self.bookPlace = bookPlace
        self.bookPlaceUpdatedAt = bookPlaceUpdatedAt
        self.custom = custom
        self.deleted = deleted
    }

    public var isEmpty: Bool { active == nil && places.isEmpty && custom.isEmpty && deleted.isEmpty && bookPlace == nil }

    /// Слияние копий с разных устройств: выбор маршрута — свежий; место каждого
    /// маршрута — свежее; свои маршруты — объединение по id, правка — свежая,
    /// удалённое раньше правки не возвращается.
    public static func merged(_ copies: [ReadingRoutes]) -> ReadingRoutes? {
        guard var result = copies.first else { return nil }
        for copy in copies.dropFirst() {
            if copy.activeUpdatedAt > result.activeUpdatedAt {
                result.active = copy.active
                result.activeUpdatedAt = copy.activeUpdatedAt
            }
            for (id, place) in copy.places where place.updatedAt > (result.places[id]?.updatedAt ?? .distantPast) {
                result.places[id] = place
            }
            if let date = copy.bookPlaceUpdatedAt, date > (result.bookPlaceUpdatedAt ?? .distantPast) {
                result.bookPlace = copy.bookPlace
                result.bookPlaceUpdatedAt = date
            }
            for (id, date) in copy.deleted where date > (result.deleted[id] ?? .distantPast) {
                result.deleted[id] = date
            }
            for route in copy.custom {
                if let index = result.custom.firstIndex(where: { $0.id == route.id }) {
                    if route.updatedAt > result.custom[index].updatedAt { result.custom[index] = route }
                } else {
                    result.custom.append(route)
                }
            }
        }
        result.custom.removeAll { route in result.deleted[route.id].map { $0 >= route.updatedAt } ?? false }
        result.custom.sort { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }
        // Выбранный свой маршрут удалили на другом устройстве — возвращаемся к книге.
        if let active = result.active, active.kind == .custom,
           let removed = result.deleted[active.id], removed >= active.updatedAt {
            result.active = nil
        }
        return result
    }
}

// MARK: - Хранилище

extension LibraryStore {
    func routesURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("routes.json")
    }

    /// Маршруты книги (ADR-108); nil — их не трогали.
    public func readingRoutes(for bookID: UUID) -> ReadingRoutes? {
        guard let data = try? Data(contentsOf: routesURL(bookID)) else { return nil }
        return try? JSONDecoder().decode(ReadingRoutes.self, from: data)
    }

    /// `notify` — сообщить синхронизации; места при листании пишутся без этого:
    /// их увезёт следующая синхронизация вместе с местом чтения книги.
    public func saveReadingRoutes(_ routes: ReadingRoutes?, for bookID: UUID, notify: Bool = false) {
        let url = routesURL(bookID)
        if let routes, !routes.isEmpty {
            try? FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
            try? JSONEncoder().encode(routes).write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        if notify { notifyChanged(bookID) }
    }
}
