import Foundation
import MBookDomain

/// Главы книги в долях текста — для тепловой карты вне читалки (ADR-060).
/// Читалка знает их из документа; карточке книги и статистике документ открывать
/// незачем, поэтому при открытии книги они кладутся рядом с ней, в `outline.json`.
public struct BookOutline: Codable, Hashable, Sendable {
    public struct Chapter: Codable, Hashable, Sendable {
        public var title: String
        /// Первый файл главы; глава идёт до первого файла следующей.
        public var spineIndex: Int
        /// Начало и конец главы — доля книги в знаках, как у `progression`.
        public var start: Double
        public var end: Double

        public init(title: String, spineIndex: Int, start: Double, end: Double) {
            self.title = title
            self.spineIndex = spineIndex
            self.start = start
            self.end = end
        }
    }

    /// Знаков в каждом файле книги — веса, по которым читалка считает долю.
    public var spineCharacters: [Int]
    public var chapters: [Chapter]

    /// Главы — из оглавления: пункт на файл (подпункты-якоря внутри файла главу
    /// не делят). Что до первого пункта — «Начало». Без оглавления глав нет.
    public init(spineCharacters: [Int], toc: [TOCEntry]) {
        self.spineCharacters = spineCharacters
        let weights = spineCharacters.map { Double(max($0, 1)) }
        let total = max(weights.reduce(0, +), 1)
        var starts: [Double] = []
        var running = 0.0
        for weight in weights {
            starts.append(running / total)
            running += weight
        }

        var entries: [(title: String, spine: Int)] = []
        var seen = Set<Int>()
        func walk(_ items: [TOCEntry]) {
            for item in items {
                if item.spineIndex >= 0, item.spineIndex < spineCharacters.count, seen.insert(item.spineIndex).inserted {
                    entries.append((item.title.trimmingCharacters(in: .whitespacesAndNewlines), item.spineIndex))
                }
                walk(item.children)
            }
        }
        walk(toc)
        entries.sort { $0.spine < $1.spine }
        if let first = entries.first, first.spine > 0 {
            entries.insert((String(localized: "Начало"), 0), at: 0)
        }
        chapters = entries.enumerated().map { index, entry in
            let end = index + 1 < entries.count ? starts[entries[index + 1].spine] : 1
            return Chapter(title: entry.title, spineIndex: entry.spine, start: starts[entry.spine], end: end)
        }
    }

    /// Место в книге → доля: так же, как считает читалка (веса файлов в знаках).
    public func progression(spineIndex: Int, offset: Int) -> Double {
        guard spineCharacters.indices.contains(spineIndex) else { return 0 }
        let weights = spineCharacters.map { Double(max($0, 1)) }
        let total = max(weights.reduce(0, +), 1)
        let before = weights[..<spineIndex].reduce(0, +)
        let inside = min(max(Double(offset), 0), weights[spineIndex])
        return min(max((before + inside) / total, 0), 1)
    }

    /// Доля книги → место: файл и смещение в нём. Смещение — по знакам файла,
    /// поэтому переход точен до страницы, не до слова.
    public func locator(at progression: Double) -> ReadingLocator {
        let value = min(max(progression, 0), 1)
        let weights = spineCharacters.map { Double(max($0, 1)) }
        let total = max(weights.reduce(0, +), 1)
        let target = value * total
        var running = 0.0
        for (index, weight) in weights.enumerated() {
            if target < running + weight || index == weights.count - 1 {
                let offset = Int(min(max(target - running, 0), Double(max(spineCharacters[index], 0))))
                return ReadingLocator(spineIndex: index, characterOffset: offset, progression: value)
            }
            running += weight
        }
        return ReadingLocator(spineIndex: 0, characterOffset: 0, progression: value)
    }

    /// Глава, в которую попадает доля книги.
    public func chapterIndex(at progression: Double) -> Int? {
        guard !chapters.isEmpty else { return nil }
        return chapters.lastIndex { $0.start <= progression } ?? 0
    }

    /// Глава, к которой относится файл.
    public func chapterIndex(spineIndex: Int) -> Int? {
        guard !chapters.isEmpty else { return nil }
        return chapters.lastIndex { $0.spineIndex <= spineIndex } ?? 0
    }
}

/// Тепловая карта книги: где читатель провёл время и с какой скоростью, где
/// закрывал книгу, куда возвращался, где цитаты и заметки (ADR-060). Чистая
/// агрегация без интерфейса — под тестами.
public struct BookHeatmap: Hashable, Sendable {
    /// Участок книги — 1 % текста.
    public struct Cell: Hashable, Identifiable, Sendable {
        public let index: Int
        public let start: Double
        public let end: Double
        public var seconds: Double = 0
        public var characters: Double = 0
        public var rereadSeconds: Double = 0
        public var returns = 0
        /// Сколько раз здесь закрывали книгу (конец сессии).
        public var stops = 0
        public var quotes = 0
        public var notes = 0
        /// Темп участка, знаков в секунду; nil — прочитано слишком мало, чтобы судить.
        public var pace: Double?
        /// Темп относительно обычного: 1 — как всегда, 0,5 — вдвое медленнее.
        public var relativePace: Double?
        /// То же, сглаженное с соседними участками, — для цвета полосы: темп одной
        /// страницы скачет, и без сглаживания полоса рябит.
        public var smoothedRelativePace: Double?
        public var id: Int { index }

        public var isRead: Bool { seconds > 0 }
        public var middle: Double { (start + end) / 2 }
    }

    /// Сводка по главе.
    public struct ChapterSummary: Hashable, Identifiable, Sendable {
        public let index: Int
        public let title: String
        public let start: Double
        public let end: Double
        public var seconds: Double = 0
        public var characters: Double = 0
        public var rereadSeconds: Double = 0
        public var returns = 0
        public var stops = 0
        public var quotes = 0
        public var notes = 0
        public var pace: Double?
        public var relativePace: Double?
        /// Участок главы, где чаще всего закрывали книгу, — туда ведёт список остановок.
        public var topStop: Double?
        public var id: Int { index }

        public var marks: Int { quotes + notes }
    }

    public var cells: [Cell]
    public var chapters: [ChapterSummary]
    /// Темп, с которым сравниваются участки: обычный темп читателя по всем книгам,
    /// а пока его нет — средний по этой книге.
    public var referencePace: Double?

    /// Меньше этого времени на участке темп не показывается: полминуты на страницу
    /// дают случайную цифру.
    public static let minimumPaceSeconds: Double = 20
    /// Главу в «самые медленные» берём, только если её читали хотя бы 2 минуты.
    public static let minimumChapterSeconds: Double = 120
    /// Конец сессии на последнем проценте книги — дочитали, а не бросили.
    public static let finishedProgression = 0.99

    public var hasData: Bool { cells.contains { $0.isRead || $0.stops > 0 } }
    public var totalSeconds: Double { cells.reduce(0) { $0 + $1.seconds } }

    /// Сессии этой книги → участки и главы. `usualPace` — обычный темп читателя
    /// (`ReadingStats.charactersPerSecond` по всем книгам).
    public static func build(
        sessions: [ReadingSession],
        outline: BookOutline?,
        annotations: BookAnnotations = BookAnnotations(),
        usualPace: Double? = nil,
        binCount: Int = ReadingSpan.binCount
    ) -> BookHeatmap {
        let count = max(binCount, 1)
        var cells = (0..<count).map { index in
            Cell(index: index, start: Double(index) / Double(count), end: Double(index + 1) / Double(count))
        }
        func bin(_ value: Double) -> Int { min(max(Int(value * Double(count)), 0), count - 1) }
        let scale = Double(count) / Double(ReadingSpan.binCount)

        for session in sessions {
            // Сессия с быстрым чтением по слову (ADR-079) — новая, даже если участков
            // нет: её время по книге не раскладывается, его на карте нет вовсе.
            if let spans = session.spans, !spans.isEmpty || session.rapidSeconds != nil {
                for span in spans {
                    // Участки сессии — всегда по 1 %; при другой сетке — в ту, куда попадает середина.
                    let index = min(Int((Double(span.bin) + 0.5) * scale), count - 1)
                    cells[index].seconds += span.seconds
                    cells[index].characters += Double(span.characters)
                    cells[index].rereadSeconds += span.rereadSeconds
                    cells[index].returns += span.returns
                }
            } else {
                spread(session, into: &cells, count: count)
            }
            if session.endProgression < finishedProgression {
                cells[bin(session.endProgression)].stops += 1
            }
        }

        if let outline {
            for highlight in annotations.highlights {
                let at = bin(outline.progression(spineIndex: highlight.spineIndex, offset: highlight.startOffset))
                cells[at].quotes += 1
                if highlight.note?.isEmpty == false { cells[at].notes += 1 }
            }
            for ink in annotations.inks {
                cells[bin(outline.progression(spineIndex: ink.spineIndex, offset: ink.startOffset))].notes += 1
            }
            for bookmark in annotations.bookmarks where bookmark.note?.isEmpty == false {
                cells[bin(outline.progression(spineIndex: bookmark.spineIndex, offset: bookmark.characterOffset))].notes += 1
            }
        }

        for index in cells.indices {
            cells[index].pace = pace(characters: cells[index].characters, seconds: cells[index].seconds)
        }
        let reference = usualPace.flatMap { $0 > 0 ? $0 : nil } ?? bookPace(cells)
        if let reference {
            for index in cells.indices {
                cells[index].relativePace = cells[index].pace.map { $0 / reference }
            }
            for index in cells.indices where cells[index].isRead {
                let window = cells[max(index - 1, 0)...min(index + 1, count - 1)].filter(\.isRead)
                let seconds = window.reduce(0) { $0 + $1.seconds }
                let characters = window.reduce(0) { $0 + $1.characters }
                if let pace = pace(characters: characters, seconds: seconds) {
                    cells[index].smoothedRelativePace = pace / reference
                }
            }
        }

        let chapters = outline.map { summarize(cells: cells, outline: $0, annotations: annotations, sessions: sessions,
                                                reference: reference) } ?? []
        return BookHeatmap(cells: cells, chapters: chapters, referencePace: reference)
    }

    /// Сессия без участков (записана до карты или аудиокнига): её время и знаки —
    /// ровно по прочитанному от начала до конца. Стояли на месте — всё в один участок.
    private static func spread(_ session: ReadingSession, into cells: inout [Cell], count: Int) {
        let from = min(max(session.startProgression, 0), 1)
        let to = min(max(session.endProgression, 0), 1)
        guard to > from else {
            let index = min(max(Int(to * Double(count)), 0), count - 1)
            cells[index].seconds += session.activeSeconds
            cells[index].characters += Double(session.charactersRead)
            return
        }
        let length = to - from
        for index in cells.indices {
            let overlap = min(cells[index].end, to) - max(cells[index].start, from)
            guard overlap > 0 else { continue }
            let share = overlap / length
            cells[index].seconds += session.activeSeconds * share
            cells[index].characters += Double(session.charactersRead) * share
        }
    }

    private static func pace(characters: Double, seconds: Double) -> Double? {
        guard seconds >= minimumPaceSeconds, characters > 0 else { return nil }
        return characters / seconds
    }

    private static func bookPace(_ cells: [Cell]) -> Double? {
        let counted = cells.filter { $0.pace != nil }
        let seconds = counted.reduce(0) { $0 + $1.seconds }
        let characters = counted.reduce(0) { $0 + $1.characters }
        guard seconds > 0, characters > 0 else { return nil }
        return characters / seconds
    }

    /// Главы: время и знаки — по участкам пропорционально перекрытию (глава может
    /// начаться посреди процента), остановки и цитаты — точно по месту.
    private static func summarize(
        cells: [Cell], outline: BookOutline, annotations: BookAnnotations, sessions: [ReadingSession],
        reference: Double?
    ) -> [ChapterSummary] {
        var result = outline.chapters.enumerated().map { index, chapter in
            ChapterSummary(index: index, title: chapter.title, start: chapter.start, end: chapter.end)
        }
        guard !result.isEmpty else { return [] }
        for index in result.indices {
            let chapter = result[index]
            for cell in cells {
                let overlap = min(cell.end, chapter.end) - max(cell.start, chapter.start)
                guard overlap > 0 else { continue }
                let share = overlap / (cell.end - cell.start)
                result[index].seconds += cell.seconds * share
                result[index].characters += cell.characters * share
                result[index].rereadSeconds += cell.rereadSeconds * share
            }
        }
        for cell in cells where cell.returns > 0 {
            if let chapter = outline.chapterIndex(at: cell.start) { result[chapter].returns += cell.returns }
        }
        var stopPlaces: [Int: [Double]] = [:]
        for session in sessions where session.endProgression < finishedProgression {
            guard let chapter = outline.chapterIndex(at: session.endProgression) else { continue }
            result[chapter].stops += 1
            stopPlaces[chapter, default: []].append(session.endProgression)
        }
        for highlight in annotations.highlights {
            guard let chapter = outline.chapterIndex(spineIndex: highlight.spineIndex) else { continue }
            result[chapter].quotes += 1
            if highlight.note?.isEmpty == false { result[chapter].notes += 1 }
        }
        for ink in annotations.inks {
            if let chapter = outline.chapterIndex(spineIndex: ink.spineIndex) { result[chapter].notes += 1 }
        }
        for bookmark in annotations.bookmarks where bookmark.note?.isEmpty == false {
            if let chapter = outline.chapterIndex(spineIndex: bookmark.spineIndex) { result[chapter].notes += 1 }
        }
        for index in result.indices {
            let chapter = result[index]
            if chapter.seconds >= minimumPaceSeconds, chapter.characters > 0 {
                let pace = chapter.characters / chapter.seconds
                result[index].pace = pace
                result[index].relativePace = reference.map { pace / $0 }
            }
            // Самое частое место остановки — участок, куда попало больше концов сессий.
            if let places = stopPlaces[index] {
                let byCell = Dictionary(grouping: places) { ReadingSpan.bin($0) }
                if let top = byCell.max(by: { ($0.value.count, -$0.key) < ($1.value.count, -$1.key) }) {
                    result[index].topStop = top.value.min()
                }
            }
        }
        return result
    }

    // MARK: - Списки

    /// Самые медленные главы: темп ниже всего, прочитано хотя бы 2 минуты.
    public func slowestChapters(limit: Int = 3) -> [ChapterSummary] {
        Array(chapters
            .filter { $0.relativePace != nil && $0.seconds >= Self.minimumChapterSeconds }
            .sorted { ($0.relativePace ?? 0, $0.index) < ($1.relativePace ?? 0, $1.index) }
            .prefix(limit))
    }

    /// Где чаще всего закрывали книгу.
    public func stopChapters(limit: Int = 3) -> [ChapterSummary] {
        Array(chapters.filter { $0.stops > 0 }
            .sorted { ($0.stops, -$0.index) > ($1.stops, -$1.index) }
            .prefix(limit))
    }

    /// Главы с наибольшим числом цитат и заметок.
    public func quoteChapters(limit: Int = 3) -> [ChapterSummary] {
        Array(chapters.filter { $0.marks > 0 }
            .sorted { ($0.marks, -$0.index) > ($1.marks, -$1.index) }
            .prefix(limit))
    }

    /// Где перечитывали: хотя бы минута позади самого дальнего места.
    public func rereadChapters(limit: Int = 3) -> [ChapterSummary] {
        Array(chapters.filter { $0.rereadSeconds >= 60 }
            .sorted { ($0.rereadSeconds, -Double($0.index)) > ($1.rereadSeconds, -Double($1.index)) }
            .prefix(limit))
    }

    /// Глава, в которую попадает доля книги.
    public func chapter(at progression: Double) -> ChapterSummary? {
        chapters.last { $0.start <= progression } ?? chapters.first
    }

    // MARK: - Подписи

    /// Как темп отличается от обычного: «медленнее обычного на 25 %» и т. п.
    public static func paceDescription(_ relative: Double?) -> String? {
        guard let relative, relative > 0 else { return nil }
        let percent = Int(((relative - 1) * 100).rounded())
        if abs(percent) < 8 { return String(localized: "в обычном темпе") }
        if percent < 0 { return String(localized: "медленнее обычного на \(-percent) %") }
        return String(localized: "быстрее обычного на \(percent) %")
    }

    /// «Остановок: 3» — без числительных, которым нужны формы множественного числа.
    public static func stopsDescription(_ stops: Int) -> String {
        String(localized: "остановок: \(stops)")
    }
}

extension LibraryStore {
    // MARK: - Карта книги

    private func outlineURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("outline.json")
    }

    public func outline(for bookID: UUID) -> BookOutline? {
        guard let data = try? Data(contentsOf: outlineURL(bookID)) else { return nil }
        return try? JSONDecoder().decode(BookOutline.self, from: data)
    }

    /// Главы книги пишет читалка при открытии; одинаковые не переписываются.
    public func saveOutline(_ outline: BookOutline, for bookID: UUID) {
        guard self.outline(for: bookID) != outline else { return }
        try? FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        try? JSONEncoder().encode(outline).write(to: outlineURL(bookID), options: .atomic)
    }

    /// Тепловая карта книги из того, что лежит на диске. nil — книгу не читали.
    /// Перечитанной книги — нынешнего прочтения (ADR-099); прошлые — в сравнении прочтений.
    public func heatmap(for bookID: UUID) async -> BookHeatmap? {
        let all = readingSessions()
        var sessions = all.filter { $0.bookID == bookID }
        var notes = annotations(for: bookID)
        let passes = await readingPasses(for: bookID)
        if passes.count > 1 {
            let current = passes.count - 1
            // Нынешнее только началось — показываем прошлое, а не пустую карту.
            let own = ReadingPasses.sessions(sessions, pass: current, in: passes)
            let pass = own.isEmpty ? current - 1 : current
            sessions = ReadingPasses.sessions(sessions, pass: pass, in: passes)
            notes = ReadingPasses.annotations(notes, pass: pass, in: passes)
        }
        guard !sessions.isEmpty else { return nil }
        let heatmap = BookHeatmap.build(
            sessions: sessions, outline: outline(for: bookID), annotations: notes,
            usualPace: ReadingStats.charactersPerSecond(all)
        )
        return heatmap.hasData ? heatmap : nil
    }
}
