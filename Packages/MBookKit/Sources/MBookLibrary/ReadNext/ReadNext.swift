import Accelerate
import Foundation

/// Что, кроме записей книг, нужно подбору «Что почитать» (ADR-121). Собирается
/// `LibraryStore.readNextContext`; в тестах — руками. Дата и календарь — явные:
/// выдача детерминирована, «сегодня» не берётся из часов.
public struct ReadNextContext: Sendable {
    public var now: Date
    public var calendar: Calendar
    /// Темп: общий и по книгам (ADR-019, ADR-052).
    public var reading: ReadingProfile
    /// Главы начатых книг (`outline.json`, ADR-060): до конца главы и где остановились.
    public var outlines: [UUID: BookOutline]
    /// Конец последней сессии книги на этом устройстве.
    public var lastRead: [UUID: Date]
    /// Сложность книг на иностранном для читателя (ADR-087).
    public var difficulty: [UUID: ReadingDifficulty]
    /// Язык читателя: книги на другом — «на иностранном».
    public var readerLanguage: String
    /// История чтения без файлов (ADR-056): оценки 4–5 оттуда — тоже «вам понравилось».
    public var history: [ReadingHistoryEntry]
    /// Аннотации векторами одной модели, нормированные (`AnnotationVectors`); нет — сходство
    /// только по автору, циклу и жанрам.
    public var vectors: [UUID: [Float]]

    public init(
        now: Date = Date(), calendar: Calendar = .current, reading: ReadingProfile = ReadingProfile(),
        outlines: [UUID: BookOutline] = [:], lastRead: [UUID: Date] = [:], difficulty: [UUID: ReadingDifficulty] = [:],
        readerLanguage: String = "ru", history: [ReadingHistoryEntry] = [], vectors: [UUID: [Float]] = [:]
    ) {
        self.now = now
        self.calendar = calendar
        self.reading = reading
        self.outlines = outlines
        self.lastRead = lastRead
        self.difficulty = difficulty
        self.readerLanguage = readerLanguage
        self.history = history
        self.vectors = vectors
    }
}

/// Откуда книга в выдаче.
public enum ReadNextKind: String, Sendable, Hashable {
    /// Не начата.
    case unread
    /// Следующая непрочитанная в цикле, который вы читаете.
    case nextInSeries
    /// Начата, давно не открывали, прочитано меньше 90 %.
    case abandoned
    /// Начата недавно или почти дочитана — только с «продолжить начатое».
    case inProgress

    public var isStarted: Bool { self == .abandoned || self == .inProgress }
}

/// Книга в выдаче: оценка и 1–2 причины.
public struct ReadNextPick: Identifiable, Hashable, Sendable {
    public let book: BookRecord
    public let kind: ReadNextKind
    public let score: Double
    public let reasons: [ReadNextReason]
    /// Минут до конца книги по вашему темпу; nil — не оценить (сканы и комиксы без сессий).
    public let minutesLeft: Double?
    /// Брошенная книга с текстом: открыть с карточкой «Напомнить перед чтением» (ADR-089).
    public let remindsBeforeReading: Bool

    public var id: UUID { book.id }
}

/// Подбор «Что почитать» с полки (ADR-121): кандидаты, признаки, оценка, разнообразие,
/// причины. Чистые функции от книг, запроса и контекста — всё на устройстве, одинаковый
/// вход даёт одинаковую выдачу.
public enum ReadNext {
    // MARK: Пороги (ADR-121)

    /// Начатой считается книга, где прочитано больше 1 % (как у «Напомнить перед чтением»).
    public static let startedAbove = 0.01
    /// Брошенная — прочитано меньше 90 %: дальше обычно хвост, а не брошенная книга.
    public static let abandonedBelow = 0.9
    /// Брошенная — не открывали столько дней.
    public static let abandonedAfterDays = 14
    /// «Не сейчас» прячет книгу на столько дней.
    public static let snoozeDays = 30
    /// Карточек за раз и меньше скольких — уже мало.
    public static let pageSize = 5
    public static let minimumPicks = 3
    /// Сходство аннотаций считается для стольких лучших по остальным признакам.
    public static let embeddingPool = 300

    /// Отбор запроса, который оставил выдачу пустой.
    public enum Filter: Hashable, Sendable {
        case formats
        case mood(ReadNextRequest.Mood)
    }

    public enum Empty: Hashable, Sendable {
        /// На полке нет непрочитанных, брошенных и следующих в цикле (или все спрятаны).
        case nothingToRead
        /// Кандидаты были, но этот отбор не оставил ни одного.
        case filteredOut(Filter)
        /// Всё подходящее уже показано.
        case exhausted

        /// Почему пусто — для листа и для Siri.
        public var message: String {
            switch self {
            case .nothingToRead:
                String(localized: "Предложить нечего: всё на полке прочитано, начато сегодня или спрятано.")
            case .filteredOut(.formats):
                String(localized: "В выбранном виде непрочитанных книг нет.")
            case .filteredOut(.mood(let mood)):
                String(localized: "Под «\(mood.title)» ничего не нашлось.")
            case .exhausted:
                String(localized: "Это все варианты под такой запрос.")
            }
        }
    }

    public struct Result: Sendable {
        public var picks: [ReadNextPick]
        /// Сколько книг подходит под запрос (до «уже показанных»).
        public var matching: Int
        /// Спрятано «Не сейчас» и «Не интересно».
        public var hidden: Int
        public var empty: Empty?
    }

    /// Подбор, разложенный по порядку: считается раз на запрос, а страницы («Ещё варианты»)
    /// берутся из него без пересчёта.
    public struct Ranking: Sendable {
        let ordered: [Scored]
        let request: ReadNextRequest
        let days: DayCounter
        /// Сколько книг подходит под запрос.
        public let matching: Int
        /// Спрятано «Не сейчас» и «Не интересно».
        public let hidden: Int
        let empty: Empty?

        /// Первые `count` книг по порядку — им векторы аннотаций считаются в первую очередь.
        public func top(_ count: Int) -> [BookRecord] {
            ordered.prefix(count).map(\.candidate.book)
        }

        /// До `limit` книг, без `excluding` (уже показанные).
        public func page(excluding: Set<UUID> = [], limit: Int = pageSize) -> Result {
            if let empty { return Result(picks: [], matching: matching, hidden: hidden, empty: empty) }
            // Разнообразию хватает верха списка — дальше не смотрим.
            let window = ReadNext.window(limit)
            var rest: [Scored] = []
            for item in ordered where !excluding.contains(item.candidate.book.id) {
                rest.append(item)
                if rest.count >= window { break }
            }
            guard !rest.isEmpty else { return Result(picks: [], matching: matching, hidden: hidden, empty: .exhausted) }
            let chosen = diverse(rest, limit: limit)
            return Result(picks: chosen.map { ReadNext.pick($0, request: request, days: days) },
                          matching: matching, hidden: hidden, empty: nil)
        }
    }

    /// Выдача: до `limit` книг, без `excluding` (уже показанные — для «Ещё варианты»).
    public static func pick(
        _ books: [BookRecord], request: ReadNextRequest, context: ReadNextContext,
        excluding: Set<UUID> = [], limit: Int = pageSize
    ) -> Result {
        rank(books, request: request, context: context).page(excluding: excluding, limit: limit)
    }

    /// Все подходящие под запрос книги по порядку.
    public static func rank(_ books: [BookRecord], request: ReadNextRequest, context: ReadNextContext) -> Ranking {
        let days = DayCounter(now: context.now, calendar: context.calendar)
        func empty(_ reason: Empty, hidden: Int) -> Ranking {
            Ranking(ordered: [], request: request, days: days, matching: 0, hidden: hidden, empty: reason)
        }
        let pool = candidates(books, context: context)
        var list = pool.list
        if !request.moods.contains(.continueStarted) { list.removeAll { $0.kind == .inProgress } }
        guard !list.isEmpty else { return empty(.nothingToRead, hidden: pool.hidden) }

        // Отборы по порядку: первый, после которого никого не осталось, — причина пустоты.
        if !request.formats.isEmpty {
            list.removeAll { !request.formats.contains(ReadNextRequest.Format.of($0.book)) }
            if list.isEmpty { return empty(.filteredOut(.formats), hidden: pool.hidden) }
        }
        for mood in [ReadNextRequest.Mood.continueStarted, .series, .foreign] where request.moods.contains(mood) {
            switch mood {
            case .continueStarted: list.removeAll { !$0.kind.isStarted }
            case .series: list.removeAll { Shelf.seriesKey($0.book.series) == nil }
            case .foreign: list.removeAll { !isForeign($0.book, readerLanguage: context.readerLanguage) }
            default: break
            }
            if list.isEmpty { return empty(.filteredOut(.mood(mood)), hidden: pool.hidden) }
        }

        let scorer = Scorer(books: books, request: request, context: context)
        var scored = list.map(scorer.score)
        sort(&scored)
        // Сходство аннотаций — дорогое: только для лучших по остальным признакам. Оно только
        // прибавляет, так что книги за пределами пула ниже любой из пула и после него.
        if scorer.hasLikedVectors {
            for index in scored.indices.prefix(embeddingPool) { scorer.addEmbedding(to: &scored[index]) }
            sort(&scored)
        }
        return Ranking(ordered: scored, request: request, days: days, matching: scored.count, hidden: pool.hidden, empty: nil)
    }

    /// Сколько верхних книг смотрит разнообразие на страницу.
    static func window(_ limit: Int) -> Int { max(limit * 12, 60) }

    // MARK: - Кандидаты

    /// Класс, а не структура: запись книги большая, а кандидатов сортируют и переставляют.
    final class Candidate: Sendable {
        let book: BookRecord
        let kind: ReadNextKind
        /// Первая на полке книга цикла, который не начинали.
        let seriesStart: Bool
        /// Когда открывали или читали в последний раз.
        let lastTouched: Date?

        init(book: BookRecord, kind: ReadNextKind, seriesStart: Bool, lastTouched: Date?) {
            self.book = book
            self.kind = kind
            self.seriesStart = seriesStart
            self.lastTouched = lastTouched
        }
    }

    /// Непрочитанные, брошенные, следующие в цикле и начатые (их берёт только «продолжить
    /// начатое»). Без дочитанных, спрятанных и открытых сегодня. Из цикла — только одна
    /// книга: следующая, если цикл читаете, иначе первая на полке; пятую книгу непочатого
    /// цикла не предлагаем.
    static func candidates(_ books: [BookRecord], context: ReadNextContext) -> (list: [Candidate], hidden: Int) {
        var groups: [String: [BookRecord]] = [:]
        for book in books {
            if let key = Shelf.seriesKey(book.series) { groups[key, default: []].append(book) }
        }
        // Цикл → какую книгу из него можно предложить и как.
        var seriesPick: [String: (id: UUID, next: Bool)] = [:]
        for (key, members) in groups where members.count > 1 {
            // Порядок записей на входе не должен менять выдачу — равные номера решает id.
            let ordered = Shelf.seriesBooks(of: members[0], in: members.sorted { idPrecedes($0.id, $1.id) })
            let engaged = ordered.contains { $0.isFinished || $0.progression > startedAbove }
            if engaged {
                guard let next = SeriesStack(name: key, books: ordered).next else { continue }
                // Прошлую книгу цикла оценили на 1–2 — продолжение не навязываем.
                let disliked = (ordered.last { $0.isFinished }?.rating).map { $0 <= 2 } ?? false
                seriesPick[key] = (next.id, !disliked)
            } else if let first = ordered.first(where: { !$0.isFinished }) {
                seriesPick[key] = (first.id, false)
            }
        }

        var list: [Candidate] = []
        var hidden = 0
        let days = DayCounter(now: context.now, calendar: context.calendar)
        for book in books where !book.isFinished {
            if let mark = book.readNextMark, mark.hides(at: context.now) {
                hidden += 1
                continue
            }
            let touched = [book.openedAt, book.progressUpdatedAt, context.lastRead[book.id]].compactMap { $0 }.max()
            if let touched, days.isToday(touched) { continue }
            if book.progression > startedAbove {
                let idle = touched.map(days.since) ?? Int.max
                let abandoned = book.progression < abandonedBelow && idle >= abandonedAfterDays
                list.append(Candidate(book: book, kind: abandoned ? .abandoned : .inProgress, seriesStart: false, lastTouched: touched))
                continue
            }
            if let key = Shelf.seriesKey(book.series), (groups[key]?.count ?? 0) > 1 {
                // Цикл: только та книга, которую из него можно предложить.
                guard let chosen = seriesPick[key], chosen.id == book.id else { continue }
                list.append(Candidate(book: book, kind: chosen.next ? .nextInSeries : .unread,
                                      seriesStart: !chosen.next && !groupEngaged(groups[key]!), lastTouched: touched))
                continue
            }
            list.append(Candidate(book: book, kind: .unread, seriesStart: false, lastTouched: touched))
        }
        return (list, hidden)
    }

    private static func groupEngaged(_ members: [BookRecord]) -> Bool {
        members.contains { $0.isFinished || $0.progression > startedAbove }
    }

    /// Книга на другом языке, чем читатель (без учёта региона).
    public static func isForeign(_ book: BookRecord, readerLanguage: String) -> Bool {
        guard let language = book.language.flatMap(baseLanguage), !language.isEmpty else { return false }
        return language != baseLanguage(readerLanguage)
    }

    static func baseLanguage(_ code: String) -> String {
        String(code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Карточка «Напомнить перед чтением» есть только у книг с текстом в обычной читалке.
    static func supportsReminder(_ book: BookRecord) -> Bool {
        !book.format.isAudio && !book.isComic && book.format != .pdf && book.format != .djvu
    }

    // MARK: - Порядок и разнообразие

    /// Причина с её классом (0 — срок, 1 — состояние книги, 2 — остальное) и вкладом в оценку.
    struct Weighed: Sendable {
        let reason: ReadNextReason
        let rank: Int
        let weight: Double
        var isSimilarity = false
    }

    /// Сходство с одной оценённой книгой: автор или цикл, жанры (0…1 каждое) и самый редкий
    /// общий жанр (номер в словаре тегов подбора).
    struct Likeness {
        let index: Int
        let author: Double
        let tags: Double
        let genre: Int?
    }

    struct Scored: Sendable {
        let candidate: Candidate
        var score: Double
        var reasons: [Weighed]
        var timeReason: ReadNextReason?
        let minutesLeft: Double?
        /// Срок «дочитать к»: такие книги идут первыми, ближний срок — раньше.
        let deadline: Date?
        /// Ключи для разнообразия.
        let series: String?
        /// Первый тег книги — номером словаря подбора.
        let genre: Int?
        /// Вклад сходства с понравившимися в оценку.
        var similarity: Double
    }

    /// Порядок выдачи: книги со сроком первыми (ближний срок раньше), дальше по оценке, при
    /// равной — недавно добавленная, затем по id: одинаковый вход — одинаковый порядок.
    /// Сортируются ключи, а не сами оценки: так не копируются причины тысяч кандидатов.
    static func sort(_ list: inout [Scored]) {
        struct Key {
            let deadline: Double
            let score: Double
            let added: Double
            let id: UUID
            let index: Int
        }
        let keys = list.indices.map { index in
            let item = list[index]
            return Key(deadline: item.deadline?.timeIntervalSinceReferenceDate ?? .infinity, score: item.score,
                       added: item.candidate.book.addedAt.timeIntervalSinceReferenceDate, id: item.candidate.book.id, index: index)
        }.sorted { a, b in
            if a.deadline != b.deadline { return a.deadline < b.deadline }
            if a.score != b.score { return a.score > b.score }
            if a.added != b.added { return a.added > b.added }
            return idPrecedes(a.id, b.id)
        }
        list = keys.map { list[$0.index] }
    }

    /// Порядок id — как у строк `uuidString`, но без строк.
    static func idPrecedes(_ a: UUID, _ b: UUID) -> Bool {
        withUnsafeBytes(of: a.uuid) { x in withUnsafeBytes(of: b.uuid) { y in x.lexicographicallyPrecedes(y) } }
    }

    /// Жадно: лучшая книга, затем лучшая с поправкой на уже выбранные — второй книге того
    /// же автора нужно быть заметно лучше, второй из того же цикла не бывает. Книги со
    /// сроком — раньше остальных.
    static func diverse(_ sorted: [Scored], limit: Int) -> [Scored] {
        // Авторы — ключами, только у тех, кто дошёл до отбора.
        var rest = sorted.prefix(window(limit)).map { ($0, Set($0.candidate.book.authors.compactMap(authorKey))) }
        var chosen: [(Scored, Set<String>)] = []
        while chosen.count < limit, !rest.isEmpty {
            var best: (index: Int, value: Double, due: Bool)?
            for (index, item) in rest.enumerated() {
                let value = item.0.score - penalty(item, chosen)
                let due = item.0.deadline != nil
                guard value.isFinite else { continue }
                if let current = best, current.due && !due || current.due == due && value <= current.value { continue }
                best = (index, value, due)
            }
            guard let best else { break }
            chosen.append(rest.remove(at: best.index))
        }
        return chosen.map(\.0)
    }

    static func penalty(_ entry: (Scored, Set<String>), _ chosen: [(Scored, Set<String>)]) -> Double {
        let (item, authors) = entry
        var value = 0.0
        for (other, otherAuthors) in chosen {
            if let series = item.series, series == other.series { return .infinity }
            if !authors.isDisjoint(with: otherAuthors) { value += 0.5 }
            if let genre = item.genre, genre == other.genre { value += 0.1 }
        }
        if item.candidate.kind == .abandoned, chosen.filter({ $0.0.candidate.kind == .abandoned }).count >= 2 { value += 0.15 }
        return value
    }

    /// «Стругацкий Аркадий» и «Аркадий Стругацкий» — один ключ.
    static func authorKey(_ name: String) -> String? {
        let words = folded(name).split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "." }).sorted()
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    static func tagKey(_ tag: String) -> String? {
        let value = folded(tag).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Строчные, «ё» как «е».
    static func folded(_ text: String) -> String {
        let lower = text.lowercased()
        return lower.contains(Character("ё")) ? String(lower.map { $0 == "ё" ? "е" : $0 }) : lower
    }

    /// Скалярное произведение нормированных векторов — косинус.
    static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return Double(result)
    }
}
