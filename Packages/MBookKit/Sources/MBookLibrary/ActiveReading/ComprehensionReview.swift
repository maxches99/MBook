import Foundation

/// Возврат к неусвоенному (ADR-110): вопросы, на которые ответили неверно или
/// частично, уходят в интервальное повторение — то же SM-2, что у словарика
/// (ADR-039, `ReviewCard`). Верно с первого раза — в повторение не идёт.
public enum ComprehensionReview {
    /// Вопросов за заход — не больше: повторение не должно становиться экзаменом.
    public static let perSession = 10

    /// Расписание после первого ответа в конце главы.
    /// - верно — nil, повторять незачем;
    /// - частично — как «помню» в первый раз: через день, следующий верный ответ —
    ///   через шесть дней (≈ неделя);
    /// - неверно — «не помню»: лёгкость ниже, но не сегодня, а завтра: ответ по
    ///   тексту читатель только что видел, спрашивать его тем же вечером бессмысленно.
    public static func schedule(after verdict: QuizVerdict, at now: Date, calendar: Calendar = .current) -> ReviewCard? {
        switch verdict {
        case .correct:
            return nil
        case .partial:
            return ReviewCard().reviewed(.remembered, at: now, calendar: calendar)
        case .wrong:
            var card = ReviewCard().reviewed(.forgot, at: now, calendar: calendar)
            card.due = tomorrow(now, calendar: calendar)
            return card
        }
    }

    /// Ответ при повторении: верно — интервал растёт (1 → 6 → ×лёгкость),
    /// частично или неверно — с начала, снова завтра.
    public static func reviewed(_ card: ReviewCard, verdict: QuizVerdict, at now: Date, calendar: Calendar = .current) -> ReviewCard {
        switch verdict {
        case .correct:
            return card.reviewed(.remembered, at: now, calendar: calendar)
        case .partial, .wrong:
            var next = card.reviewed(.forgot, at: now, calendar: calendar)
            next.due = tomorrow(now, calendar: calendar)
            return next
        }
    }

    static func tomorrow(_ now: Date, calendar: Calendar) -> Date {
        calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
    }

    /// Усвоено: дважды подряд верно при повторении — интервал вырос до недели и дальше.
    public static func isMastered(_ record: QuizRecord) -> Bool {
        guard let card = record.card else { return record.firstVerdict == .correct }
        return card.repetitions >= 2
    }

    /// Вопрос из какой-то книги, срок которого настал.
    public struct DueItem: Sendable, Identifiable, Equatable {
        public var bookID: UUID
        public var record: QuizRecord
        public var id: String { bookID.uuidString + "|" + record.id }

        public init(bookID: UUID, record: QuizRecord) {
            self.bookID = bookID
            self.record = record
        }
    }

    /// На сегодня: вопросы в повторении со сроком сегодня или раньше; самые давние
    /// первыми, не больше `limit`.
    public static func due(_ books: [(id: UUID, state: ActiveReadingState)], on date: Date = Date(),
                           limit: Int = perSession, calendar: Calendar = .current) -> [DueItem] {
        let items = books.flatMap { book in
            book.state.records.compactMap { record -> DueItem? in
                guard let card = record.card, card.isDue(on: date, calendar: calendar) else { return nil }
                return DueItem(bookID: book.id, record: record)
            }
        }
        return Array(items.sorted { a, b in
            (a.record.card?.due ?? .distantPast, a.id) < (b.record.card?.due ?? .distantPast, b.id)
        }.prefix(max(limit, 0)))
    }

    /// Ближайший срок после сегодняшнего дня — на него ставится уведомление.
    public static func nextDue(_ books: [(id: UUID, state: ActiveReadingState)], after date: Date,
                               calendar: Calendar = .current) -> Date? {
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) ?? date
        return books.flatMap(\.state.records).compactMap(\.card?.due).filter { $0 >= end }.min()
    }
}

/// Статистика понимания по книге: по первым ответам в конце главы.
public struct ComprehensionStats: Sendable, Equatable {
    public var asked: Int
    public var answered: Int
    public var skipped: Int
    public var correct: Int
    public var partial: Int
    public var wrong: Int
    /// В повторении и ещё не усвоено.
    public var inReview: Int
    public var mastered: Int
    /// По типам вопросов: доля понимания, nil — ответов этого типа нет.
    public var byKind: [QuizKind: Double]
    /// По главам: доля понимания, только главы с ответами.
    public var byChapter: [(spine: Int, title: String, score: Double)]

    public init(state: ActiveReadingState) {
        let records = state.records
        asked = records.count
        let answered = records.filter(\.isAnswered)
        self.answered = answered.count
        skipped = records.filter { $0.skipped && !$0.isAnswered }.count
        correct = answered.filter { $0.firstVerdict == .correct }.count
        partial = answered.filter { $0.firstVerdict == .partial }.count
        wrong = answered.filter { $0.firstVerdict == .wrong }.count
        mastered = answered.filter { $0.card != nil && ComprehensionReview.isMastered($0) }.count
        inReview = answered.filter { $0.card != nil && !ComprehensionReview.isMastered($0) }.count
        var kinds: [QuizKind: Double] = [:]
        for kind in QuizKind.allCases {
            let own = answered.filter { $0.question.kind == kind }
            if !own.isEmpty { kinds[kind] = Self.score(own) }
        }
        byKind = kinds
        byChapter = state.chapters.compactMap { chapter in
            let own = chapter.questions.filter(\.isAnswered)
            return own.isEmpty ? nil : (chapter.spine, chapter.title, Self.score(own))
        }
    }

    /// Понимание, 0…1: верно — 1, частично — ½. nil — ответов нет.
    public var score: Double? {
        answered == 0 ? nil : (Double(correct) + Double(partial) * 0.5) / Double(answered)
    }

    /// Самый слабый тип вопросов — подсказка, на что обращать внимание.
    public var weakestKind: QuizKind? {
        guard byKind.count > 1 else { return nil }
        let sorted = byKind.sorted { ($0.value, $0.key.rawValue) < ($1.value, $1.key.rawValue) }
        guard let first = sorted.first, let last = sorted.last, last.value - first.value >= 0.25 else { return nil }
        return first.key
    }

    static func score(_ records: [QuizRecord]) -> Double {
        let values = records.compactMap(\.firstVerdict).map(\.score)
        return values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    public static func == (lhs: ComprehensionStats, rhs: ComprehensionStats) -> Bool {
        lhs.asked == rhs.asked && lhs.answered == rhs.answered && lhs.skipped == rhs.skipped && lhs.correct == rhs.correct
            && lhs.partial == rhs.partial && lhs.wrong == rhs.wrong && lhs.inReview == rhs.inReview && lhs.mastered == rhs.mastered
            && lhs.byKind == rhs.byKind && lhs.byChapter.map(\.spine) == rhs.byChapter.map(\.spine)
    }
}
