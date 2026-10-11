import Foundation

// MARK: - Выученные слова (ADR-039, ADR-065, ADR-087)

extension ReviewCard {
    /// Слово выучено, когда его вспомнили несколько раз подряд или интервал повторения
    /// перевалил за три недели. Тот же порог, что у подсказок над строкой (ADR-065):
    /// выученное слово подсказки не получает и в сложности книги считается знакомым.
    public static let learnedRepetitions = 4
    public static let learnedInterval = 21

    public var isLearned: Bool {
        repetitions >= Self.learnedRepetitions || interval >= Self.learnedInterval
    }

    /// Когда карточка стала выученной: журнал повторений проигрывается от начала, и
    /// берётся первое повторение, после которого порог взят. Карточка старой версии без
    /// журнала, уже выученная, — по последнему повторению: точнее не узнать. nil — не выучена.
    public func learnedAt(calendar: Calendar = .current) -> Date? {
        guard isLearned else { return nil }
        guard let log, !log.isEmpty else { return lastReviewedAt }
        var card = base.map(ReviewCard.init) ?? ReviewCard()
        if card.isLearned { return card.lastReviewedAt ?? lastReviewedAt }
        let after = base?.lastReviewedAt ?? .distantPast
        for event in log.sorted() where event.at > after {
            card = card.stepped(event.remembered ? .remembered : .forgot, at: event.at, calendar: calendar)
            if card.isLearned { return event.at }
        }
        return lastReviewedAt
    }
}

// MARK: - Сложность книги для читателя (ADR-087)

/// Насколько книга трудна именно этому читателю: по доле слов текста, которых он
/// не знает. Пороги — из исследований чтения на иностранном языке: при 98 % знакомых
/// слов читают без словаря, при 95 % — со словарём, но связно, ниже — продираются.
public enum ReadingDifficulty: String, Codable, CaseIterable, Sendable, Hashable {
    case easy, fit, hard

    public var title: String {
        switch self {
        case .easy: String(localized: "легко")
        case .fit: String(localized: "в самый раз")
        case .hard: String(localized: "трудно")
        }
    }

    /// Доля незнакомых слов (0…1) → оценка.
    public static func of(unknownShare: Double) -> ReadingDifficulty {
        if unknownShare <= 0.02 { return .easy }
        if unknownShare <= 0.05 { return .fit }
        return .hard
    }
}

// MARK: - Словарный запас по месяцам (ADR-087)

/// Рост словарного запаса для статистики: выученные слова словарика (по журналу
/// повторений) и слова, отмеченные «знаю» в подсказках. Слово, которое и выучено, и
/// отмечено, считается один раз — по более ранней дате.
public enum VocabularyGrowth {
    public struct Month: Hashable, Sendable, Identifiable {
        /// Первое число месяца.
        public let start: Date
        /// Прибавилось за месяц.
        public let added: Int
        /// Всего к концу месяца.
        public let total: Int
        public var id: Date { start }
    }

    /// Знакомое слово: язык и ключ — чтобы «gift» в английском и немецком были разными.
    public struct Mark: Hashable, Sendable {
        public let language: String
        public let key: String
        /// nil — дата неизвестна (отмечено до того, как даты стали записываться):
        /// такие слова — в начальном запасе, до первого месяца.
        public let date: Date?

        public init(language: String, key: String, date: Date?) {
            self.language = language
            self.key = key
            self.date = date
        }
    }

    /// Выученные слова словарика как отметки. Язык — слова, иначе книги, иначе пусто.
    public static func learnedMarks(_ words: [(word: VocabularyWord, bookLanguage: String?)], calendar: Calendar = .current) -> [Mark] {
        words.compactMap { item in
            guard let date = item.word.card.learnedAt(calendar: calendar) else { return nil }
            let language = baseLanguage(item.word.language ?? item.bookLanguage) ?? ""
            return Mark(language: language, key: item.word.key, date: date)
        }
    }

    /// По месяцам от первого месяца с датой до `now`, без пропусков. Пусто — слов нет.
    public static func months(_ marks: [Mark], now: Date = Date(), calendar: Calendar = .current) -> (initial: Int, months: [Month]) {
        var earliest: [String: Date?] = [:]
        for mark in marks {
            let id = mark.language + "\u{1}" + mark.key
            if let existing = earliest[id] {
                // nil (неизвестно когда) — раньше любой даты.
                guard let current = existing, let date = mark.date else { earliest[id] = .some(nil); continue }
                earliest[id] = .some(min(current, date))
            } else {
                earliest[id] = .some(mark.date)
            }
        }
        let initial = earliest.values.filter { $0 == nil }.count
        let dates = earliest.values.compactMap { $0 }
        guard let first = dates.min() else { return (initial, []) }
        var counts: [Date: Int] = [:]
        for date in dates {
            let month = calendar.dateInterval(of: .month, for: date)?.start ?? date
            counts[month, default: 0] += 1
        }
        var result: [Month] = []
        var total = initial
        var month = calendar.dateInterval(of: .month, for: first)?.start ?? first
        let last = calendar.dateInterval(of: .month, for: max(now, dates.max() ?? now))?.start ?? now
        while month <= last {
            let added = counts[month] ?? 0
            total += added
            result.append(Month(start: month, added: added, total: total))
            guard let next = calendar.date(byAdding: .month, value: 1, to: month) else { break }
            month = next
        }
        return (initial, result)
    }

    static func baseLanguage(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        let identifier = code.replacingOccurrences(of: "_", with: "-")
        let base = Locale(identifier: identifier).language.languageCode?.identifier
            ?? String(identifier.split(separator: "-").first ?? "")
        return base.isEmpty ? nil : base.lowercased()
    }
}
