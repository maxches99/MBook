import Foundation
import MBookAudio
import MBookDomain

/// Цвет цитаты. Хранится номером: так файл не зависит от того, как цвет
/// выглядит в конкретной теме.
public enum HighlightColor: Int, Codable, CaseIterable, Sendable {
    case yellow, green, blue, pink

    public var title: String {
        switch self {
        case .yellow: String(localized: "Жёлтый")
        case .green: String(localized: "Зелёный")
        case .blue: String(localized: "Синий")
        case .pink: String(localized: "Розовый")
        }
    }
}

/// Заметка надиктована голосом (ADR-117): текст распознан на устройстве и лежит в
/// `note` закладки, здесь — только то, что было голосом. Поле необязательное:
/// старые версии его не знают и читают закладку как обычную.
public struct VoiceNote: Codable, Hashable, Sendable {
    /// Сколько надиктовано, секунды (все диктовки к этой закладке).
    public var seconds: Double
    /// Язык распознавания («ru-RU»).
    public var locale: String?
    /// Файлы записей в папке голосовых заметок книги (`voice-notes/`), если запись
    /// хранить разрешили. Только на устройстве, где записывали: синхронизация
    /// переносит текст, а не звук.
    public var recordings: [String]?

    public init(seconds: Double, locale: String? = nil, recordings: [String]? = nil) {
        self.seconds = seconds
        self.locale = locale
        self.recordings = recordings.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Ещё одна диктовка к той же закладке.
    public func adding(_ other: VoiceNote) -> VoiceNote {
        VoiceNote(seconds: seconds + other.seconds, locale: other.locale ?? locale,
                  recordings: (recordings ?? []) + (other.recordings ?? []))
    }
}

/// Закладка на место в книге. Позиция — как у `ReadingLocator`: смещение в тексте
/// главы, не номер страницы, поэтому закладка переживает смену кегля. У аудиокниги
/// (ADR-117) — как у места аудиокниги: глава и миллисекунды, `elementID` — «audio».
public struct Bookmark: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let spineIndex: Int
    public let characterOffset: Int
    public let elementID: String?
    /// Первые слова страницы — чтобы в списке было понятно, что это за место.
    public let preview: String
    public var note: String?
    public let createdAt: Date
    /// Когда правили заметку, — для синхронизации: побеждает свежая правка.
    public var modifiedAt: Date?
    /// Заметка надиктована (ADR-117). nil — обычная закладка; в файле поля нет.
    public var voice: VoiceNote?

    public init(
        id: UUID = UUID(),
        spineIndex: Int,
        characterOffset: Int,
        elementID: String? = nil,
        preview: String,
        note: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.spineIndex = spineIndex
        self.characterOffset = characterOffset
        self.elementID = elementID
        self.preview = preview
        self.note = note
        self.createdAt = createdAt
    }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spineIndex, characterOffset: characterOffset, elementID: elementID)
    }

    public var updatedAt: Date { modifiedAt ?? createdAt }

    /// Закладка аудиокниги: место — время, а не знак текста.
    public var isAudio: Bool { elementID == ReadingLocator.audioMarker }

    /// Та же закладка на другом месте (новая нарезка, новая версия книги, присланная
    /// копия): заметка, голос и даты — как были. `id: nil` — та же; `voiceRecordings:
    /// false` — без ссылок на записи (их файлы лежат у другой книги или устройства).
    public func relocated(id: UUID? = nil, spineIndex: Int, characterOffset: Int, elementID: String?,
                          voiceRecordings: Bool = true) -> Bookmark {
        var copy = Bookmark(id: id ?? self.id, spineIndex: spineIndex, characterOffset: characterOffset, elementID: elementID,
                            preview: preview, note: note, createdAt: createdAt)
        copy.modifiedAt = modifiedAt
        copy.voice = voice
        if !voiceRecordings { copy.voice?.recordings = nil }
        return copy
    }
}

/// Что стало с текстом цитаты в новой версии книги (ADR-111).
public enum HighlightVersionNote: String, Codable, Sendable, Hashable {
    /// Абзац есть, но слова под цитатой переписаны.
    case changed
    /// Абзац или глава удалены.
    case removed
}

/// Цитата — выделенный кусок текста. Текст хранится копией: цитата должна
/// пережить и смену парсера, и удаление книги из библиотеки (ARCHITECTURE §6).
public struct Highlight: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let spineIndex: Int
    /// Смещения в тексте главы без мягких переносов — те же единицы, что у локатора.
    public let startOffset: Int
    public let endOffset: Int
    public let text: String
    public var color: HighlightColor
    public var note: String?
    /// Теги (ADR-072): как их написал читатель, но без «#», без пробелов по краям и без
    /// повторов без учёта регистра; по порядку ключей (`HighlightTags.key`). Меняются
    /// через `setTags`, чтобы проставились даты для слияния.
    public private(set) var tags: [String]
    /// Ключ тега → когда его добавили или сняли. Снятые теги остаются здесь как метки:
    /// по ним синхронизация понимает, что тег убрали, а не «ещё не видели» (ADR-072).
    public private(set) var tagDates: [String: Date]
    public let createdAt: Date
    /// Когда меняли цвет, заметку или теги, — для синхронизации.
    public var modifiedAt: Date?
    /// Книгу обновили, а текста цитаты в новой версии нет (ADR-111): цитата стоит на
    /// месте, где он был, и хранит прежний текст. nil — текст на месте.
    public var versionNote: HighlightVersionNote?

    public init(
        id: UUID = UUID(),
        spineIndex: Int,
        startOffset: Int,
        endOffset: Int,
        text: String,
        color: HighlightColor = .yellow,
        note: String? = nil,
        tags: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.spineIndex = spineIndex
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = text
        self.color = color
        self.note = note
        self.tags = HighlightTags.normalized(tags)
        self.tagDates = [:]
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, spineIndex, startOffset, endOffset, text, color, note, tags, tagDates, createdAt, modifiedAt, versionNote
    }

    // Старые файлы без тегов читаются с пустым списком; пустые теги не пишутся —
    // файл цитаты без тегов выглядит как раньше, и старые версии его читают.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        spineIndex = try c.decode(Int.self, forKey: .spineIndex)
        startOffset = try c.decode(Int.self, forKey: .startOffset)
        endOffset = try c.decode(Int.self, forKey: .endOffset)
        text = try c.decode(String.self, forKey: .text)
        color = try c.decode(HighlightColor.self, forKey: .color)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        tags = HighlightTags.normalized(try c.decodeIfPresent([String].self, forKey: .tags) ?? [])
        tagDates = try c.decodeIfPresent([String: Date].self, forKey: .tagDates) ?? [:]
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt)
        versionNote = try? c.decodeIfPresent(HighlightVersionNote.self, forKey: .versionNote)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(spineIndex, forKey: .spineIndex)
        try c.encode(startOffset, forKey: .startOffset)
        try c.encode(endOffset, forKey: .endOffset)
        try c.encode(text, forKey: .text)
        try c.encode(color, forKey: .color)
        try c.encodeIfPresent(note, forKey: .note)
        if !tags.isEmpty { try c.encode(tags, forKey: .tags) }
        if !tagDates.isEmpty { try c.encode(tagDates, forKey: .tagDates) }
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(modifiedAt, forKey: .modifiedAt)
        try c.encodeIfPresent(versionNote, forKey: .versionNote)
    }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spineIndex, characterOffset: startOffset)
    }

    public var updatedAt: Date { modifiedAt ?? createdAt }

    public func overlaps(spineIndex: Int, start: Int, end: Int) -> Bool {
        self.spineIndex == spineIndex && startOffset < end && start < endOffset
    }

    /// Ключи тегов — для сравнения и отбора.
    public var tagKeys: Set<String> { Set(tags.map(HighlightTags.key)) }

    public func hasTag(_ tag: String) -> Bool { tagKeys.contains(HighlightTags.key(tag)) }

    /// Новый набор тегов. Добавленные, снятые и переписанные иначе получают дату
    /// правки — по ней теги сливаются с другими устройствами; цитата считается
    /// изменённой. Тот же набор — ничего не меняется.
    public mutating func setTags(_ newTags: [String], at date: Date = Date()) {
        let normalized = HighlightTags.normalized(newTags)
        guard normalized != tags else { return }
        let old = Dictionary(tags.map { (HighlightTags.key($0), $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(normalized.map { (HighlightTags.key($0), $0) }, uniquingKeysWith: { first, _ in first })
        for key in Set(old.keys).union(new.keys) where old[key] != new[key] { tagDates[key] = date }
        tags = normalized
        modifiedAt = date
    }

    public mutating func addTag(_ tag: String, at date: Date = Date()) { setTags(tags + [tag], at: date) }

    public mutating func removeTag(_ tag: String, at date: Date = Date()) {
        let key = HighlightTags.key(tag)
        setTags(tags.filter { HighlightTags.key($0) != key }, at: date)
    }

    /// Та же цитата на другом месте (новая версия книги, другая нарезка на главы,
    /// присланная копия): цвет, заметка, теги и даты — как были. `id: nil` — новая
    /// цитата с новым id (перенос чужого слоя в свои).
    public func relocated(id: UUID? = nil, spineIndex: Int, startOffset: Int, endOffset: Int) -> Highlight {
        var copy = Highlight(id: id ?? self.id, spineIndex: spineIndex, startOffset: startOffset, endOffset: endOffset,
                             text: text, color: color, note: note, createdAt: createdAt)
        copy.tags = tags
        copy.tagDates = tagDates
        copy.modifiedAt = modifiedAt
        copy.versionNote = versionNote
        return copy
    }

    /// Теги одной цитаты с двух устройств (ADR-072). Каждый тег сливается сам по себе:
    /// побеждает более поздняя правка этого тега (добавили или сняли); при равных
    /// датах — «есть» сильнее «снят», потом написание побольше. Тег без даты (файл
    /// старой версии) датируется правкой цитаты. Коммутативно и идемпотентно.
    static func mergedTags(_ a: Highlight, _ b: Highlight) -> (tags: [String], dates: [String: Date]) {
        struct State { let date: Date; let present: Bool; let name: String }
        func states(_ h: Highlight) -> [String: State] {
            var result: [String: State] = [:]
            for (key, date) in h.tagDates { result[key] = State(date: date, present: false, name: "") }
            for tag in h.tags {
                let key = HighlightTags.key(tag)
                result[key] = State(date: h.tagDates[key] ?? h.updatedAt, present: true, name: tag)
            }
            return result
        }
        let left = states(a), right = states(b)
        var tags: [String] = []
        var dates: [String: Date] = [:]
        for key in Set(left.keys).union(right.keys) {
            let candidates = [left[key], right[key]].compactMap { $0 }
            let winner = candidates.max { ($0.date, $0.present ? 1 : 0, $0.name) < ($1.date, $1.present ? 1 : 0, $1.name) }!
            dates[key] = winner.date
            if winner.present { tags.append(winner.name) }
        }
        return (HighlightTags.normalized(tags), dates)
    }

    /// Цитата с тегами, слитыми с другой копией той же цитаты.
    func withTags(mergedWith other: Highlight) -> Highlight {
        var copy = self
        (copy.tags, copy.tagDates) = Self.mergedTags(self, other)
        return copy
    }
}

public struct BookAnnotations: Codable, Hashable, Sendable {
    public var bookmarks: [Bookmark] = []
    public var highlights: [Highlight] = []
    /// Словарик: слова, которые смотрели в словаре или переводе.
    public var words: [VocabularyWord] = []
    /// Рукописные заметки Apple Pencil, привязанные к тексту (ADR-054).
    public var inks: [InkNote] = []
    /// Удалённые закладки и цитаты: id → когда удалили. Без этих меток удалённое
    /// на iPhone вернулось бы с Mac при следующей синхронизации.
    public var deleted: [UUID: Date] = [:]

    public init(
        bookmarks: [Bookmark] = [],
        highlights: [Highlight] = [],
        words: [VocabularyWord] = [],
        inks: [InkNote] = [],
        deleted: [UUID: Date] = [:]
    ) {
        self.bookmarks = bookmarks
        self.highlights = highlights
        self.words = words
        self.inks = inks
        self.deleted = deleted
    }

    private enum CodingKeys: String, CodingKey { case bookmarks, highlights, words, inks, deleted }

    // Старые файлы без меток удаления читаются как есть.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookmarks = try c.decodeIfPresent([Bookmark].self, forKey: .bookmarks) ?? []
        highlights = try c.decodeIfPresent([Highlight].self, forKey: .highlights) ?? []
        words = try c.decodeIfPresent([VocabularyWord].self, forKey: .words) ?? []
        inks = try c.decodeIfPresent([InkNote].self, forKey: .inks) ?? []
        deleted = try c.decodeIfPresent([UUID: Date].self, forKey: .deleted) ?? [:]
    }

    public var isEmpty: Bool {
        bookmarks.isEmpty && highlights.isEmpty && words.isEmpty && inks.isEmpty && deleted.isEmpty
    }

    public mutating func removeBookmarks(_ ids: Set<UUID>, at date: Date = Date()) {
        bookmarks.removeAll { ids.contains($0.id) }
        for id in ids { deleted[id] = date }
    }

    public mutating func removeHighlights(_ ids: Set<UUID>, at date: Date = Date()) {
        highlights.removeAll { ids.contains($0.id) }
        for id in ids { deleted[id] = date }
    }

    /// Слияние двух копий: объединение по id, при совпадении — свежая правка;
    /// удалённое позже последней правки не воскресает. Коммутативно и
    /// идемпотентно — порядок, в котором сходятся устройства, не важен.
    public static func merged(_ a: BookAnnotations, _ b: BookAnnotations) -> BookAnnotations {
        var deleted = a.deleted
        for (id, date) in b.deleted { deleted[id] = max(date, deleted[id] ?? date) }
        func pick<T: Identifiable>(_ left: [T], _ right: [T], updated: (T) -> Date, tie: (T, T) -> Bool) -> [T] where T.ID == UUID {
            var byID: [UUID: T] = [:]
            for item in left + right {
                if let current = byID[item.id] {
                    let (x, y) = (updated(current), updated(item))
                    if y > x || (y == x && tie(item, current)) { byID[item.id] = item }
                } else {
                    byID[item.id] = item
                }
            }
            return byID.values.filter { item in deleted[item.id].map { $0 < updated(item) } ?? true }
        }
        // При равной дате правки — по заметке, как раньше, потом где есть голос (ADR-117):
        // старая версия, переписав файл, теряет поле голоса, но не дату, — и копия с
        // голосом не должна проигрывать ей в зависимости от порядка слияния.
        let bookmarks = pick(a.bookmarks, b.bookmarks, updated: \.updatedAt) {
            ($0.note ?? "", Self.voiceRank($0.voice)) > ($1.note ?? "", Self.voiceRank($1.voice))
        }
        .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        // Цвет и заметка — у свежей правки цитаты, а теги сливаются по одному (ADR-072):
        // тег, добавленный на iPhone, не теряется из-за правки цвета на Mac.
        let copies = Dictionary(grouping: a.highlights + b.highlights, by: \.id)
        let highlights = pick(a.highlights, b.highlights, updated: \.updatedAt) {
            ($0.color.rawValue, $0.note ?? "") > ($1.color.rawValue, $1.note ?? "")
        }
        .map { winner in (copies[winner.id] ?? []).reduce(winner) { $0.withTags(mergedWith: $1) } }
        .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        // Слова: перевод и контекст — у свежей правки (при равной дате — где позже
        // повторяли, потом где есть перевод), а расписание повторений сливается по
        // журналам обеих копий (ADR-074): правка перевода на Mac не стирает
        // повторение на iPhone.
        let wordCopies = Dictionary(grouping: a.words + b.words, by: \.id)
        let words = pick(a.words, b.words, updated: \.updatedAt) {
            ($0.card.lastReviewedAt ?? .distantPast, $0.translation ?? "") > ($1.card.lastReviewedAt ?? .distantPast, $1.translation ?? "")
        }
        .map { winner in
            var word = winner
            word.card = (wordCopies[winner.id] ?? []).map(\.card).reduce(winner.card) { ReviewCard.merged($0, $1) }
            return word
        }
        .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        // Рисунки: при равной дате правки — больший (в нём больше штрихов), потом по байтам.
        let inks = pick(a.inks, b.inks, updated: \.updatedAt) {
            ($0.drawing.count, $0.drawing.base64EncodedString()) > ($1.drawing.count, $1.drawing.base64EncodedString())
        }
        .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        return BookAnnotations(bookmarks: bookmarks, highlights: highlights, words: words, inks: inks, deleted: deleted)
    }

    /// Сколько голоса у закладки — для выбора при равных датах: нет, есть, есть с записью
    /// (больше записей — больше).
    static func voiceRank(_ voice: VoiceNote?) -> Int {
        guard let voice else { return 0 }
        return 1 + (voice.recordings?.count ?? 0)
    }

    /// Порядок чтения: глава, затем место в ней.
    public var sortedBookmarks: [Bookmark] {
        bookmarks.sorted { ($0.spineIndex, $0.characterOffset) < ($1.spineIndex, $1.characterOffset) }
    }

    public var sortedHighlights: [Highlight] {
        highlights.sorted { ($0.spineIndex, $0.startOffset) < ($1.spineIndex, $1.startOffset) }
    }
}

/// Цитаты и закладки в Markdown — чтобы унести их в заметки, не завися от приложения.
public enum AnnotationExporter {
    public static func markdown(
        title: String,
        authors: [String],
        annotations: BookAnnotations,
        chapterTitle: (Int) -> String
    ) -> String {
        var lines: [String] = ["# \(title)"]
        if !authors.isEmpty { lines.append("_\(authors.joined(separator: ", "))_") }

        let highlights = annotations.sortedHighlights
        if !highlights.isEmpty {
            lines.append("")
            lines.append(String(localized: "## Цитаты"))
            var currentChapter: Int?
            for highlight in highlights {
                if highlight.spineIndex != currentChapter {
                    currentChapter = highlight.spineIndex
                    lines.append("")
                    lines.append("### \(chapterTitle(highlight.spineIndex))")
                }
                lines.append("")
                let quoted = highlight.text
                    .replacingOccurrences(of: "\u{2028}", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "> \($0)" }
                lines.append(contentsOf: quoted)
                if let note = highlight.note, !note.trimmed.isEmpty {
                    lines.append("")
                    lines.append(String(localized: "Заметка: \(note.trimmed)"))
                }
                if !highlight.tags.isEmpty {
                    lines.append("")
                    lines.append(String(localized: "Теги: \(highlight.tags.map { "#" + $0 }.joined(separator: " "))"))
                }
            }
        }

        let bookmarks = annotations.sortedBookmarks
        if !bookmarks.isEmpty {
            lines.append("")
            lines.append(String(localized: "## Закладки"))
            lines.append("")
            for bookmark in bookmarks {
                var line = "- **\(chapterTitle(bookmark.spineIndex))** — \(bookmark.preview)"
                if let note = bookmark.note, !note.trimmed.isEmpty { line += " _(\(note.trimmed))_" }
                // Заметка надиктована (ADR-117) — пометкой: в Markdown звука нет.
                if bookmark.voice != nil { line += " " + String(localized: "· голосом") }
                lines.append(line)
            }
        }

        // Рисунок в Markdown не перенести — остаётся место и текст, к которому он привязан.
        let inks = annotations.sortedInks
        if !inks.isEmpty {
            lines.append("")
            lines.append(String(localized: "## Рукописные заметки"))
            lines.append("")
            for ink in inks {
                lines.append("- **\(chapterTitle(ink.spineIndex))** — «\(ink.text)»")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
