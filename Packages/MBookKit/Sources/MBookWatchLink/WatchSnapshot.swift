import Foundation

/// Всё, что часы показывают (ADR-093): что звучит на iPhone, цель дня и серия,
/// текущая книга, слово и цитата дня на несколько дней вперёд. iPhone собирает
/// снимок из снимка виджетов и состояния проигрывателя и отдаёт его часам через
/// `applicationContext`; часы книг не открывают и в сеть не ходят.
///
/// Модуль без зависимостей: он собирается и для watchOS, где нет ни библиотеки,
/// ни вёрстки, — поэтому здесь свои маленькие структуры, а не `WidgetSnapshot`.
public struct WatchSnapshot: Codable, Hashable, Sendable {
    public var playback: Playback?
    public var reading: Reading
    /// День «yyyy-MM-dd» → слово и цитата этого дня; сегодня и пара дней вперёд,
    /// чтобы в полночь часы сменили их сами, не дожидаясь iPhone.
    public var picks: [DayPick]
    public var updatedAt: Date

    public init(playback: Playback? = nil, reading: Reading = Reading(), picks: [DayPick] = [], updatedAt: Date) {
        self.playback = playback
        self.reading = reading
        self.picks = picks
        self.updatedAt = updatedAt
    }

    public static let empty = WatchSnapshot(updatedAt: .distantPast)

    // MARK: - Что звучит

    /// Аудиокнига или чтение вслух — то, что сейчас ведёт iPhone.
    public struct Playback: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case audiobook, readAloud
        }

        public var kind: Kind
        public var bookID: UUID
        public var title: String
        public var author: String
        /// Глава аудиокниги или название главы, которую читает голос.
        public var chapter: String?
        public var isPlaying: Bool
        /// Секунды от начала книги — только у аудиокниги; у чтения вслух шкалы нет.
        public var position: Double?
        public var duration: Double?
        public var rate: Double
        /// Скорости, из которых выбирают, — свои у аудиокниги и у голоса.
        public var rates: [Double]
        public var sleep: Sleep?
        /// Обложка — JPEG до 120 точек; без неё снимок влезает в лимит сообщения.
        public var cover: Data?
        /// Когда снято `position`: часы досчитывают время сами, а не ждут
        /// снимка каждую секунду.
        public var asOf: Date
        /// iPhone следит, не уснул ли слушатель (ADR-096): часы предлагают
        /// «Следить за сном». Необязательное — снимки прежних версий без него.
        public var detectsSleep: Bool?
        /// iPhone умеет «Отметить момент» (ADR-117) — часы показывают кнопку.
        /// Необязательное: прежний iPhone его не пришлёт, и кнопки не будет.
        public var canMarkMoment: Bool?
        /// Идёт диктовка заметки — кнопка момента её заканчивает.
        public var dictating: Bool?

        public init(kind: Kind, bookID: UUID, title: String, author: String, chapter: String? = nil,
                    isPlaying: Bool, position: Double? = nil, duration: Double? = nil, rate: Double = 1,
                    rates: [Double] = [], sleep: Sleep? = nil, cover: Data? = nil, asOf: Date,
                    detectsSleep: Bool? = nil, canMarkMoment: Bool? = nil, dictating: Bool? = nil) {
            self.kind = kind
            self.bookID = bookID
            self.title = title
            self.author = author
            self.chapter = chapter
            self.isPlaying = isPlaying
            self.position = position
            self.duration = duration
            self.rate = rate
            self.rates = rates
            self.sleep = sleep
            self.cover = cover
            self.asOf = asOf
            self.detectsSleep = detectsSleep
            self.canMarkMoment = canMarkMoment
            self.dictating = dictating
        }

        /// Где звук сейчас: снятое место плюс прошедшее с тех пор время на скорости.
        public func position(at date: Date) -> Double? {
            guard let position else { return nil }
            let moved = isPlaying ? max(date.timeIntervalSince(asOf), 0) * rate : 0
            let now = position + moved
            return duration.map { min(now, $0) } ?? now
        }

        /// Стоит ли слать часам новый снимок: всё, кроме времени, — да; время —
        /// только если оно ушло от досчитанного часами больше чем на 5 секунд
        /// (перемотка, звонок, подгрузка дорожки). Обычное «тиканье» часы считают сами.
        public func differsNoticeably(from old: Playback?) -> Bool {
            guard let old else { return true }
            var a = self, b = old
            (a.position, a.asOf, a.cover, b.position, b.asOf, b.cover) = (nil, .distantPast, nil, nil, .distantPast, nil)
            if a != b { return true }
            if (cover == nil) != (old.cover == nil) { return true }
            guard let now = position, let expected = old.position(at: asOf) else { return (position == nil) != (old.position == nil) }
            return abs(now - expected) > 5
        }
    }

    /// Таймер сна, как на iPhone: до времени или до конца главы.
    public enum Sleep: Codable, Hashable, Sendable {
        case until(Date)
        case endOfChapter
    }

    // MARK: - Чтение

    public struct Reading: Codable, Hashable, Sendable {
        public var bookID: UUID?
        public var title: String?
        public var author: String?
        /// Доля книги, 0…1.
        public var progression: Double?
        /// Сколько читать до конца по темпу в этой книге (ADR-080); мало данных — nil.
        public var secondsLeft: Double?
        /// Минуты сегодня — на момент снимка; другой день — ноль (`todaySeconds(at:)`).
        public var todaySeconds: Double
        public var goalMinutes: Int
        public var streak: Int
        /// День, к которому относятся `todaySeconds` и `streak`, «yyyy-MM-dd».
        public var day: String?

        public init(bookID: UUID? = nil, title: String? = nil, author: String? = nil, progression: Double? = nil,
                    secondsLeft: Double? = nil, todaySeconds: Double = 0, goalMinutes: Int = 20, streak: Int = 0,
                    day: String? = nil) {
            self.bookID = bookID
            self.title = title
            self.author = author
            self.progression = progression
            self.secondsLeft = secondsLeft
            self.todaySeconds = todaySeconds
            self.goalMinutes = goalMinutes
            self.streak = streak
            self.day = day
        }
    }

    // MARK: - Слово и цитата дня

    public struct DayPick: Codable, Hashable, Sendable {
        public var day: String
        public var word: Word?
        public var quote: Quote?

        public init(day: String, word: Word? = nil, quote: Quote? = nil) {
            self.day = day
            self.word = word
            self.quote = quote
        }
    }

    public struct Word: Codable, Hashable, Sendable {
        public var id: UUID
        public var term: String
        public var translation: String?
        public var context: String
        public var title: String

        public init(id: UUID, term: String, translation: String?, context: String, title: String) {
            self.id = id
            self.term = term
            self.translation = translation
            self.context = context
            self.title = title
        }
    }

    public struct Quote: Codable, Hashable, Sendable {
        public var text: String
        public var title: String
        public var author: String

        public init(text: String, title: String, author: String) {
            self.text = text
            self.title = title
            self.author = author
        }
    }

    /// Выбор на день; дня нет (iPhone давно не присылал) — последний известный:
    /// лучше вчерашнее слово, чем пустой экран.
    public func pick(for date: Date, calendar: Calendar = .current) -> DayPick? {
        let key = Self.dayKey(date, calendar: calendar)
        if let pick = picks.first(where: { $0.day == key }) { return pick }
        return picks.filter { $0.day < key }.max { $0.day < $1.day } ?? picks.min { $0.day < $1.day }
    }

    /// Изменилось ли то, что рисуют циферблаты: чтение и выбор дня, но не
    /// проигрыватель — на него виджеты часов не смотрят, и перезагружать их
    /// на каждую паузу незачем.
    public func complicationsDiffer(from old: WatchSnapshot) -> Bool {
        reading != old.reading || picks != old.picks
    }

    /// Стоит ли отправлять новый снимок после `old`: поменялось чтение, выбор
    /// дня или заметно — проигрыватель. Время снимка не в счёт.
    public func differsNoticeably(from old: WatchSnapshot?) -> Bool {
        guard let old else { return true }
        if complicationsDiffer(from: old) { return true }
        switch (playback, old.playback) {
        case (nil, nil): return false
        case (let new?, let previous): return new.differsNoticeably(from: previous)
        case (nil, _?): return true
        }
    }

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

extension WatchSnapshot.Reading {
    /// Секунды сегодня: снимок со вчера — значит, сегодня ещё не читали.
    public func todaySeconds(at date: Date, calendar: Calendar = .current) -> Double {
        guard let day else { return todaySeconds }
        return day == WatchSnapshot.dayKey(date, calendar: calendar) ? todaySeconds : 0
    }

    /// Серия на сегодня: снимок за вчера — серия ещё жива (сегодня можно успеть),
    /// старше — прервалась.
    public func streak(at date: Date, calendar: Calendar = .current) -> Int {
        guard let day else { return streak }
        let today = WatchSnapshot.dayKey(date, calendar: calendar)
        if day == today { return streak }
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: date) else { return 0 }
        return day == WatchSnapshot.dayKey(yesterday, calendar: calendar) ? streak : 0
    }
}
