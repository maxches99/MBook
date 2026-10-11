import Foundation
import MBookDomain

/// «Цитаты возвращаются»: каждый день несколько старых цитат из разных книг.
/// Интервальное повторение без оценок: показанная цитата уходит на неделю, потом
/// на две, на месяц и дальше; «реже» растягивает интервалы втрое, «никогда»
/// убирает цитату из подборки. Подборка дня зависит только от цитат, истории
/// показов и даты — поэтому экран, виджет и уведомление показывают одно и то же.
public enum QuoteDigest {
    public static let defaultCount = 5
    /// Цитаты длиннее в подборку не берём — это уже глава, а не цитата.
    public static let maxLength = 600

    public enum Frequency: String, Codable, Sendable {
        case normal, less, never
    }

    public struct Candidate: Hashable, Sendable {
        public let id: UUID
        public let bookID: UUID
        /// Отмечена особо: заметкой или цветом, отличным от жёлтого по умолчанию.
        /// Признака «важно» у цитат нет — это ближайшее.
        public let isMarked: Bool
        public let createdAt: Date
        /// Ключи тегов цитаты — для подборки только по выбранным тегам (ADR-072).
        public let tagKeys: Set<String>

        public init(id: UUID, bookID: UUID, isMarked: Bool, createdAt: Date, tagKeys: Set<String> = []) {
            self.id = id
            self.bookID = bookID
            self.isMarked = isMarked
            self.createdAt = createdAt
            self.tagKeys = tagKeys
        }

        public init(_ highlight: Highlight, bookID: UUID) {
            self.init(
                id: highlight.id, bookID: bookID,
                isMarked: highlight.color != .yellow || !(highlight.note?.trimmed.isEmpty ?? true) || !highlight.tags.isEmpty,
                createdAt: highlight.createdAt,
                tagKeys: highlight.tagKeys
            )
        }
    }

    /// Подборка только из цитат с любым из выбранных тегов. Пустой выбор — все цитаты;
    /// выбранных тегов больше ни у одной цитаты нет (сняли, удалили) — тоже все, чтобы
    /// подборка не опустела молча.
    public static func filtered(_ candidates: [Candidate], tags: [String]) -> [Candidate] {
        let keys = Set(tags.map(HighlightTags.key).filter { !$0.isEmpty })
        guard !keys.isEmpty else { return candidates }
        let matching = candidates.filter { !$0.tagKeys.isDisjoint(with: keys) }
        return matching.isEmpty ? candidates : matching
    }

    public struct State: Codable, Hashable, Sendable {
        public var lastShown: String?
        public var timesShown: Int
        public var frequency: Frequency
        /// Когда меняли «реже» / «никогда» — для слияния с другими устройствами (ADR-074).
        public var frequencyChangedAt: Date?

        public init(lastShown: String? = nil, timesShown: Int = 0, frequency: Frequency = .normal, frequencyChangedAt: Date? = nil) {
            self.lastShown = lastShown
            self.timesShown = timesShown
            self.frequency = frequency
            self.frequencyChangedAt = frequencyChangedAt
        }
    }

    /// История показов этого устройства: состояние цитат и подборки последних дней
    /// (ключ — день «yyyy-MM-dd» в своём поясе).
    public struct History: Codable, Hashable, Sendable {
        public var states: [UUID: State] = [:]
        public var days: [String: [UUID]] = [:]

        public init(states: [UUID: State] = [:], days: [String: [UUID]] = [:]) {
            self.states = states
            self.days = days
        }

        public func frequency(of id: UUID) -> Frequency { states[id]?.frequency ?? .normal }

        public mutating func setFrequency(_ frequency: Frequency, for id: UUID, at date: Date = Date()) {
            states[id, default: State()].frequency = frequency
            states[id, default: State()].frequencyChangedAt = date
            // «Больше не показывать» — и из сегодняшней подборки тоже.
            if frequency == .never { for (day, ids) in days { days[day] = ids.filter { $0 != id } } }
        }

        /// Подборку дня показали: цитаты уходят на свой интервал. Хранится две
        /// недели подборок — больше для «без повторов подряд» не нужно.
        public mutating func record(_ ids: [UUID], day: String) {
            guard days[day] == nil else { return }
            days[day] = ids
            for id in ids {
                states[id, default: State()].lastShown = day
                states[id, default: State()].timesShown += 1
            }
            for old in days.keys.sorted().dropLast(14) { days[old] = nil }
        }

        /// История двух устройств (ADR-074). У цитаты: последний показ — поздний, число
        /// показов — большее (одна и та же подборка на iPhone и Mac — один показ, а не
        /// два: интервалы не растягиваются вдвое), «реже» / «никогда» — у поздней
        /// правки, при равных — строже. Подборка дня, собранная на двух устройствах
        /// по-разному (до синхронизации), — одна из них по порядку id: дальше оба
        /// показывают одно и то же. Коммутативно и идемпотентно.
        public static func merged(_ a: History, _ b: History) -> History {
            var result = a
            for (id, other) in b.states {
                guard let mine = result.states[id] else { result.states[id] = other; continue }
                var state = mine
                state.lastShown = [mine.lastShown, other.lastShown].compactMap { $0 }.max()
                state.timesShown = max(mine.timesShown, other.timesShown)
                func strictness(_ f: Frequency) -> Int { f == .never ? 2 : f == .less ? 1 : 0 }
                let x = (mine.frequencyChangedAt ?? .distantPast, strictness(mine.frequency))
                let y = (other.frequencyChangedAt ?? .distantPast, strictness(other.frequency))
                if y > x {
                    state.frequency = other.frequency
                    state.frequencyChangedAt = other.frequencyChangedAt
                }
                result.states[id] = state
            }
            for (day, ids) in b.days {
                guard let mine = result.days[day], mine != ids else { result.days[day] = ids; continue }
                let key = { (list: [UUID]) in list.map(\.uuidString).joined(separator: ",") }
                result.days[day] = key(mine) <= key(ids) ? mine : ids
            }
            for old in result.days.keys.sorted().dropLast(14) { result.days[old] = nil }
            return result
        }
    }

    /// Через сколько дней показанную цитату можно показать снова.
    public static func interval(timesShown: Int, frequency: Frequency) -> Int {
        let steps = [7, 14, 30, 60, 120, 240]
        let base = timesShown <= 0 ? 0 : steps[min(timesShown - 1, steps.count - 1)]
        return frequency == .less ? base * 3 : base
    }

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Подборка на день. Уже записанная — как есть (без цитат «больше не
    /// показывать» и удалённых); иначе — новая:
    ///
    /// - «никогда» не берём; вчерашние не берём (без повторов подряд);
    /// - сначала те, чей интервал вышел, по тому, насколько он просрочен, —
    ///   ни разу не показанные считаются по возрасту; отмеченные цветом или
    ///   заметкой — выше, «реже» — ниже; равные — в порядке, перемешанном по дню;
    /// - по одной из книги, пока хватает книг; потом — сколько останется;
    /// - если просроченных меньше, чем нужно, добираем давно не показанными.
    public static func select(
        _ candidates: [Candidate],
        history: History,
        on date: Date,
        count: Int = defaultCount,
        calendar: Calendar = .current
    ) -> [UUID] {
        let day = dayKey(date, calendar: calendar)
        let alive = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let recorded = history.days[day] {
            return recorded.filter { alive[$0] != nil && history.frequency(of: $0) != .never }
        }
        let today = calendar.startOfDay(for: date)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today).map { dayKey($0, calendar: calendar) } ?? ""
        let shownYesterday = Set(history.days[yesterday] ?? [])

        struct Scored { let candidate: Candidate; let due: Bool; let score: Double }
        var pool: [Scored] = []
        for candidate in candidates {
            let state = history.states[candidate.id] ?? State()
            guard state.frequency != .never, !shownYesterday.contains(candidate.id), state.lastShown != day else { continue }
            let jitter = Self.jitter(day: day, id: candidate.id)
            var score: Double
            var due: Bool
            if let last = state.lastShown, let lastDate = Self.date(fromKey: last, calendar: calendar) {
                let since = calendar.dateComponents([.day], from: lastDate, to: today).day ?? 0
                let interval = Self.interval(timesShown: state.timesShown, frequency: state.frequency)
                due = since >= interval
                score = min(Double(since - interval) / Double(max(interval, 1)), 3)
            } else {
                // Ни разу не показывали: чем старше цитата, тем раньше.
                let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: candidate.createdAt), to: today).day ?? 0
                due = true
                score = min(Double(max(age, 0)) / 30, 3)
            }
            if candidate.isMarked { score += 1.5 }
            if state.frequency == .less { score -= 1 }
            score += jitter
            pool.append(Scored(candidate: candidate, due: due, score: score))
        }
        func ordered(_ list: [Scored]) -> [Scored] {
            list.sorted { ($0.score, $0.candidate.id.uuidString) > ($1.score, $1.candidate.id.uuidString) }
        }
        let dueList = ordered(pool.filter(\.due))
        // Добор: давно показанные, чей интервал ещё не вышел, — самые давние первыми.
        let rest = pool.filter { !$0.due }.sorted { a, b in
            let x = history.states[a.candidate.id]?.lastShown ?? ""
            let y = history.states[b.candidate.id]?.lastShown ?? ""
            return (x, -a.score, a.candidate.id.uuidString) < (y, -b.score, b.candidate.id.uuidString)
        }

        var picked: [Candidate] = []
        var books: Set<UUID> = []
        for list in [dueList, rest] {
            // Сначала по одной из книги, потом — что осталось.
            for pass in 0..<2 {
                for item in list where picked.count < count && !picked.contains(item.candidate) {
                    if pass == 0, books.contains(item.candidate.bookID) { continue }
                    picked.append(item.candidate)
                    books.insert(item.candidate.bookID)
                }
            }
            if picked.count >= count { break }
        }
        return picked.map(\.id)
    }

    /// Подборки на несколько дней вперёд — для виджета и уведомлений. Каждый
    /// день считается так, будто предыдущий уже показали; когда день настанет,
    /// `select` с настоящей историей даст то же самое, если цитаты не менялись.
    public static func plan(
        _ candidates: [Candidate],
        history: History,
        from date: Date,
        days: Int,
        count: Int = defaultCount,
        calendar: Calendar = .current
    ) -> [(day: String, ids: [UUID])] {
        var history = history
        var result: [(String, [UUID])] = []
        let start = calendar.startOfDay(for: date)
        for offset in 0..<max(days, 0) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { continue }
            let key = dayKey(day, calendar: calendar)
            let ids = select(candidates, history: history, on: day, count: count, calendar: calendar)
            history.record(ids, day: key)
            result.append((key, ids))
        }
        return result
    }

    static func date(fromKey key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Детерминированный «случай» по дню и цитате, 0..<1: FNV-1a, потому что
    /// Hasher в Swift со случайным зерном на каждый запуск.
    static func jitter(day: String, id: UUID) -> Double {
        let hash = "\(day)|\(id.uuidString)".utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return Double(hash % 10_000) / 10_000
    }

    // MARK: - Файл

    public static func load(from url: URL) -> History {
        guard let data = try? Data(contentsOf: url) else { return History() }
        return (try? JSONDecoder().decode(History.self, from: data)) ?? History()
    }

    public static func save(_ history: History, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(history).write(to: url, options: .atomic)
    }
}
