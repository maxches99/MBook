import Foundation
import MBookDomain

/// «Книга в реальном времени» (ADR-102): роман в письмах и дневниках приходит частями
/// в те дни, которыми они помечены в тексте, — как Dracula Daily, но для любой книги.
/// Здесь — чистая логика: фрагменты, расписание, закрытое будущее, окно уведомлений.

// MARK: - День

/// Календарный день без часового пояса: «3 мая 2027». Счёт дней — свой (по
/// григорианскому календарю), поэтому расписание не зависит от пояса и перехода на
/// летнее время, а в тестах не нужен `Calendar`.
public struct DayStamp: Codable, Hashable, Comparable, Sendable {
    /// Дней с 1 января 1970.
    public var ordinal: Int

    public init(ordinal: Int) {
        self.ordinal = ordinal
    }

    /// 29 февраля в невисокосный год — 28-е: письмо приходит накануне, а не пропадает.
    public init(year: Int, month: Int, day: Int) {
        let clamped = min(day, DayStamp.daysIn(month: month, year: year))
        ordinal = DayStamp.days(year: year, month: month, day: clamped)
    }

    public init(_ date: Date, calendar: Calendar = .current) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    public static func < (lhs: DayStamp, rhs: DayStamp) -> Bool { lhs.ordinal < rhs.ordinal }

    public func adding(_ days: Int) -> DayStamp { DayStamp(ordinal: ordinal + days) }

    public func days(to other: DayStamp) -> Int { other.ordinal - ordinal }

    public var year: Int { civil.year }
    public var month: Int { civil.month }
    public var day: Int { civil.day }

    /// «2027-05-03» — для идентификаторов уведомлений.
    public var key: String { String(format: "%04d-%02d-%02d", year, month, day) }

    /// Момент `minutes` от полуночи этого дня в поясе календаря.
    public func date(minutes: Int, calendar: Calendar = .current) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: minutes / 60, minute: minutes % 60))
    }

    public static func isLeap(_ year: Int) -> Bool { (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 }

    public static func daysIn(month: Int, year: Int) -> Int {
        month == 2 ? (isLeap(year) ? 29 : 28) : StoryDate.maxDays[max(min(month, 12), 1) - 1]
    }

    // Пересчёт дат — алгоритм Хиннанта (days_from_civil / civil_from_days).
    static func days(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    var civil: (year: Int, month: Int, day: Int) {
        let z = ordinal + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }
}

// MARK: - Фрагменты

/// Часть книги от одной даты до следующей (или глава — в режиме «по главе в день»).
public struct RealTimeFragment: Codable, Hashable, Sendable {
    public var spineIndex: Int
    /// Начало в знаках главы — в тех же единицах, что `ReadingLocator.characterOffset`.
    public var offset: Int
    /// Дата из текста; nil — глава без даты (режим «по главе в день»).
    public var date: StoryDate?
    /// Подпись для уведомления: «Mina Murray's Journal», «Отчёт 5», первые слова письма.
    public var label: String
    public var characters: Int

    public init(spineIndex: Int, offset: Int, date: StoryDate?, label: String, characters: Int) {
        self.spineIndex = spineIndex
        self.offset = offset
        self.date = date
        self.label = label
        self.characters = characters
    }

    public var locator: ReadingLocator { ReadingLocator(spineIndex: spineIndex, characterOffset: offset) }

    /// Место в книге стоит у этого фрагмента или дальше.
    public func starts(atOrBefore spine: Int, offset position: Int) -> Bool {
        (spineIndex, offset) <= (spine, position)
    }
}

/// Что нашлось в книге: фрагменты по датам, главы — запасной вариант, и вердикт.
public struct RealTimeAnalysis: Hashable, Sendable {
    public enum Verdict: Hashable, Sendable {
        /// Дат хватает: книга приходит по ним.
        case dated
        /// Дат нашлось мало (сколько разных).
        case fewDates(Int)
        /// Даты есть, но большая часть книги — без них: один кусок занимает столько процентов.
        case uneven(Int)
    }

    public var dated: [RealTimeFragment]
    public var chapters: [RealTimeFragment]
    public var verdict: Verdict

    public var distinctDates: Int { Set(dated.compactMap(\.date)).count }
    /// По датам — можно, хоть и неровно: дат хотя бы две.
    public var canUseDates: Bool { dated.count >= 2 }
    public var canUseChapters: Bool { chapters.count >= 2 }
    public var suggestsDates: Bool { verdict == .dated }

    /// Честная строка о том, что нашлось.
    public var message: String {
        switch verdict {
        case .dated:
            String(localized: "Дат в тексте: \(distinctDates), фрагментов: \(dated.count).")
        case .fewDates(let count) where count == 0:
            String(localized: "В заголовках и первых строках не нашлось ни одной даты — книга может приходить по главе в день.")
        case .fewDates(let count):
            String(localized: "Нашлось мало дат: \(count). Ровнее выйдет по главе в день.")
        case .uneven(let percent):
            String(localized: "Даты есть, но \(percent) % текста — без них: такой кусок придёт за один день. Ровнее — по главе в день.")
        }
    }
}

public enum RealTimeSegmenter {
    /// Меньше этого разных дат — книга не «в письмах».
    static let minimumDates = 5
    /// Один кусок больше этой доли книги — дат мало по сути (во «Франкенштейне» датированы
    /// только письма Уолтона, а между ними — весь рассказ Виктора).
    static let maximumShare = 0.5
    /// Короче — не глава, а обложка или титул: приклеивается к следующей.
    static let minimumChapter = 300
    /// Подпись — не длиннее.
    static let labelLength = 60
    /// Строка-заголовок над датой: не длиннее и не дальше трёх строк.
    static let headingLength = 90
    /// Слова заголовков писем и записей: такая строка над датой — подпись фрагмента и его начало.
    static let headingWords = [
        "letter", "diary", "journal", "telegram", "memorandum", "memo", "note", "report", "log", "postcard",
        "письмо", "дневник", "журнал", "записк", "записи", "телеграмм", "отчёт", "отчет", "открытк",
    ]

    /// Строка главы и её начало в знаках главы.
    struct Line {
        var text: String
        var offset: Int
    }

    static func lines(_ text: String) -> [Line] {
        var result: [Line] = []
        var offset = 0
        for part in text.components(separatedBy: .newlines) {
            result.append(Line(text: part, offset: offset))
            offset += part.utf16.count + 1
        }
        return result
    }

    /// Разобрать книгу: тексты глав (как у поиска — смещения читателя) и названия глав из оглавления.
    public static func analyze(_ chapters: [String], titles: [Int: String] = [:]) -> RealTimeAnalysis {
        let dated = datedFragments(chapters)
        let chapterList = chapterFragments(chapters, titles: titles)
        let distinct = Set(dated.compactMap(\.date)).count
        let verdict: RealTimeAnalysis.Verdict
        if distinct < minimumDates {
            verdict = .fewDates(distinct)
        } else {
            let total = max(chapters.reduce(0) { $0 + $1.utf16.count }, 1)
            // Что до первой даты (титул, предисловие), приходит вместе с первым фрагментом.
            let firstStart = dated.first.map { position(of: $0, in: chapters) } ?? 0
            var largest = dated.map(\.characters).max() ?? 0
            if let first = dated.first { largest = max(largest, first.characters + firstStart) }
            let share = Double(largest) / Double(total)
            verdict = share > maximumShare ? .uneven(Int((share * 100).rounded())) : .dated
        }
        return RealTimeAnalysis(dated: dated, chapters: chapterList, verdict: verdict)
    }

    /// Фрагменты по датам: каждая дата в начале строки начинает новый. Порядок — книги:
    /// у нескольких корреспондентов даты скачут, но читать надо так, как сложил автор.
    public static func datedFragments(_ chapters: [String]) -> [RealTimeFragment] {
        var starts: [(spine: Int, offset: Int, date: StoryDate, label: String)] = []
        for (spine, text) in chapters.enumerated() {
            let lines = lines(text)
            for (index, line) in lines.enumerated() {
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, let match = StoryDateParser.match(trimmed) else { continue }
                let lead = line.text.utf16.count - line.text.drop(while: { $0.isWhitespace }).utf16.count
                var offset = line.offset + lead
                var label: String?
                // Заголовок над датой: «LETTER, MISS MINA MURRAY TO MISS LUCY WESTENRA», «Dr. Seward's Diary».
                var back = index - 1
                var looked = 0
                while back >= 0, looked < 3 {
                    let above = lines[back].text.trimmingCharacters(in: .whitespaces)
                    if above.isEmpty {
                        back -= 1
                        continue
                    }
                    guard above.count <= headingLength, StoryDateParser.match(above) == nil else { break }
                    if isHeading(above) {
                        label = clean(above)
                        offset = lines[back].offset + (lines[back].text.utf16.count - lines[back].text.drop(while: { $0.isWhitespace }).utf16.count)
                    }
                    looked += 1
                    back -= 1
                }
                // Предыдущий фрагмент не может начаться позже этого: заголовок не крадём у даты выше.
                if let previous = starts.last, previous.spine == spine, previous.offset >= offset {
                    offset = line.offset + lead
                    label = nil
                }
                if label == nil, isHeading(match.prefix), !match.prefix.isEmpty { label = clean(match.prefix) }
                if label == nil {
                    // Дата — отдельной строкой («Апреля 8.»): подпись — первые слова письма.
                    if match.rest.count < 3 {
                        let next = lines[(index + 1)...].first { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
                        label = next.map { clip($0.text) }
                    } else {
                        label = clip(match.rest)
                    }
                }
                starts.append((spine, offset, match.date, label ?? ""))
            }
        }
        return measure(starts.map { RealTimeFragment(spineIndex: $0.spine, offset: $0.offset, date: $0.date, label: $0.label, characters: 0) },
                       in: chapters)
    }

    /// По главе в день: глава — файл книги, у которого есть пункт оглавления; файлы без
    /// пункта продолжают главу. Без оглавления — каждый файл с текстом. Короткие (обложка,
    /// титул) приклеиваются к следующей.
    public static func chapterFragments(_ chapters: [String], titles: [Int: String] = [:]) -> [RealTimeFragment] {
        var starts: [Int] = []
        for (spine, text) in chapters.enumerated() {
            let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if titles.isEmpty ? hasText : titles[spine] != nil || (starts.isEmpty && hasText) { starts.append(spine) }
        }
        var fragments = measure(starts.map { spine in
            RealTimeFragment(spineIndex: spine, offset: 0, date: nil,
                             label: titles[spine].map(clip) ?? firstLine(chapters[spine]), characters: 0)
        }, in: chapters)
        // Короткое — к следующей главе: начало остаётся, подпись — следующей.
        var index = 0
        while index < fragments.count - 1 {
            if fragments[index].characters < minimumChapter {
                fragments[index].characters += fragments[index + 1].characters
                fragments[index].label = fragments[index + 1].label
                fragments.remove(at: index + 1)
            } else {
                index += 1
            }
        }
        if let last = fragments.last, fragments.count > 1, last.characters < minimumChapter {
            fragments[fragments.count - 2].characters += last.characters
            fragments.removeLast()
        }
        return fragments
    }

    /// Длина каждого фрагмента — до начала следующего (через границы файлов).
    static func measure(_ fragments: [RealTimeFragment], in chapters: [String]) -> [RealTimeFragment] {
        let total = chapters.reduce(0) { $0 + $1.utf16.count }
        var result = fragments
        for index in result.indices {
            let start = position(of: result[index], in: chapters)
            let end = index + 1 < result.count ? position(of: result[index + 1], in: chapters) : total
            result[index].characters = max(end - start, 0)
        }
        return result
    }

    static func position(of fragment: RealTimeFragment, in chapters: [String]) -> Int {
        chapters.prefix(fragment.spineIndex).reduce(0) { $0 + $1.utf16.count } + fragment.offset
    }

    static func isHeading(_ text: String) -> Bool {
        let lower = text.lowercased()
        return headingWords.contains { lower.contains($0) }
    }

    static func clean(_ text: String) -> String {
        clip(text.trimmingCharacters(in: StoryDateParser.trimSet))
    }

    static func firstLine(_ text: String) -> String {
        clip(lines(text).first { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }?.text ?? "")
    }

    /// До 60 знаков, по границе слова, с многоточием; оформление Гутенберга (`_`, `--`) убрано.
    static func clip(_ text: String) -> String {
        let plain = text.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "--", with: "—")
            .trimmingCharacters(in: StoryDateParser.trimSet.subtracting(CharacterSet(charactersIn: "!?")))
        guard plain.count > labelLength else { return plain }
        let cut = plain.prefix(labelLength)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return words.trimmingCharacters(in: StoryDateParser.trimSet) + "…"
    }
}

// MARK: - Расписание

/// Как книга приходит.
public enum RealTimeMode: String, Codable, CaseIterable, Sendable {
    /// По календарю книги: ждать настоящего 3 мая.
    case calendar
    /// По календарю книги, но книга уже идёт: прошедшие даты открыты сразу, дальше — по календарю.
    case catchUp
    /// Начать сегодня: первая дата книги — сегодня, остальные сдвинуты на столько же.
    case today
    /// По главе в день — когда дат в книге мало.
    case chapters

    public var usesDates: Bool { self != .chapters }
}

public enum RealTimeSchedule {
    /// Дни по датам книги, начиная с `firstYear`. Порядок — книги. Каждая следующая дата —
    /// вперёд от предыдущего дня (тот же год или следующий: «28 декабря → 2 января» —
    /// через Новый год, «9 мая → 31 декабря» — тот же год). Исключение — небольшой шаг
    /// назад, не больше `maxBackstep` дней: «3 мая → 1 мая» — это письмо другого
    /// корреспондента, написанное раньше, а не следующий год. Такое письмо приходит в
    /// тот же день, что предыдущее: дни доставки не убывают, читать — по порядку книги.
    public static func storyDays(_ dates: [StoryDate], firstYear: Int) -> [DayStamp] {
        guard let first = dates.first else { return [] }
        var reference = DayStamp(year: firstYear, month: first.month, day: first.day)
        var result = [reference]
        for date in dates.dropFirst() {
            let same = DayStamp(year: reference.year, month: date.month, day: date.day)
            let forward = same >= reference ? same : DayStamp(year: reference.year + 1, month: date.month, day: date.day)
            let backward = same < reference ? same : DayStamp(year: reference.year - 1, month: date.month, day: date.day)
            let isBackstep = backward.days(to: reference) <= maxBackstep && backward.days(to: reference) < reference.days(to: forward)
            // Шаг назад — в тот же день, что предыдущее; вперёд — в свой.
            if !isBackstep { reference = forward }
            result.append(reference)
        }
        return result
    }

    /// Насколько дата может откатиться назад и остаться в том же году: полтора месяца.
    /// Дальше — значит, рассказ перешёл в следующий год.
    public static let maxBackstep = 45

    /// День доставки каждого фрагмента. `start` — день, когда включили режим.
    public static func deliveries(_ fragments: [RealTimeFragment], mode: RealTimeMode, start: DayStamp) -> [DayStamp] {
        let dates = fragments.compactMap(\.date)
        guard !fragments.isEmpty else { return [] }
        guard mode.usesDates, dates.count == fragments.count else {
            return fragments.indices.map { start.adding($0) }
        }
        switch mode {
        case .calendar:
            // Первое настоящее «3 мая» с сегодняшнего дня.
            let thisYear = DayStamp(year: start.year, month: dates[0].month, day: dates[0].day)
            return storyDays(dates, firstYear: thisYear >= start ? start.year : start.year + 1)
        case .catchUp:
            guard let year = runningYear(dates, start: start) else {
                return deliveries(fragments, mode: .calendar, start: start)
            }
            return storyDays(dates, firstYear: year).map { max($0, start) }
        case .today:
            let days = storyDays(dates, firstYear: start.year)
            let shift = days[0].days(to: start)
            return days.map { $0.adding(shift) }
        case .chapters:
            return fragments.indices.map { start.adding($0) }
        }
    }

    /// Книга по календарю уже идёт: первая дата прошла, последняя — ещё нет (в этом году
    /// или в прошлом, если книга переходит через Новый год). Год первой даты или nil.
    public static func runningYear(_ dates: [StoryDate], start: DayStamp) -> Int? {
        for year in [start.year - 1, start.year] {
            let days = storyDays(dates, firstYear: year)
            if let first = days.first, let last = days.last, first < start, last >= start { return year }
        }
        return nil
    }

    /// «Присоединиться сейчас» имеет смысл: по календарю книга уже идёт.
    public static func canCatchUp(_ fragments: [RealTimeFragment], start: DayStamp) -> Bool {
        let dates = fragments.compactMap(\.date)
        return dates.count == fragments.count && runningYear(dates, start: start) != nil
    }
}

/// Сколько всего, сколько дней, когда первый и ближайший — для предпросмотра.
public struct RealTimePreview: Hashable, Sendable {
    public var fragments: Int
    /// Разных дней доставки.
    public var days: Int
    public var first: DayStamp
    public var last: DayStamp
    /// Открыто уже сегодня (наступившие даты и открытое досрочно).
    public var openToday: Int
    /// Ближайший закрытый фрагмент и его день.
    public var nextIndex: Int?
    public var nextDay: DayStamp?
}

// MARK: - Режим книги

/// Книга в реальном времени: как приходит, с какого дня, что открыто досрочно.
/// Лежит рядом с книгой, в `realtime.json`.
public struct RealTimeEdition: Codable, Hashable, Sendable {
    public var mode: RealTimeMode
    public var start: DayStamp
    public var fragments: [RealTimeFragment]
    /// Фрагменты с номером до этого включительно открыты кнопкой «не ждать»; −1 — ни одного.
    public var openedThrough: Int
    /// Знаков в главах при разборе: книгу заменили — фрагменты надо собрать заново.
    public var spineCharacters: [Int]
    public var createdAt: Date

    public init(mode: RealTimeMode, start: DayStamp, fragments: [RealTimeFragment], spineCharacters: [Int],
                openedThrough: Int = -1, createdAt: Date = Date()) {
        self.mode = mode
        self.start = start
        self.fragments = fragments
        self.spineCharacters = spineCharacters
        self.openedThrough = openedThrough
        self.createdAt = createdAt
    }

    public var deliveries: [DayStamp] { RealTimeSchedule.deliveries(fragments, mode: mode, start: start) }

    /// Первый закрытый фрагмент сегодня; nil — открыто всё. Дни доставки не убывают,
    /// поэтому всё дальше него тоже закрыто.
    public func firstLocked(today: DayStamp) -> Int? {
        let days = deliveries
        return days.indices.first { $0 > openedThrough && days[$0] > today }
    }

    /// Место дальше границы открытого: номер фрагмента, на котором стоим, и день, когда он откроется.
    public func lock(spineIndex: Int, offset: Int, today: DayStamp) -> (index: Int, day: DayStamp)? {
        guard let locked = firstLocked(today: today), fragments[locked].starts(atOrBefore: spineIndex, offset: offset) else {
            return nil
        }
        // На каком именно фрагменте стоим — для подписи «откроется 5 мая».
        let here = fragments.lastIndex { $0.starts(atOrBefore: spineIndex, offset: offset) } ?? locked
        return (here, deliveries[here])
    }

    /// Фрагменты, пришедшие в этот день.
    public func delivered(on day: DayStamp) -> [Int] {
        let days = deliveries
        return days.indices.filter { days[$0] == day }
    }

    /// «Не ждать»: открыть фрагменты по этот включительно.
    public mutating func openEarly(through index: Int) {
        openedThrough = max(openedThrough, min(index, fragments.count - 1))
    }

    public var isFinished: Bool { openedThrough >= fragments.count - 1 }

    public func preview(today: DayStamp) -> RealTimePreview? {
        RealTimeEdition.preview(deliveries, openedThrough: openedThrough, today: today)
    }

    public static func preview(_ days: [DayStamp], openedThrough: Int = -1, today: DayStamp) -> RealTimePreview? {
        guard let first = days.first, let last = days.last else { return nil }
        let next = days.indices.first { $0 > openedThrough && days[$0] > today }
        return RealTimePreview(
            fragments: days.count, days: Set(days).count, first: first, last: last,
            openToday: next ?? days.count, nextIndex: next, nextDay: next.map { days[$0] }
        )
    }
}

// MARK: - Уведомления

/// Уведомление одного дня одной книги: «Сегодня в „Дракуле“: Mina Murray's Journal · 4 мин».
public struct RealTimeNotice: Hashable, Sendable {
    public var id: String
    public var bookID: UUID
    public var day: DayStamp
    public var fireDate: Date
    public var title: String
    public var body: String
    /// Куда открыть книгу: первый фрагмент дня.
    public var locator: ReadingLocator
}

public enum RealTimeNotices {
    public static let prefix = "realtime-"
    /// Сколько уведомлений держать в очереди. В iOS ожидающих не больше 64 на приложение,
    /// а очередь общая с подборкой дня, сроками, «давно не читали» и дневником: остальным —
    /// два десятка. Окно скользит: при каждом запуске и уходе в фон ставится заново.
    public static let window = 40

    public struct Book: Sendable {
        public var id: UUID
        public var title: String
        public var edition: RealTimeEdition

        public init(id: UUID, title: String, edition: RealTimeEdition) {
            self.id = id
            self.title = title
            self.edition = edition
        }
    }

    /// Минут чтения на столько знаков при темпе `charactersPerSecond` — не меньше одной.
    public static func minutes(_ characters: Int, charactersPerSecond: Double) -> Int {
        max(1, Int((Double(characters) / max(charactersPerSecond, 1) / 60).rounded()))
    }

    /// Ближайшие `limit` уведомлений по всем книгам: день — одно уведомление на книгу, в
    /// `minutes` от полуночи. Прошедшие и открытые досрочно не ставятся. Если в окно влезло
    /// не всё, последнее просит открыть приложение — тогда окно сдвинется.
    public static func plan(_ books: [Book], minutes: Int, now: Date, calendar: Calendar = .current,
                            charactersPerSecond: Double, limit: Int = window) -> [RealTimeNotice] {
        var all: [RealTimeNotice] = []
        for book in books {
            let edition = book.edition
            let days = edition.deliveries
            var byDay: [DayStamp: [Int]] = [:]
            for index in days.indices where index > edition.openedThrough {
                byDay[days[index], default: []].append(index)
            }
            for (day, indices) in byDay {
                guard let fire = day.date(minutes: minutes, calendar: calendar), fire > now else { continue }
                let fragments = indices.map { edition.fragments[$0] }
                let total = fragments.reduce(0) { $0 + $1.characters }
                all.append(RealTimeNotice(
                    id: "\(prefix)\(book.id.uuidString)-\(day.key)-\(minutes)",
                    bookID: book.id, day: day, fireDate: fire,
                    title: String(localized: "Сегодня в «\(book.title)»"),
                    body: body(fragments.map(\.label), minutes: Self.minutes(total, charactersPerSecond: charactersPerSecond)),
                    locator: fragments[0].locator
                ))
            }
        }
        all.sort { ($0.fireDate, $0.id) < ($1.fireDate, $1.id) }
        guard all.count > limit else { return all }
        var window = Array(all.prefix(limit))
        // Своя метка у идентификатора: окно сдвинется — подсказка уйдёт с этого уведомления.
        window[limit - 1].id += "-more"
        window[limit - 1].body += "\n" + String(localized: "Чтобы следующие пришли, откройте MBook.")
        return window
    }

    /// «Mina Murray's Journal · 4 мин», «Апреля 8 и ещё 1 · 12 мин».
    static func body(_ labels: [String], minutes: Int) -> String {
        let first = labels.first { !$0.isEmpty } ?? String(localized: "Новый фрагмент")
        let head = labels.count > 1 ? String(localized: "\(first) и ещё \(labels.count - 1)") : first
        return String(localized: "\(head) · \(minutes) мин")
    }

    /// Что снять и что поставить: очередь переставляется не целиком, а по разнице — у
    /// неизменившихся уведомлений тот же идентификатор (книга, день, время).
    public static func diff(pending: [String], wanted: [RealTimeNotice]) -> (remove: [String], add: [RealTimeNotice]) {
        let mine = pending.filter { $0.hasPrefix(prefix) }
        let wantedIDs = Set(wanted.map(\.id))
        let existing = Set(mine)
        return (mine.filter { !wantedIDs.contains($0) }, wanted.filter { !existing.contains($0.id) })
    }
}

// MARK: - «Сегодня в книге»

/// Что пришло сегодня — для плашки на полке.
public struct RealTimeToday: Sendable {
    public struct Item: Sendable, Identifiable {
        public var book: BookRecord
        public var fragments: [RealTimeFragment]
        public var minutes: Int
        public var id: UUID { book.id }

        public var text: String { RealTimeNotices.body(fragments.map(\.label), minutes: minutes) }
    }

    public var items: [Item]

    public init(items: [Item]) {
        self.items = items
    }
}

extension LibraryStore {
    private func realTimeURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("realtime.json")
    }

    public func realTimeEdition(for bookID: UUID) -> RealTimeEdition? {
        guard let data = try? Data(contentsOf: realTimeURL(bookID)) else { return nil }
        return try? JSONDecoder().decode(RealTimeEdition.self, from: data)
    }

    /// nil — режим выключен.
    public func saveRealTimeEdition(_ edition: RealTimeEdition?, for bookID: UUID) {
        let url = realTimeURL(bookID)
        guard let edition else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        try? JSONEncoder().encode(edition).write(to: url, options: .atomic)
    }

    /// Книги в реальном времени, которые ещё не пришли целиком.
    public func realTimeBooks(today: DayStamp = DayStamp(Date())) async -> [(book: BookRecord, edition: RealTimeEdition)] {
        await books().compactMap { book in
            guard let edition = realTimeEdition(for: book.id), edition.firstLocked(today: today.adding(-1)) != nil else { return nil }
            return (book, edition)
        }
    }

    /// Пришедшее сегодня по всем книгам; минуты — по темпу чтения.
    public func realTimeToday(today: DayStamp = DayStamp(Date())) async -> RealTimeToday {
        let books = await realTimeBooks(today: today)
        guard !books.isEmpty else { return RealTimeToday(items: []) }
        let pace = ReadingStats.charactersPerSecond(readingSessions()) ?? ReadingProfile.defaultPace
        return RealTimeToday(items: books.compactMap { book, edition in
            let indices = edition.delivered(on: today)
            guard !indices.isEmpty else { return nil }
            let fragments = indices.map { edition.fragments[$0] }
            return .init(book: book, fragments: fragments,
                         minutes: RealTimeNotices.minutes(fragments.reduce(0) { $0 + $1.characters }, charactersPerSecond: pace))
        })
    }
}
