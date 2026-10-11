import Foundation
import MBookDomain

/// Отметка на полях «Я при прошлом чтении» (ADR-099): где тогда остановились на
/// несколько дней, где читали заметно быстрее или медленнее обычного, заметка или
/// закладка того времени — с датой.
public struct PastReadingMark: Hashable, Identifiable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// Закрыли книгу здесь и вернулись к ней через столько календарных дней.
        case paused(days: Int)
        /// Темп участка к обычному: 2 — вдвое быстрее, 0,5 — вдвое медленнее.
        case pace(ratio: Double)
        /// Заметка к цитате или закладке.
        case note(String)
        /// Закладка без заметки.
        case bookmark
    }

    public let id: Int
    public let kind: Kind
    /// Где: глава и смещение в её тексте (как у локатора).
    public let spineIndex: Int
    public let offset: Int
    /// Доля книги — для порядка и для книг без карты глав.
    public let progression: Double
    public let date: Date

    /// Знак на полях: по нему отметки различимы, не раскрывая их.
    public var glyph: String {
        switch kind {
        case .paused: "‖"
        case .pace(let ratio): ratio >= 1 ? "»" : "«"
        case .note: "✎"
        case .bookmark: "▾"
        }
    }

    /// Что сказать, когда отметку раскрыли.
    public var title: String {
        switch kind {
        case .paused(let days): String(localized: "Здесь вы остановились на \(days) дн.")
        case .pace(let ratio): String(localized: "Здесь вы читали \(PastReading.paceText(ratio))")
        case .note(let text): text
        case .bookmark: String(localized: "Здесь была закладка")
        }
    }

    /// Подпись под ней: дата того чтения.
    public var caption: String {
        let day = date.formatted(.dateTime.day().month(.abbreviated).year())
        switch kind {
        case .note: return String(localized: "Заметка · \(day)")
        case .bookmark: return String(localized: "Закладка · \(day)")
        case .paused, .pace: return day
        }
    }
}

/// Что показать в читалке из прошлого прочтения (ADR-099). Чистые функции.
public enum PastReading {
    /// Перерыв в чтении от трёх дней — «здесь вы остановились».
    public static let pauseDays = 3
    /// В полтора раза быстрее или медленнее обычного — уже заметно.
    public static let paceRatio = 1.5
    /// Участок с отметкой темпа читали хотя бы минуту: страница за полминуты — не повод.
    public static let minimumRunSeconds: Double = 60

    /// Слой прошлого прочтения: какие цитаты приглушить и какие отметки поставить на поля.
    public struct Layer: Hashable, Sendable {
        /// Номер (с единицы) прочтения, из которого отметки.
        public let passNumber: Int
        /// Начало нынешнего прочтения: всё созданное раньше — «тогда».
        public let currentStart: Date?
        public let marks: [PastReadingMark]
        /// Цитаты прошлых прочтений — приглушённым стилем.
        public let highlightIDs: Set<UUID>

        public var isEmpty: Bool { marks.isEmpty && highlightIDs.isEmpty }
    }

    /// Слой для нынешнего прочтения: отметки — из предыдущего, приглушённые цитаты — из
    /// всех прежних. Одно прочтение — слоя нет.
    public static func layer(
        passes: [ReadingPass], sessions: [ReadingSession], annotations: BookAnnotations,
        outline: BookOutline?, usualPace: Double?, calendar: Calendar = .current
    ) -> Layer? {
        guard passes.count > 1 else { return nil }
        let current = passes.count - 1
        let previous = current - 1
        let past = ReadingPasses.sessions(sessions, pass: previous, in: passes)
        let pastNotes = ReadingPasses.annotations(annotations, pass: previous, in: passes)
        let ids = Set(annotations.highlights.filter { ReadingPasses.index(of: $0.createdAt, in: passes) < current }.map(\.id))
        return Layer(
            passNumber: previous + 1,
            currentStart: passes[current].startedAt,
            marks: marks(sessions: past, annotations: pastNotes, outline: outline, usualPace: usualPace, calendar: calendar),
            highlightIDs: ids
        )
    }

    /// Отметки прошлого прочтения по его сессиям и заметкам, в порядке книги.
    /// Без карты глав (`outline`) остановки и темп привязать к тексту нечем — только заметки.
    public static func marks(
        sessions: [ReadingSession], annotations: BookAnnotations, outline: BookOutline?, usualPace: Double?,
        calendar: Calendar = .current
    ) -> [PastReadingMark] {
        var found: [(kind: PastReadingMark.Kind, spine: Int, offset: Int, progression: Double, date: Date)] = []
        if let outline {
            for pause in pauses(sessions, calendar: calendar) {
                let place = outline.locator(at: pause.progression)
                found.append((.paused(days: pause.days), place.spineIndex, place.characterOffset, pause.progression, pause.date))
            }
            for run in paceRuns(sessions, usualPace: usualPace) {
                let place = outline.locator(at: run.progression)
                found.append((.pace(ratio: run.ratio), place.spineIndex, place.characterOffset, run.progression, run.date))
            }
        }
        func progression(_ spine: Int, _ offset: Int) -> Double {
            outline?.progression(spineIndex: spine, offset: offset) ?? 0
        }
        for highlight in annotations.highlights {
            guard let note = highlight.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { continue }
            found.append((.note(note), highlight.spineIndex, highlight.startOffset,
                          progression(highlight.spineIndex, highlight.startOffset), highlight.createdAt))
        }
        for bookmark in annotations.bookmarks {
            let note = bookmark.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            found.append((note.isEmpty ? .bookmark : .note(note), bookmark.spineIndex, bookmark.characterOffset,
                          progression(bookmark.spineIndex, bookmark.characterOffset), bookmark.createdAt))
        }
        return found
            .sorted { ($0.spine, $0.offset, $0.date) < ($1.spine, $1.offset, $1.date) }
            .enumerated()
            .map { index, item in
                PastReadingMark(id: index, kind: item.kind, spineIndex: item.spine, offset: item.offset,
                                progression: item.progression, date: item.date)
            }
    }

    /// Перерывы: книгу закрыли не в конце и открыли снова через `pauseDays` календарных
    /// дней и больше. Место — где закрыли, дата — когда.
    static func pauses(_ sessions: [ReadingSession], calendar: Calendar) -> [(progression: Double, days: Int, date: Date)] {
        let sorted = sessions.sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
        var result: [(progression: Double, days: Int, date: Date)] = []
        for (a, b) in zip(sorted, sorted.dropFirst()) where a.endProgression < Shelf.finishedThreshold {
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: a.endedAt),
                                               to: calendar.startOfDay(for: b.startedAt)).day ?? 0
            if days >= pauseDays { result.append((a.endProgression, days, a.endedAt)) }
        }
        return result
    }

    /// Участки, где тогда читали в полтора раза быстрее или медленнее обычного: соседние
    /// проценты одного знака темпа — один участок; темп — по сумме знаков и секунд
    /// участка; отметка — в его начале, дата — первой сессии на нём.
    static func paceRuns(_ sessions: [ReadingSession], usualPace: Double?) -> [(progression: Double, ratio: Double, date: Date)] {
        let heatmap = BookHeatmap.build(sessions: sessions, outline: nil, usualPace: usualPace)
        guard let reference = heatmap.referencePace, reference > 0 else { return [] }
        func sign(_ cell: BookHeatmap.Cell) -> Int {
            guard cell.pace != nil, let relative = cell.smoothedRelativePace ?? cell.relativePace else { return 0 }
            if relative >= paceRatio { return 1 }
            if relative <= 1 / paceRatio { return -1 }
            return 0
        }
        var result: [(progression: Double, ratio: Double, date: Date)] = []
        var index = 0
        let cells = heatmap.cells
        while index < cells.count {
            let kind = sign(cells[index])
            guard kind != 0 else { index += 1; continue }
            var end = index
            while end + 1 < cells.count, sign(cells[end + 1]) == kind { end += 1 }
            let run = cells[index...end]
            let seconds = run.reduce(0) { $0 + $1.seconds }
            let characters = run.reduce(0) { $0 + $1.characters }
            if seconds >= minimumRunSeconds, characters > 0 {
                let ratio = characters / seconds / reference
                // Сглаживание могло дотянуть участок до порога, а сам он — нет.
                if kind > 0 ? ratio >= paceRatio * 0.9 : ratio <= 1 / (paceRatio * 0.9),
                   let date = firstSession(at: cells[index], in: sessions) {
                    result.append((cells[index].start, ratio, date))
                }
            }
            index = end + 1
        }
        return result
    }

    /// Когда впервые читали участок: сессия, у которой есть время на нём (или, без
    /// участков, которая его прошла).
    private static func firstSession(at cell: BookHeatmap.Cell, in sessions: [ReadingSession]) -> Date? {
        let bin = ReadingSpan.bin(cell.start + 1e-9)
        return sessions.filter { session in
            if let spans = session.spans, !spans.isEmpty { return spans.contains { $0.bin == bin && $0.seconds > 0 } }
            return min(session.startProgression, session.endProgression) <= cell.end
                && max(session.startProgression, session.endProgression) >= cell.start
        }
        .map(\.startedAt).min()
    }

    /// «вдвое быстрее обычного», «в полтора раза медленнее обычного», «в 4 раза быстрее обычного».
    public static func paceText(_ ratio: Double) -> String {
        let faster = ratio >= 1
        let times = faster ? ratio : 1 / max(ratio, 0.0001)
        switch times {
        case ..<1.75:
            return faster ? String(localized: "в полтора раза быстрее обычного") : String(localized: "в полтора раза медленнее обычного")
        case ..<2.5:
            return faster ? String(localized: "вдвое быстрее обычного") : String(localized: "вдвое медленнее обычного")
        case ..<3.5:
            return faster ? String(localized: "втрое быстрее обычного") : String(localized: "втрое медленнее обычного")
        default:
            let count = Int(times.rounded())
            return faster ? String(localized: "в \(count) раз быстрее обычного") : String(localized: "в \(count) раз медленнее обычного")
        }
    }
}

// MARK: - Сравнение прочтений

/// Два прочтения рядом (ADR-099): время, темп, дни, что выделяли тогда и сейчас, общие и
/// разные цитаты, где темп изменился сильнее всего, тепловые карты.
public struct ReadingPassComparison: Sendable {
    public struct Side: Sendable {
        public let number: Int
        public let startedAt: Date?
        public let finishedAt: Date?
        /// Активное время чтения.
        public let seconds: Double
        public let sessions: Int
        /// Дней, в которые читали.
        public let readingDays: Int
        /// Календарных дней от первого чтения до конца (или до последнего чтения).
        public let calendarDays: Int?
        /// Темп, знаков в секунду; nil — мало данных.
        public let pace: Double?
        /// Докуда дошли.
        public let reached: Double
        public let highlights: [Highlight]
        /// Заметки: к цитатам, к закладкам, рукописные.
        public let notes: Int
        public let heatmap: BookHeatmap
        /// Прочтение до MBook: известна только дата.
        public let isOutside: Bool

        public var hasData: Bool { seconds > 0 || !highlights.isEmpty }
    }

    public struct QuotePair: Hashable, Identifiable, Sendable {
        public let then: Highlight
        public let now: Highlight
        public var id: UUID { now.id }
    }

    /// Участок, где темп изменился: глава или десятая часть книги.
    public struct PaceChange: Hashable, Identifiable, Sendable {
        public let title: String
        public let start: Double
        public let end: Double
        /// Темп тогда и сейчас, знаков в секунду.
        public let thenPace: Double
        public let nowPace: Double
        public var id: Double { start }
        /// Во сколько раз сейчас быстрее (больше 1) или медленнее.
        public var ratio: Double { nowPace / thenPace }

        /// «сейчас быстрее на 40 %», «сейчас медленнее вдвое».
        public var text: String {
            let percent = Int(((ratio - 1) * 100).rounded())
            let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
            if ratio >= 2 { return String(localized: "сейчас быстрее в \(ratio.formatted(style)) раза") }
            if ratio <= 0.5 { return String(localized: "сейчас медленнее в \((1 / ratio).formatted(style)) раза") }
            return percent >= 0 ? String(localized: "сейчас быстрее на \(percent) %") : String(localized: "сейчас медленнее на \(-percent) %")
        }
    }

    public let then: Side
    public let now: Side
    public let common: [QuotePair]
    public let onlyThen: [Highlight]
    public let onlyNow: [Highlight]
    /// Сильнее всего изменился темп — по убыванию изменения, не больше четырёх.
    public let paceChanges: [PaceChange]

    /// Изменение темпа меньше этого — не изменение: темп одной главы скачет и так.
    public static let paceChangeThreshold = 1.2
    /// Участок в сравнение темпа — если в обоих прочтениях на нём была хотя бы минута.
    public static let minimumSegmentSeconds: Double = 60

    public static func make(
        passes: [ReadingPass], then: Int, now: Int, sessions: [ReadingSession], annotations: BookAnnotations,
        outline: BookOutline?, usualPace: Double?, recordFinishedAt: Date?, calendar: Calendar = .current
    ) -> ReadingPassComparison {
        func side(_ index: Int) -> Side {
            let own = ReadingPasses.sessions(sessions, pass: index, in: passes)
            let notes = ReadingPasses.annotations(annotations, pass: index, in: passes)
            let heatmap = BookHeatmap.build(sessions: own, outline: outline, annotations: notes, usualPace: usualPace)
            let finished = ReadingPasses.finishDate(of: index, in: passes, sessions: sessions, recordFinishedAt: recordFinishedAt)
            let start = passes[index].isOutside ? nil : ([passes[index].startedAt] + own.map(\.startedAt)).compactMap { $0 }.min()
            let days = Set(own.map { calendar.startOfDay(for: $0.startedAt) }).count
            var span: Int?
            if let first = own.map(\.startedAt).min(), let last = finished ?? own.map(\.endedAt).max() {
                span = (calendar.dateComponents([.day], from: calendar.startOfDay(for: first),
                                                to: calendar.startOfDay(for: last)).day ?? 0) + 1
            }
            let counted = heatmap.cells.filter { $0.pace != nil }
            let seconds = counted.reduce(0) { $0 + $1.seconds }
            let characters = counted.reduce(0) { $0 + $1.characters }
            let noteCount = notes.highlights.filter { $0.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }.count
                + notes.bookmarks.filter { $0.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }.count
                + notes.inks.count
            return Side(
                number: index + 1, startedAt: start, finishedAt: finished,
                seconds: own.reduce(0) { $0 + $1.activeSeconds }, sessions: own.count, readingDays: days,
                calendarDays: span, pace: seconds >= 120 && characters > 0 ? characters / seconds : nil,
                reached: own.map { max($0.startProgression, $0.endProgression) }.max() ?? (finished != nil ? 1 : 0),
                highlights: notes.sortedHighlights, notes: noteCount, heatmap: heatmap,
                isOutside: passes[index].isOutside
            )
        }
        let a = side(then), b = side(now)

        // Цитаты: общие — перекрываются в тексте одной главы.
        var common: [QuotePair] = []
        var matchedThen = Set<UUID>()
        var onlyNow: [Highlight] = []
        for quote in b.highlights {
            if let old = a.highlights.first(where: {
                !matchedThen.contains($0.id) && $0.overlaps(spineIndex: quote.spineIndex, start: quote.startOffset, end: quote.endOffset)
            }) {
                matchedThen.insert(old.id)
                common.append(QuotePair(then: old, now: quote))
            } else {
                onlyNow.append(quote)
            }
        }
        let onlyThen = a.highlights.filter { !matchedThen.contains($0.id) }

        return ReadingPassComparison(
            then: a, now: b, common: common, onlyThen: onlyThen, onlyNow: onlyNow,
            paceChanges: paceChanges(a.heatmap, b.heatmap)
        )
    }

    /// Где темп изменился: по главам, если их не меньше трёх, иначе по десятым долям книги.
    static func paceChanges(_ then: BookHeatmap, _ now: BookHeatmap) -> [PaceChange] {
        var segments: [(title: String, start: Double, end: Double, then: Double?, now: Double?)] = []
        if then.chapters.count >= 3, then.chapters.count == now.chapters.count {
            for (a, b) in zip(then.chapters, now.chapters) {
                segments.append((a.title, a.start, a.end,
                                 a.seconds >= minimumSegmentSeconds ? a.pace : nil,
                                 b.seconds >= minimumSegmentSeconds ? b.pace : nil))
            }
        } else {
            let count = then.cells.count
            for part in 0..<10 {
                let range = (part * count / 10)..<((part + 1) * count / 10)
                func pace(_ cells: ArraySlice<BookHeatmap.Cell>) -> Double? {
                    let seconds = cells.reduce(0) { $0 + $1.seconds }
                    let characters = cells.reduce(0) { $0 + $1.characters }
                    return seconds >= minimumSegmentSeconds && characters > 0 ? characters / seconds : nil
                }
                let title = String(localized: "\(part * 10)–\((part + 1) * 10) % книги")
                segments.append((title, Double(part) / 10, Double(part + 1) / 10,
                                 pace(then.cells[range]), now.cells.count == count ? pace(now.cells[range]) : nil))
            }
        }
        return segments.compactMap { segment -> PaceChange? in
            guard let a = segment.then, let b = segment.now, a > 0, b > 0 else { return nil }
            guard abs(log(b / a)) >= log(paceChangeThreshold) else { return nil }
            return PaceChange(title: segment.title, start: segment.start, end: segment.end, thenPace: a, nowPace: b)
        }
        .sorted { (abs(log($0.ratio)), -$0.start) > (abs(log($1.ratio)), -$1.start) }
        .prefix(4)
        .map { $0 }
    }

    /// Одной строкой — как изменился темп всей книги.
    public var paceLine: String? {
        guard let a = then.pace, let b = now.pace, a > 0 else { return nil }
        let percent = Int(((b / a - 1) * 100).rounded())
        if abs(percent) < 5 { return String(localized: "Темп — как в прошлый раз") }
        return percent > 0 ? String(localized: "Сейчас вы читаете быстрее на \(percent) %")
            : String(localized: "Сейчас вы читаете медленнее на \(-percent) %")
    }

    /// Темп страницами в минуту не скажешь — у страниц разный размер; знаки в минуту.
    public static func paceText(_ pace: Double?) -> String {
        guard let pace else { return "—" }
        return String(localized: "\(Int((pace * 60).rounded())) зн./мин")
    }
}
