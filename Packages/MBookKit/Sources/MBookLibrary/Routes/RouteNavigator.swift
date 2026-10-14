import Foundation

/// Прочитанное по маршруту (ADR-108): куски в порядке маршрута. Для «Что было раньше»,
/// «Кто это?» и связей это и есть граница спойлеров: всё, чего здесь нет, — не прочитано,
/// даже если в порядке книги оно раньше места чтения.
public struct RouteCoverage: Sendable, Hashable {
    /// Куски в порядке маршрута, как прошли.
    public let spans: [RouteSpan]
    /// Слитые диапазоны по главам.
    private let merged: [Int: [Range<Int>]]

    public init(spans: [RouteSpan]) {
        self.spans = spans.filter { $0.length > 0 }
        var byspine: [Int: [Range<Int>]] = [:]
        for span in self.spans { byspine[span.spine, default: []].append(span.start..<span.end) }
        merged = byspine.mapValues(Self.merge)
    }

    static func merge(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// Главы в порядке, в котором их впервые читали по маршруту.
    public var spines: [Int] {
        var seen = Set<Int>()
        return spans.compactMap { seen.insert($0.spine).inserted ? $0.spine : nil }
    }

    /// Прочитанные диапазоны главы, по порядку текста, слитые.
    public func ranges(in spine: Int) -> [Range<Int>] { merged[spine] ?? [] }

    /// Сколько знаков прочитано (без повторов).
    public var characters: Int { merged.values.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } } }

    /// Место прочитано — граница включительно, как у порога связей (ADR-064).
    public func contains(spine: Int, offset: Int) -> Bool {
        ranges(in: spine).contains { $0.lowerBound <= offset && offset <= $0.upperBound }
    }

    /// Весь диапазон прочитан.
    public func contains(spine: Int, start: Int, end: Int) -> Bool {
        ranges(in: spine).contains { $0.lowerBound <= start && end <= $0.upperBound }
    }

    /// Прочитанная часть текста главы — прочитанные куски подряд, через перевод
    /// строки; nil — из главы не прочитано ничего.
    public func readPart(of text: String, spine: Int) -> String? {
        let string = text as NSString
        let parts = ranges(in: spine).compactMap { range -> String? in
            let start = min(range.lowerBound, string.length), end = min(range.upperBound, string.length)
            guard end > start else { return nil }
            return Self.substring(string, start, end)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Прочитанный диапазон, в котором лежит `offset`, — текст и смещение в нём.
    public func slice(of text: String, spine: Int, around offset: Int) -> (text: String, offset: Int)? {
        let string = text as NSString
        guard let range = ranges(in: spine).first(where: { $0.lowerBound <= offset && offset < $0.upperBound }) else { return nil }
        let start = min(range.lowerBound, string.length), end = min(range.upperBound, string.length)
        guard end > start else { return nil }
        return (Self.substring(string, start, end), offset - start)
    }

    /// Подстрока по UTF-16 без разорванных суррогатных пар.
    static func substring(_ string: NSString, _ start: Int, _ end: Int) -> String {
        var start = start, end = end
        if start > 0, start < string.length, UTF16.isTrailSurrogate(string.character(at: start)) { start += 1 }
        if end > start, end < string.length, UTF16.isTrailSurrogate(string.character(at: end)) { end -= 1 }
        return string.substring(with: NSRange(location: start, length: max(end - start, 0)))
    }
}

/// Прогресс по маршруту: «3 из 24» и доля текста маршрута.
public struct RouteProgress: Sendable, Equatable {
    /// Номер элемента, с единицы.
    public var item: Int
    public var count: Int
    /// Доля знаков маршрута до места чтения.
    public var fraction: Double
}

/// Навигация по маршруту — чистая функция курсора и экрана: что делать на «дальше»
/// и «назад», какой элемент на экране, что прочитано.
public struct RouteNavigator: Sendable {
    public let route: ReadingRoute

    struct Entry: Sendable {
        let cursor: RouteCursor
        let span: RouteSpan
        /// Знаков маршрута до начала куска.
        let before: Int
    }

    let entries: [Entry]
    let total: Int

    public init(route: ReadingRoute) {
        self.route = route
        var entries: [Entry] = []
        var running = 0
        for (itemIndex, item) in route.items.enumerated() {
            for (spanIndex, span) in item.spans.enumerated() {
                entries.append(Entry(cursor: RouteCursor(item: itemIndex, span: spanIndex), span: span, before: running))
                running += span.length
            }
        }
        self.entries = entries
        total = max(running, 1)
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var first: RouteCursor? { entries.first?.cursor }

    func index(of cursor: RouteCursor) -> Int? {
        entries.firstIndex { $0.cursor == cursor }
    }

    public func span(at cursor: RouteCursor) -> RouteSpan? {
        index(of: cursor).map { entries[$0].span }
    }

    public func next(after cursor: RouteCursor) -> RouteCursor? {
        guard let index = index(of: cursor), index + 1 < entries.count else { return nil }
        return entries[index + 1].cursor
    }

    public func previous(before cursor: RouteCursor) -> RouteCursor? {
        guard let index = index(of: cursor), index > 0 else { return nil }
        return entries[index - 1].cursor
    }

    /// Последний кусок маршрута.
    public var last: RouteCursor? { entries.last?.cursor }

    /// Что делать на перелистывании.
    public enum Step: Equatable, Sendable {
        /// Обычное листание: конец куска ещё не на экране.
        case normal
        /// К куску маршрута: глава и знак, `fromEnd` — показать конец (листание назад).
        case jump(RouteCursor, spine: Int, offset: Int, fromEnd: Bool)
        /// Дальше маршрута нет.
        case finished
        /// Раньше начала маршрута — некуда.
        case atStart
    }

    /// «Дальше». `screenEnd` — конец экрана (глава, знак); `lastPage` — экран последний в главе.
    public func forward(from cursor: RouteCursor, screenSpine: Int, screenEnd: Int, lastPage: Bool) -> Step {
        guard let index = index(of: cursor) else { return .normal }
        let span = entries[index].span
        let atEnd = screenSpine > span.spine || (screenSpine == span.spine && (screenEnd >= span.end || lastPage))
        guard atEnd else { return .normal }
        guard index + 1 < entries.count else { return .finished }
        let next = entries[index + 1]
        return .jump(next.cursor, spine: next.span.spine, offset: next.span.start, fromEnd: false)
    }

    /// «Назад». `screenStart` — начало экрана.
    public func backward(from cursor: RouteCursor, screenSpine: Int, screenStart: Int) -> Step {
        guard let index = index(of: cursor) else { return .normal }
        let span = entries[index].span
        let atStart = screenSpine < span.spine || (screenSpine == span.spine && screenStart <= span.start)
        guard atStart else { return .normal }
        guard index > 0 else { return .atStart }
        let previous = entries[index - 1]
        return .jump(previous.cursor, spine: previous.span.spine,
                     offset: max(previous.span.end - 1, previous.span.start), fromEnd: true)
    }

    /// Какой кусок маршрута на экране `[start, end]` главы `spine`. Сначала — текущий,
    /// потом ближайший следующий (маршрут читают вперёд), потом с начала. nil — экран
    /// вне маршрута (перешли по оглавлению в чужую главу).
    public func locate(spine: Int, start: Int, end: Int, near cursor: RouteCursor?) -> RouteCursor? {
        func overlaps(_ span: RouteSpan) -> Bool {
            span.spine == spine && start < span.end && end > span.start
                || span.spine == spine && span.length == 0 && span.start == start
        }
        let here = cursor.flatMap(index(of:))
        if let here, overlaps(entries[here].span) { return entries[here].cursor }
        let from = (here ?? -1) + 1
        if from < entries.count, let found = entries[from...].first(where: { overlaps($0.span) }) { return found.cursor }
        return entries.first(where: { overlaps($0.span) })?.cursor
    }

    /// Прочитанное: все куски до курсора целиком и текущий — до `offset` (конец экрана).
    public func coverage(through cursor: RouteCursor, offset: Int) -> RouteCoverage {
        guard let index = index(of: cursor) else { return RouteCoverage(spans: []) }
        var spans = entries[..<index].map(\.span)
        let current = entries[index].span
        let end = min(max(offset, current.start), current.end)
        if end > current.start { spans.append(RouteSpan(spine: current.spine, start: current.start, end: end)) }
        return RouteCoverage(spans: spans)
    }

    /// «3 из 24» и доля знаков маршрута до `offset` в куске курсора.
    public func progress(at cursor: RouteCursor, offset: Int) -> RouteProgress {
        guard let index = index(of: cursor) else { return RouteProgress(item: 0, count: route.items.count, fraction: 0) }
        let entry = entries[index]
        let inside = min(max(offset - entry.span.start, 0), entry.span.length)
        let fraction = min(max(Double(entry.before + inside) / Double(total), 0), 1)
        return RouteProgress(item: cursor.item + 1, count: route.items.count, fraction: fraction)
    }

    /// Курсор и знак для элемента маршрута: начало элемента.
    public func start(ofItem item: Int) -> (cursor: RouteCursor, spine: Int, offset: Int)? {
        guard let entry = entries.first(where: { $0.cursor.item == item }) else { return nil }
        return (entry.cursor, entry.span.spine, entry.span.start)
    }

    /// Место из сохранённого: курсор есть в маршруте и знак внутри его куска.
    public func validated(_ place: RoutePlace) -> RoutePlace? {
        guard let span = span(at: place.cursor) else { return nil }
        var place = place
        place.offset = min(max(place.offset, span.start), max(span.end - 1, span.start))
        return place
    }
}

extension RouteCoverage {
    /// Доля книги, прочитанная по маршруту, — для полки и статистики.
    public func bookFraction(spineCharacters: [Int]) -> Double {
        let total = spineCharacters.reduce(0) { $0 + max($1, 0) }
        guard total > 0 else { return 0 }
        return min(Double(characters) / Double(total), 1)
    }
}
