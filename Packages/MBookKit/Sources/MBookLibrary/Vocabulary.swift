import Foundation
import MBookDomain

/// Слово в словарике: то, что читатель посмотрел в словаре или переводе (или
/// добавил сам), с предложением, где оно встретилось. Живёт в аннотациях книги
/// рядом с цитатами — и синхронизируется так же: по id, свежая правка побеждает,
/// удаление оставляет метку (ADR-027).
public struct VocabularyWord: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    /// Слово так, как оно стоит в тексте («ran», а не «run»): лемму без
    /// морфологического словаря не найти, а словарь системы найдёт сам.
    public let term: String
    /// Предложение вокруг слова.
    public var context: String
    /// Где слово стоит в `context` (UTF-16) — чтобы выделить именно его, а не
    /// первое совпадение.
    public var contextOffset: Int?
    public let spineIndex: Int
    /// Смещение в тексте главы без мягких переносов — те же единицы, что у локатора.
    public let characterOffset: Int
    /// Язык книги (BCP 47), если книга его знает.
    public var language: String?
    /// Перевод или определение — вписывает читатель или системный перевод.
    public var translation: String?
    public var card: ReviewCard
    public let createdAt: Date
    /// Когда правили перевод или повторяли, — для синхронизации.
    public var modifiedAt: Date?

    public init(
        id: UUID = UUID(),
        term: String,
        context: String,
        contextOffset: Int? = nil,
        spineIndex: Int,
        characterOffset: Int,
        language: String? = nil,
        translation: String? = nil,
        card: ReviewCard = ReviewCard(),
        createdAt: Date = Date()
    ) {
        self.id = id
        self.term = term
        self.context = context
        self.contextOffset = contextOffset
        self.spineIndex = spineIndex
        self.characterOffset = characterOffset
        self.language = language
        self.translation = translation
        self.card = card
        self.createdAt = createdAt
    }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spineIndex, characterOffset: characterOffset)
    }

    public var updatedAt: Date { modifiedAt ?? createdAt }

    /// Ключ для «уже есть»: одно слово в книге — одна карточка, сколько бы раз
    /// его ни смотрели.
    public var key: String { Self.key(term) }

    public static func key(_ term: String) -> String {
        term.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    /// Где в контексте стоит слово: сохранённое место, если оно ещё верно, иначе
    /// первое совпадение без учёта регистра.
    public var termRangeInContext: NSRange? {
        let context = self.context as NSString
        let length = (term as NSString).length
        if let offset = contextOffset, offset >= 0, offset + length <= context.length,
           context.substring(with: NSRange(location: offset, length: length)).caseInsensitiveCompare(term) == .orderedSame {
            return NSRange(location: offset, length: length)
        }
        let found = context.range(of: term, options: [.caseInsensitive, .diacriticInsensitive])
        return found.location == NSNotFound ? nil : found
    }

    /// Повторили карточку: новое расписание и отметка правки для синхронизации.
    public mutating func review(_ grade: ReviewGrade, at now: Date = Date(), calendar: Calendar = .current) {
        card = card.reviewed(grade, at: now, calendar: calendar)
        modifiedAt = now
    }
}

// MARK: - Интервальное повторение

public enum ReviewGrade: Sendable {
    case remembered, forgot
}

/// Расписание карточки — SM-2 с двумя кнопками. «Помню» — оценка 4 из 5 (лёгкость
/// не меняется, интервал растёт в неё раз), «не помню» — 1: повторения с нуля,
/// лёгкость ниже, карточка остаётся на сегодня.
public struct ReviewCard: Codable, Hashable, Sendable {
    /// Сколько раз подряд вспомнили.
    public var repetitions: Int
    /// Текущий интервал в днях.
    public var interval: Int
    /// Лёгкость SM-2: во сколько раз растёт интервал; не ниже 1,3.
    public var ease: Double
    /// Когда показать снова; nil — новая, ещё не повторяли.
    public var due: Date?
    public var lapses: Int
    public var lastReviewedAt: Date?
    /// Расписание до первого повторения, записанного в журнал: карточки старых версий
    /// повторяли без журнала, и их историю восстановить уже нечем (ADR-074).
    public var base: Snapshot?
    /// Журнал повторений: из него расписание собирается заново при слиянии копий с
    /// разных устройств — повторение на iPhone не теряется из-за повторения на Mac.
    public var log: [ReviewEvent]?

    public static let minimumEase = 1.3

    public init(repetitions: Int = 0, interval: Int = 0, ease: Double = 2.5, due: Date? = nil, lapses: Int = 0, lastReviewedAt: Date? = nil) {
        self.repetitions = repetitions
        self.interval = interval
        self.ease = ease
        self.due = due
        self.lapses = lapses
        self.lastReviewedAt = lastReviewedAt
    }

    /// Расписание без журнала.
    public struct Snapshot: Codable, Hashable, Sendable {
        public var repetitions: Int
        public var interval: Int
        public var ease: Double
        public var due: Date?
        public var lapses: Int
        public var lastReviewedAt: Date?
    }

    public var snapshot: Snapshot {
        Snapshot(repetitions: repetitions, interval: interval, ease: ease, due: due, lapses: lapses, lastReviewedAt: lastReviewedAt)
    }

    init(_ snapshot: Snapshot) {
        self.init(repetitions: snapshot.repetitions, interval: snapshot.interval, ease: snapshot.ease, due: snapshot.due,
                  lapses: snapshot.lapses, lastReviewedAt: snapshot.lastReviewedAt)
    }

    public var isNew: Bool { lastReviewedAt == nil }

    /// Пора ли повторять в этот день: срок — начало дня, так что карточка на
    /// завтра не всплывает сегодня вечером, а на сегодня — видна с утра.
    public func isDue(on date: Date, calendar: Calendar = .current) -> Bool {
        guard let due else { return true }
        return due <= date || calendar.isDate(due, inSameDayAs: date)
    }

    /// Повторили: новое расписание и запись в журнал.
    public func reviewed(_ grade: ReviewGrade, at now: Date, calendar: Calendar = .current) -> ReviewCard {
        var next = stepped(grade, at: now, calendar: calendar)
        if log == nil { next.base = isNew ? nil : snapshot }
        next.log = (log ?? []) + [ReviewEvent(at: now, remembered: grade == .remembered)]
        return next
    }

    /// Один шаг SM-2 — без журнала.
    func stepped(_ grade: ReviewGrade, at now: Date, calendar: Calendar) -> ReviewCard {
        var next = self
        next.lastReviewedAt = now
        switch grade {
        case .remembered:
            next.repetitions += 1
            switch next.repetitions {
            case 1: next.interval = 1
            case 2: next.interval = 6
            default: next.interval = max(interval + 1, Int((Double(interval) * ease).rounded()))
            }
            // q = 4: EF' = EF + (0,1 − (5 − q)(0,08 + (5 − q)·0,02)) = EF.
            let day = calendar.startOfDay(for: now)
            next.due = calendar.date(byAdding: .day, value: next.interval, to: day) ?? now
        case .forgot:
            next.repetitions = 0
            next.interval = 0
            next.lapses += 1
            // q = 1: EF − 0,54 по формуле — слишком круто для двух кнопок; как в Anki, −0,2.
            next.ease = max(Self.minimumEase, ease - 0.2)
            next.due = now
        }
        return next
    }

    /// Одна карточка с двух устройств. Журналы объединяются, расписание собирается
    /// заново от самого позднего известного начала (карточка старой версии без
    /// журнала — сама себе начало): повторения с обоих устройств учтены по порядку,
    /// а не «чья правка свежее». «Помню» на карточке, срок которой ещё не настал, —
    /// то же повторение, сделанное вторым устройством до синхронизации, —
    /// расписание не двигает. Коммутативно, ассоциативно и идемпотентно.
    public static func merged(_ a: ReviewCard, _ b: ReviewCard, calendar: Calendar = .current) -> ReviewCard {
        if a == b { return a }
        func origin(_ card: ReviewCard) -> Snapshot? { card.log == nil ? (card.isNew ? nil : card.snapshot) : card.base }
        func rank(_ s: Snapshot?) -> (Date, Int, Int, Int, Double, Date) {
            guard let s else { return (.distantPast, -1, -1, -1, 0, .distantPast) }
            return (s.lastReviewedAt ?? .distantPast, s.repetitions, s.lapses, s.interval, s.ease, s.due ?? .distantPast)
        }
        let start = [origin(a), origin(b)].max { rank($0) < rank($1) } ?? nil
        let events = Array(Set((a.log ?? []) + (b.log ?? []))).sorted()
        guard !events.isEmpty else { return start.map(ReviewCard.init) ?? ReviewCard() }
        var card = start.map(ReviewCard.init) ?? ReviewCard()
        let after = start?.lastReviewedAt ?? .distantPast
        for event in events where event.at > after {
            if event.remembered, !card.isNew, !card.isDue(on: event.at, calendar: calendar) { continue }
            card = card.stepped(event.remembered ? .remembered : .forgot, at: event.at, calendar: calendar)
        }
        card.base = start
        card.log = events
        return card
    }
}

/// Запись журнала повторений: когда и с какой оценкой.
public struct ReviewEvent: Codable, Hashable, Comparable, Sendable {
    public var at: Date
    public var remembered: Bool

    public init(at: Date, remembered: Bool) {
        self.at = at
        self.remembered = remembered
    }

    public static func < (lhs: ReviewEvent, rhs: ReviewEvent) -> Bool {
        (lhs.at, lhs.remembered ? 1 : 0) < (rhs.at, rhs.remembered ? 1 : 0)
    }
}

public enum VocabularyReview {
    /// Новых карточек за один заход — не больше: иначе после недели чтения со
    /// словарём повторение превращается в сотню незнакомых слов.
    public static let newPerSession = 20

    /// Карточки на сегодня: сначала просроченные (самые давние первыми), потом
    /// новые в порядке добавления, не больше `newLimit`.
    public static func due(_ words: [VocabularyWord], on date: Date = Date(), newLimit: Int = newPerSession,
                           calendar: Calendar = .current) -> [VocabularyWord] {
        let old = words.filter { !$0.card.isNew && $0.card.isDue(on: date, calendar: calendar) }
            .sorted { ($0.card.due ?? .distantPast, $0.id.uuidString) < ($1.card.due ?? .distantPast, $1.id.uuidString) }
        let new = words.filter(\.card.isNew)
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        return old + new.prefix(max(newLimit, 0))
    }
}

// MARK: - Контекст

public enum VocabularyContext {
    /// Предложение вокруг слова. Границы — «. ! ? …» (с кавычками и скобками за
    /// ними) и переводы строк; сокращения вроде «т. е.» могут резать предложение
    /// раньше — для карточки это не страшно. Слишком длинное — окно вокруг слова
    /// с многоточиями. Возвращает текст и место слова в нём (UTF-16).
    public static func sentence(in text: String, around range: NSRange, limit: Int = 300) -> (text: String, termRange: NSRange) {
        let string = text as NSString
        let length = string.length
        let word = NSIntersectionRange(range, NSRange(location: 0, length: length))
        guard length > 0, word.location < length || word.length == 0 else {
            return ("", NSRange(location: 0, length: 0))
        }
        func isTerminal(_ c: unichar) -> Bool { c == 0x2E || c == 0x21 || c == 0x3F || c == 0x2026 }
        func isBreak(_ c: unichar) -> Bool { c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029 }
        func isCloser(_ c: unichar) -> Bool {
            // » ” " ' ) ] — стоят за точкой и принадлежат этому же предложению.
            c == 0xBB || c == 0x201D || c == 0x22 || c == 0x27 || c == 0x29 || c == 0x5D || c == 0x2019
        }

        func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 || c == 0xA0 || c == 0x2009 || c == 0x202F }

        // Начало: назад до перевода строки или до «знак конца + пробел».
        var start = 0
        var index = word.location - 1
        while index >= 0 {
            let c = string.character(at: index)
            if isBreak(c) { start = index + 1; break }
            if isSpace(c) {
                var probe = index - 1
                while probe >= 0, isCloser(string.character(at: probe)) { probe -= 1 }
                if probe >= 0, isTerminal(string.character(at: probe)) { start = index + 1; break }
            }
            index -= 1
        }
        // Конец: вперёд до знака конца (с кавычками за ним), после которого пробел
        // или конец текста; «3.14» и «т.е.» без пробела предложение не рвут.
        let wordEnd = word.location + word.length
        var end = length
        index = wordEnd
        while index < length {
            let c = string.character(at: index)
            if isBreak(c) { end = index; break }
            if isTerminal(c) {
                var next = index + 1
                while next < length, isTerminal(string.character(at: next)) || isCloser(string.character(at: next)) { next += 1 }
                if next >= length || isSpace(string.character(at: next)) || isBreak(string.character(at: next)) { end = next; break }
            }
            index += 1
        }

        var sentence = NSRange(location: start, length: end - start)
        var prefix = ""
        var suffix = ""
        if sentence.length > limit {
            // Окно вокруг слова, края — по пробелам.
            let half = max((limit - word.length) / 2, 0)
            var from = max(start, word.location - half)
            var to = min(end, wordEnd + half)
            while from > start, from < word.location, !isSpace(string.character(at: from - 1)) { from += 1 }
            while to < end, to > wordEnd, !isSpace(string.character(at: to)) { to -= 1 }
            if from > start { prefix = "…" }
            if to < end { suffix = "…" }
            sentence = NSRange(location: from, length: to - from)
        }
        let raw = string.substring(with: sentence)
        // Пробелы по краям и переводы строк внутри — прочь; место слова пересчитываем.
        let leading = raw.prefix { $0.isWhitespace }.utf16.count
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{00AD}", with: "")
        let offset = prefix.utf16.count + max(word.location - sentence.location - leading, 0)
        let result = prefix + trimmed + suffix
        let termLength = min(word.length, max((result as NSString).length - offset, 0))
        return (result, NSRange(location: offset, length: termLength))
    }
}

// MARK: - Аннотации

extension BookAnnotations {
    /// Слово из текста: если такое в книге уже есть — вернуть его, не плодя
    /// карточки. Возвращает слово и было ли оно новым.
    @discardableResult
    public mutating func addWord(_ word: VocabularyWord) -> (word: VocabularyWord, isNew: Bool) {
        if let existing = words.first(where: { $0.key == word.key }) { return (existing, false) }
        words.append(word)
        return (word, true)
    }

    public mutating func removeWords(_ ids: Set<UUID>, at date: Date = Date()) {
        words.removeAll { ids.contains($0.id) }
        for id in ids { deleted[id] = date }
    }

    public mutating func setTranslation(_ text: String?, for id: UUID, at date: Date = Date()) {
        guard let index = words.firstIndex(where: { $0.id == id }) else { return }
        let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        words[index].translation = (cleaned?.isEmpty ?? true) ? nil : cleaned
        words[index].modifiedAt = date
    }

    /// Порядок чтения — как у цитат.
    public var sortedWords: [VocabularyWord] {
        words.sorted { ($0.spineIndex, $0.characterOffset) < ($1.spineIndex, $1.characterOffset) }
    }
}
