import Foundation

/// Виды виджетов MBook (ADR-080): приложение перезагружает только те, чьи данные
/// в снимке поменялись. Строки — `kind` в расширении, менять их нельзя: система
/// по ним узнаёт уже поставленные виджеты.
public enum WidgetKind: String, CaseIterable, Sendable {
    /// Книга и цель дня: главный экран, экран блокировки, StandBy.
    case continueReading = "continue-reading"
    case quoteOfTheDay = "quote-of-the-day"
    /// «Слово дня» из словарика, без слов — цитата дня.
    case wordOfTheDay = "word-of-the-day"
}

extension WidgetSnapshot {
    /// Какие виды виджетов задевает переход от старого снимка к новому.
    public static func changedKinds(from old: WidgetSnapshot, to new: WidgetSnapshot) -> Set<WidgetKind> {
        var kinds: Set<WidgetKind> = []
        if old.current != new.current || old.recent != new.recent || old.todaySeconds != new.todaySeconds
            || old.goalMinutes != new.goalMinutes || old.streak != new.streak {
            kinds.insert(.continueReading)
        }
        if old.quotes != new.quotes || old.daily != new.daily {
            // Виджет слова без слов показывает цитату дня.
            kinds.formUnion([.quoteOfTheDay, .wordOfTheDay])
        }
        if old.dailyWords != new.dailyWords { kinds.insert(.wordOfTheDay) }
        return kinds
    }

    /// Книга для виджета: текущая, а если её скрывает фокус — следующая из недавних.
    /// Всё скрыто — nil, виджет показывает цель дня.
    public func reading(under focus: FocusFilter?) -> Book? {
        guard let focus else { return current }
        return ([current].compactMap { $0 } + (recent ?? [])).first { !focus.hides($0.traits) }
    }

    /// Слово дня: из плана на этот день, а после конца плана (приложение не
    /// открывали неделю) — по кругу из того же плана, одно на весь день.
    public func word(for date: Date, calendar: Calendar = .current) -> Word? {
        guard let dailyWords, !dailyWords.isEmpty else { return nil }
        if let word = dailyWords[QuoteDigest.dayKey(date, calendar: calendar)] { return word }
        let pool = Set(dailyWords.values).sorted { ($0.term, $0.id.uuidString) < ($1.term, $1.id.uuidString) }
        let reference = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        let day = abs(calendar.dateComponents([.day], from: reference, to: calendar.startOfDay(for: date)).day ?? 0)
        return pool[(day &* 7_919) % pool.count]
    }
}

extension FocusFilter {
    /// Скрывает ли фокус книгу виджета. Полку фокуса виджет не знает (коллекции
    /// живут в библиотеке) — только отбор статей, фанфиков и загрузок.
    public func hides(_ traits: WidgetSnapshot.Book.Traits?) -> Bool {
        guard let traits else { return false }
        return (hideArticles && traits.article) || (hideFanfics && traits.fanfic) || (hideDownloads && traits.download)
    }

    /// Поменялось ли для виджетов: тема, полка и уведомления их не касаются —
    /// перезагружать их незачем.
    public static func widgetsDiffer(_ old: FocusFilter?, _ new: FocusFilter?) -> Bool {
        func key(_ filter: FocusFilter?) -> [Bool] {
            [filter?.hideArticles ?? false, filter?.hideFanfics ?? false, filter?.hideDownloads ?? false]
        }
        return key(old) != key(new)
    }
}

// MARK: - Что показать

/// Что показывают маленькие виджеты чтения — кольцо, строка и прямоугольник
/// экрана блокировки, StandBy (ADR-080): кольцо книги или цели и подписи к ним.
public struct ReadingGlance: Hashable, Sendable {
    /// Что в кольце — выбирается в настройках виджета.
    public enum Metric: String, CaseIterable, Sendable {
        case book, goal
        /// План к сроку на сегодня (ADR-088); без срока — прогресс книги.
        case deadline
    }

    public let book: WidgetSnapshot.Book?
    public let todayMinutes: Int
    public let goalMinutes: Int
    public let streak: Int
    /// План к сроку, если он на сегодня (ADR-088): вчерашний не показываем.
    public let deadline: WidgetSnapshot.Book.Deadline?

    public init(book: WidgetSnapshot.Book?, todaySeconds: Double, goalMinutes: Int, streak: Int = 0,
                now: Date = Date(), calendar: Calendar = .current) {
        self.book = book
        self.todayMinutes = Int(max(todaySeconds, 0) / 60)
        self.goalMinutes = goalMinutes
        self.streak = streak
        let today = QuoteDigest.dayKey(now, calendar: calendar)
        deadline = book?.deadline.flatMap { $0.day == today ? $0 : nil }
    }

    public init(_ snapshot: WidgetSnapshot, focus: FocusFilter? = nil, now: Date = Date(), calendar: Calendar = .current) {
        self.init(book: snapshot.reading(under: focus), todaySeconds: snapshot.todaySeconds,
                  goalMinutes: snapshot.goalMinutes, streak: snapshot.streak, now: now, calendar: calendar)
    }

    /// Кольцо книги без книги — кольцо цели: пустое кольцо ничего не говорит.
    /// Плана к сроку на сегодня нет — кольцо книги (а без книги — цели).
    public func effective(_ metric: Metric) -> Metric {
        if metric == .deadline, deadline == nil { return effective(.book) }
        return metric == .book && book == nil ? .goal : metric
    }

    /// Минут к сроку: сделано и надо сегодня; без оценки темпа — nil.
    public var deadlineMinutes: (done: Int, quota: Int)? {
        guard let deadline, let quota = deadline.quotaSeconds else { return nil }
        return (Int(((deadline.doneSeconds ?? 0) / 60).rounded()), max(Int((quota / 60).rounded()), 1))
    }

    /// «К сроку: 12 из 23 мин», «К сроку: на сегодня всё», «К сроку: сегодня без чтения».
    public var deadlineText: String {
        guard let deadline else { return "" }
        if !deadline.isReadingDay { return String(localized: "К сроку: сегодня без чтения") }
        if deadline.isDone { return String(localized: "К сроку: на сегодня всё") }
        if let minutes = deadlineMinutes { return String(localized: "К сроку: \(minutes.done) из \(minutes.quota) мин") }
        return String(localized: "К сроку: \(Int((deadline.fraction * 100).rounded())) % плана")
    }

    public var bookFraction: Double { min(max(book?.progression ?? 0, 0), 1) }

    public var goalFraction: Double {
        goalMinutes > 0 ? min(Double(todayMinutes) / Double(goalMinutes), 1) : 0
    }

    public var isGoalReached: Bool { goalMinutes > 0 && todayMinutes >= goalMinutes }

    public func fraction(_ metric: Metric) -> Double {
        switch effective(metric) {
        case .book: bookFraction
        case .goal: goalFraction
        case .deadline: min(max(deadline?.fraction ?? 0, 0), 1)
        }
    }

    public var percent: Int { Int((bookFraction * 100).rounded()) }

    /// «42 %».
    public var percentText: String { String(localized: "\(percent) %") }

    /// Число в середине кольца: проценты книги или минуты сегодня.
    public func ringValue(_ metric: Metric) -> String {
        switch effective(metric) {
        case .book: "\(percent)"
        case .goal: "\(todayMinutes)"
        case .deadline:
            if deadline?.isDone ?? false { "✓" } else if let minutes = deadlineMinutes { "\(max(minutes.quota - minutes.done, 0))" }
            else { "\(Int(((deadline?.fraction ?? 0) * 100).rounded()))" }
        }
    }

    /// Минут до конца книги, не меньше одной.
    public var minutesLeft: Int? {
        book?.secondsLeft.map { max(1, Int(($0 / 60).rounded())) }
    }

    /// «осталось ~2 ч 5 мин».
    public var leftText: String? {
        guard let seconds = book?.secondsLeft else { return nil }
        if seconds < 60 { return String(localized: "осталось меньше минуты") }
        return String(localized: "осталось ~\(ReadingStats.duration(seconds))")
    }

    /// «18 из 30 мин».
    public var goalText: String { String(localized: "\(todayMinutes) из \(goalMinutes) мин") }

    /// Вторая строка прямоугольника: «42 % · осталось ~2 ч» или «Цель дня: 18 из 30 мин».
    public func detail(_ metric: Metric) -> String {
        switch effective(metric) {
        case .book: leftText.map { "\(percentText) · \($0)" } ?? percentText
        case .goal: String(localized: "Цель дня: \(goalText)")
        case .deadline: deadlineText
        }
    }

    /// Строка над часами: «Название · 42 %» или «Цель: 18/30 мин».
    public func inline(_ metric: Metric) -> String {
        switch effective(metric) {
        case .book: "\(book?.title ?? "MBook") · \(percentText)"
        case .goal: String(localized: "Цель: \(todayMinutes)/\(goalMinutes) мин")
        case .deadline:
            if let minutes = deadlineMinutes, !(deadline?.isDone ?? false), deadline?.isReadingDay ?? false {
                String(localized: "К сроку: \(minutes.done)/\(minutes.quota) мин")
            } else {
                deadlineText
            }
        }
    }
}

// MARK: - Слово дня

/// Слово дня из словарика (ADR-080): чистая функция от слов и даты, как подборка
/// цитат (ADR-039). Истории показов нет — слово дня не отмечают и не листают,
/// повторение идёт в словарике.
public enum WordOfTheDay {
    public struct Candidate: Sendable {
        public let word: VocabularyWord
        public let title: String
        public let bookID: UUID

        public init(_ word: VocabularyWord, title: String, bookID: UUID) {
            self.word = word
            self.title = title
            self.bookID = bookID
        }
    }

    /// План на `days` дней от `now`: в каждый день — слово, которое в этот день
    /// пора повторять (по SM-2), с переводом выше слов без перевода; за неделю
    /// без повторов, пока хватает слов, и никогда не одно и то же два дня подряд,
    /// если есть из чего выбрать. Равные — «случаем» от дня и id (FNV-1a), так что
    /// утром и вечером, в приложении и в виджете выходит одно и то же.
    public static func plan(_ candidates: [Candidate], from now: Date, days: Int = 7,
                            calendar: Calendar = .current) -> [String: WidgetSnapshot.Word] {
        guard !candidates.isEmpty, days > 0 else { return [:] }
        let start = calendar.startOfDay(for: now)
        var result: [String: WidgetSnapshot.Word] = [:]
        var used: Set<UUID> = []
        var previous: UUID?
        for offset in 0..<days {
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { continue }
            let key = QuoteDigest.dayKey(day, calendar: calendar)
            let pool = candidates.count > 1 ? candidates.filter { $0.word.id != previous } : candidates
            func rank(_ c: Candidate) -> (Int, Int, Int, Double) {
                (used.contains(c.word.id) ? 1 : 0,
                 c.word.card.isDue(on: day, calendar: calendar) ? 0 : 1,
                 (c.word.translation ?? "").isEmpty ? 1 : 0,
                 QuoteDigest.jitter(day: key, id: c.word.id))
            }
            guard let pick = pool.min(by: { rank($0) < rank($1) }) else { continue }
            used.insert(pick.word.id)
            previous = pick.word.id
            result[key] = WidgetSnapshot.Word(
                id: pick.word.id, term: pick.word.term,
                translation: pick.word.translation.flatMap { $0.isEmpty ? nil : $0 },
                context: String(pick.word.context.prefix(300)), title: pick.title, bookID: pick.bookID
            )
        }
        return result
    }
}
