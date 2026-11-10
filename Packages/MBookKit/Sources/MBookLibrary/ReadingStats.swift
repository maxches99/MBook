import Foundation

/// Одна сессия чтения: от открытия книги до закрытия или ухода в фон.
/// Считается активное время, а не время на экране: оставленная открытой книга
/// не должна накручивать часы.
public struct ReadingSession: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let bookID: UUID
    public let startedAt: Date
    public var endedAt: Date
    /// Активное время, секунды.
    public var activeSeconds: Double
    /// Перелистываний вперёд — «прочитанные страницы».
    public var pagesForward: Int
    /// Символов на этих страницах: темп по символам не зависит от кегля.
    public var charactersRead: Int
    public var startProgression: Double
    public var endProgression: Double
    /// Где в книге шло время: участки по 1 % текста (ADR-060). У сессий, записанных
    /// до тепловой карты, и у аудиокниг — nil: их время раскладывается ровно
    /// от начала до конца сессии.
    public var spans: [ReadingSpan]?
    /// Сколько из `activeSeconds` прошло в быстром чтении по слову (ADR-079). Время
    /// чтения, но не листания: в темп и в тепловую карту оно не идёт. nil — не было
    /// (и у всех сессий до этого режима: старая версия лишнего поля не видит).
    public var rapidSeconds: Double?
    /// Сколько из `activeSeconds` книга читалась вслух синтезатором (ADR-094): время
    /// чтения с пометкой — для экспорта и дневника. nil — не читалась (и у старых сессий).
    public var aloudSeconds: Double?
    /// Бумажная книга (ADR-119): страницы с какой по какую. `bookID` — id бумажной книги,
    /// время — по таймеру, знаков нет; в темп по знакам такая сессия не идёт. nil — экранное
    /// чтение (и у всех сессий до бумажных: старая версия лишнего поля не видит).
    public var paper: PaperSessionPages?

    public init(
        id: UUID = UUID(),
        bookID: UUID,
        startedAt: Date,
        endedAt: Date? = nil,
        activeSeconds: Double = 0,
        pagesForward: Int = 0,
        charactersRead: Int = 0,
        startProgression: Double = 0,
        endProgression: Double = 0,
        spans: [ReadingSpan]? = nil,
        rapidSeconds: Double? = nil,
        aloudSeconds: Double? = nil,
        paper: PaperSessionPages? = nil
    ) {
        self.id = id
        self.bookID = bookID
        self.startedAt = startedAt
        self.endedAt = endedAt ?? startedAt
        self.activeSeconds = activeSeconds
        self.pagesForward = pagesForward
        self.charactersRead = charactersRead
        self.startProgression = startProgression
        self.endProgression = endProgression
        self.spans = spans
        self.rapidSeconds = rapidSeconds
        self.aloudSeconds = aloudSeconds
        self.paper = paper
    }

    /// Чем была сессия — для экспорта статистики и дневника (ADR-094).
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// Глазами, страницами.
        case reading
        /// Аудиокнига.
        case listening
        /// Быстрое чтение по слову (ADR-079).
        case rsvp
        /// Чтение вслух синтезатором.
        case readAloud = "read-aloud"
        /// Бумажная книга по таймеру (ADR-119).
        case paper
    }

    /// Вид сессии: аудиокнига — прослушивание; иначе — то, на что ушло больше всего
    /// времени (при равенстве — обычное чтение). Смешанная сессия в экспорте видна по
    /// отдельным колонкам минут.
    public func kind(isAudio: Bool) -> Kind {
        if paper != nil { return .paper }
        if isAudio { return .listening }
        let rapid = rapidSeconds ?? 0, aloud = aloudSeconds ?? 0
        let paged = max(activeSeconds - rapid - aloud, 0)
        if rapid > paged, rapid >= aloud { return .rsvp }
        if aloud > paged, aloud > rapid { return .readAloud }
        return .reading
    }

    /// Время чтения страницами — без быстрого чтения по слову: темп считается по нему.
    public var pagedSeconds: Double { max(activeSeconds - (rapidSeconds ?? 0), 0) }

    /// Прибавить к участку, где `progression`, время, знаки, перечитывание, возврат.
    mutating func addToSpan(
        at progression: Double, seconds: Double = 0, characters: Int = 0, rereadSeconds: Double = 0, returns: Int = 0
    ) {
        let bin = ReadingSpan.bin(progression)
        var list = spans ?? []
        if let index = list.firstIndex(where: { $0.bin == bin }) {
            list[index].seconds += seconds
            list[index].characters += characters
            list[index].rereadSeconds += rereadSeconds
            list[index].returns += returns
        } else {
            list.append(ReadingSpan(bin: bin, seconds: seconds, characters: characters,
                                    rereadSeconds: rereadSeconds, returns: returns))
            list.sort { $0.bin < $1.bin }
        }
        spans = list
    }

    /// Пустую сессию (открыл и закрыл) не храним.
    public var isMeaningful: Bool { activeSeconds >= 10 || pagesForward > 0 }
}

/// Участок книги в сессии: 1 % текста по доле книги в знаках (как `progression`).
/// В файле — массив чисел `[участок, секунды, знаки, секунды перечитывания, возвраты]`:
/// сессий сотни, а ключи на каждом участке раздули бы `reading-stats.json` вдвое.
public struct ReadingSpan: Codable, Hashable, Sendable {
    public static let binCount = 100

    /// Номер участка, 0…99.
    public var bin: Int
    /// Активное время на страницах участка.
    public var seconds: Double
    /// Знаки страниц, перелистанных вперёд с этого участка, — для темпа.
    public var characters: Int
    /// Время, проведённое позади самого дальнего места чтения, — перечитывание.
    public var rereadSeconds: Double
    /// Сколько раз сюда возвращались: листание назад, переход к месту раньше.
    public var returns: Int

    public init(bin: Int, seconds: Double = 0, characters: Int = 0, rereadSeconds: Double = 0, returns: Int = 0) {
        self.bin = bin
        self.seconds = seconds
        self.characters = characters
        self.rereadSeconds = rereadSeconds
        self.returns = returns
    }

    public static func bin(_ progression: Double) -> Int {
        guard progression.isFinite else { return 0 }
        return min(max(Int(progression * Double(binCount)), 0), binCount - 1)
    }

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        bin = try container.decode(Int.self)
        seconds = try container.isAtEnd ? 0 : container.decode(Double.self)
        characters = try container.isAtEnd ? 0 : container.decode(Int.self)
        rereadSeconds = try container.isAtEnd ? 0 : container.decode(Double.self)
        returns = try container.isAtEnd ? 0 : container.decode(Int.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(bin)
        // Секунды — с точностью до десятой: дробь в JSON иначе тянет полтора десятка знаков.
        try container.encode((seconds * 10).rounded() / 10)
        try container.encode(characters)
        try container.encode((rereadSeconds * 10).rounded() / 10)
        try container.encode(returns)
    }
}

/// Учёт времени по событиям. Время между событиями засчитывается, но не больше
/// `idleCap`: если читатель отошёл, книга не читается дальше без него.
/// Чистая структура с явным «сейчас» — проверяется тестами без часов.
public struct ReadingTracker: Sendable {
    public static let idleCap: TimeInterval = 4 * 60
    /// Насколько позади самого дальнего места время считается перечитыванием:
    /// пересборка страницы после смены кегля сдвигает долю книги на волосок.
    public static let rereadTolerance = 0.002

    public private(set) var session: ReadingSession
    private var lastEvent: Date?
    /// Самое дальнее место в книге — за прошлые сессии и эту.
    private var furthest: Double
    /// Где были до последнего сдвига: знаки перелистанной страницы идут туда.
    private var previous: Double
    /// Идёт быстрое чтение по слову (ADR-079): время — в активное с пометкой, не в участки.
    public private(set) var isRapid = false
    /// Книгу читает вслух синтезатор (ADR-094): время — как обычно, с пометкой.
    public private(set) var isAloud = false

    /// `furthest` — самое дальнее место в прошлых сессиях этой книги: время
    /// позади него — перечитывание.
    public init(bookID: UUID, progression: Double, furthest: Double? = nil, now: Date) {
        session = ReadingSession(
            bookID: bookID, startedAt: now, startProgression: progression, endProgression: progression
        )
        lastEvent = now
        self.furthest = max(furthest ?? progression, progression)
        previous = progression
    }

    /// Любое действие читателя: тап, панели, выделение.
    public mutating func activity(at now: Date) {
        accumulate(until: now)
        lastEvent = now
    }

    public mutating func pageTurned(forward: Bool, characters: Int, progression: Double, at now: Date) {
        accumulate(until: now)
        lastEvent = now
        relocate(to: progression)
        if forward {
            session.pagesForward += 1
            session.charactersRead += max(characters, 0)
            // Страница, которую дочитали, — там, откуда ушли.
            session.addToSpan(at: previous, characters: max(characters, 0))
        }
    }

    /// Место сдвинулось не листанием (оглавление, цитата, слайдер) или раньше,
    /// чем об этом сообщили: время до сдвига — прежнему месту.
    public mutating func moved(to progression: Double, at now: Date) {
        guard progression != session.endProgression else { return }
        accumulate(until: now)
        if lastEvent != nil { lastEvent = now }
        relocate(to: progression)
    }

    /// Переход по маршруту чтения (ADR-108) к куску в другом месте книги: время до
    /// него — прежнему месту, шаг назад по книге — не возврат, и дальше — не перечитывание.
    public mutating func jumped(to progression: Double, at now: Date) {
        accumulate(until: now)
        if lastEvent != nil { lastEvent = now }
        previous = session.endProgression
        session.endProgression = progression
        furthest = progression
    }

    /// Уход в фон или закрытие: время до этого момента засчитано, дальше — нет.
    public mutating func pause(at now: Date) {
        accumulate(until: now)
        lastEvent = nil
    }

    public mutating func resume(at now: Date) {
        lastEvent = now
    }

    /// Быстрое чтение по слову началось или кончилось. Время до этого момента
    /// засчитано по прежнему режиму. Пока режим идёт, время — активное, но участкам
    /// книги не достаётся: темп в нём задаёт таймер, а не читатель (ADR-079).
    /// Выключение счёт не возобновляет: после паузы это делает `resume`.
    public mutating func rapidReading(_ on: Bool, at now: Date) {
        guard on != isRapid else { return }
        accumulate(until: now)
        if on {
            lastEvent = now
            // Сессия с одним быстрым чтением — всё равно «новая»: без участков
            // тепловая карта разложила бы её время ровно от начала до конца.
            if session.spans == nil { session.spans = [] }
            session.rapidSeconds = session.rapidSeconds ?? 0
        } else if lastEvent != nil {
            lastEvent = now
        }
        isRapid = on
    }

    /// Чтение вслух началось или кончилось. Время до этого момента засчитано по
    /// прежнему режиму; дальше, пока голос читает, — с пометкой `aloudSeconds`.
    /// Участкам книги и темпу оно достаётся как раньше: страницы листает голос.
    public mutating func readingAloud(_ on: Bool, at now: Date) {
        guard on != isAloud else { return }
        accumulate(until: now)
        if on {
            lastEvent = now
            session.aloudSeconds = session.aloudSeconds ?? 0
        } else if lastEvent != nil {
            lastEvent = now
        }
        isAloud = on
    }

    public mutating func update(progression: Double) {
        relocate(to: progression)
    }

    private mutating func relocate(to progression: Double) {
        guard progression != session.endProgression else { return }
        if progression < session.endProgression {
            session.addToSpan(at: progression, returns: 1)
        }
        previous = session.endProgression
        session.endProgression = progression
        furthest = max(furthest, progression)
    }

    private mutating func accumulate(until now: Date) {
        guard let lastEvent else { return }
        let gap = now.timeIntervalSince(lastEvent)
        guard gap > 0 else { return }
        let credited = min(gap, Self.idleCap)
        session.activeSeconds += credited
        session.endedAt = now
        if isAloud { session.aloudSeconds = (session.aloudSeconds ?? 0) + credited }
        if isRapid {
            session.rapidSeconds = (session.rapidSeconds ?? 0) + credited
            return
        }
        let behind = session.endProgression < furthest - Self.rereadTolerance
        session.addToSpan(at: session.endProgression, seconds: credited, rereadSeconds: behind ? credited : 0)
    }
}

/// Сводки по сессиям: дни, серия, книги, темп.
public enum ReadingStats {
    public struct Day: Hashable, Identifiable, Sendable {
        public let date: Date
        public let seconds: Double
        public var id: Date { date }
    }

    public struct BookSummary: Hashable, Identifiable, Sendable {
        public let bookID: UUID
        public let seconds: Double
        public let pages: Int
        public let sessions: Int
        public let lastReadAt: Date
        public var id: UUID { bookID }
    }

    /// Секунды по дням за последние `count` дней, включая сегодня; пустые дни — нули.
    public static func days(
        _ sessions: [ReadingSession], count: Int, now: Date, calendar: Calendar = .current
    ) -> [Day] {
        let today = calendar.startOfDay(for: now)
        var totals: [Date: Double] = [:]
        for session in sessions {
            totals[calendar.startOfDay(for: session.startedAt), default: 0] += session.activeSeconds
        }
        return (0..<count).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return Day(date: date, seconds: totals[date] ?? 0)
        }
    }

    /// Дней подряд с чтением хотя бы минуту. Сегодня, если ещё не читали, серию
    /// не обрывает — день не кончился.
    public static func streak(_ sessions: [ReadingSession], now: Date, calendar: Calendar = .current) -> Int {
        var totals: [Date: Double] = [:]
        for session in sessions {
            totals[calendar.startOfDay(for: session.startedAt), default: 0] += session.activeSeconds
        }
        var day = calendar.startOfDay(for: now)
        if (totals[day] ?? 0) < 60, let yesterday = calendar.date(byAdding: .day, value: -1, to: day) {
            day = yesterday
        }
        var count = 0
        while (totals[day] ?? 0) >= 60 {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    public static func books(_ sessions: [ReadingSession]) -> [BookSummary] {
        Dictionary(grouping: sessions, by: \.bookID).map { bookID, items in
            BookSummary(
                bookID: bookID,
                seconds: items.reduce(0) { $0 + $1.activeSeconds },
                pages: items.reduce(0) { $0 + $1.pagesForward },
                sessions: items.count,
                lastReadAt: items.map(\.endedAt).max() ?? .distantPast
            )
        }
        .sorted { $0.lastReadAt > $1.lastReadAt }
    }

    /// Темп, символов в секунду: по недавним сессиям с хотя бы несколькими
    /// страницами. Пролистанные главы (секунды на страницу) темп не портят —
    /// страницы быстрее 3 секунд не считаются чтением. Время быстрого чтения по
    /// слову (ADR-079) в темп не входит: там его задаёт таймер, а знаки не листались.
    /// Бумажные сессии (ADR-119) — тоже нет.
    public static func charactersPerSecond(_ sessions: [ReadingSession], recent: Int = 12) -> Double? {
        // Бумажные страницы знаков не знают (ADR-119): с ними темп упал бы к нулю.
        let useful = sessions
            .filter { $0.paper == nil && $0.pagesForward >= 3 && $0.pagedSeconds >= 60 }
            .filter { $0.pagedSeconds / Double($0.pagesForward) >= 3 }
            .sorted { $0.endedAt > $1.endedAt }
            .prefix(recent)
        let seconds = useful.reduce(0) { $0 + $1.pagedSeconds }
        let characters = useful.reduce(0) { $0 + $1.charactersRead }
        guard seconds >= 120, characters > 0 else { return nil }
        return Double(characters) / seconds
    }

    /// «12 мин», «1 ч 5 мин», «меньше минуты».
    public static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return String(localized: "меньше минуты") }
        if minutes < 60 { return String(localized: "\(minutes) мин") }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? String(localized: "\(hours) ч") : String(localized: "\(hours) ч \(rest) мин")
    }
}
