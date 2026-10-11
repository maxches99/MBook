import Foundation
import MBookDomain

// Пометки друзей на полях без спойлеров (ADR-098): модель, слияние файлов участников,
// сопоставление книги между участниками и гейт «видно только дочитанное». Всё здесь —
// чистые функции и данные; папка клуба и поиск мест в тексте — в MBookReader.

extension Notification.Name {
    /// Пометки друзей у книги изменились (проход клуба, импорт файла, скрыли слой):
    /// userInfo["bookID"] — UUID.
    public static let bookClubChanged = Notification.Name("MBookBookClubChanged")
}

/// Место в тексте этой копии книги: глава и смещение в её тексте без мягких
/// переносов — те же единицы, что у цитат и места чтения (ADR-014).
public struct ReadPoint: Codable, Hashable, Comparable, Sendable {
    public var spineIndex: Int
    public var offset: Int

    public init(spineIndex: Int, offset: Int) {
        self.spineIndex = spineIndex
        self.offset = offset
    }

    public static func < (lhs: ReadPoint, rhs: ReadPoint) -> Bool {
        (lhs.spineIndex, lhs.offset) < (rhs.spineIndex, rhs.offset)
    }
}

/// Якорь пометки: место в копии автора и кусок текста с окружением — по ним пометка
/// переезжает в другое издание, как присланные заметки ADR-063.
public struct MarginAnchor: Codable, Hashable, Sendable {
    public var spineIndex: Int
    public var startOffset: Int
    public var endOffset: Int
    /// Сам текст под пометкой: цитата, первые слова страницы у заметки-закладки.
    public var text: String
    /// По 48 знаков до и после — выбрать нужное среди одинаковых мест.
    public var before: String
    public var after: String

    public init(spineIndex: Int, startOffset: Int, endOffset: Int, text: String, before: String = "", after: String = "") {
        self.spineIndex = spineIndex
        self.startOffset = startOffset
        self.endOffset = max(endOffset, startOffset)
        self.text = text
        self.before = before
        self.after = after
    }

    /// Окружение — длина, которую берёт экспорт `.mbookshare` (ADR-063).
    public static let contextLength = 48

    /// Якорь для куска главы: текст и окружение берутся из текста главы.
    public static func make(in chapter: NSString, spineIndex: Int, start: Int, end: Int, text: String? = nil) -> MarginAnchor {
        let from = min(max(start, 0), chapter.length)
        let to = min(max(end, from), chapter.length)
        let beforeRange = chapter.rangeOfComposedCharacterSequences(
            for: NSRange(location: max(from - contextLength, 0), length: from - max(from - contextLength, 0)))
        let afterRange = chapter.rangeOfComposedCharacterSequences(
            for: NSRange(location: to, length: min(contextLength, chapter.length - to)))
        return MarginAnchor(
            spineIndex: spineIndex, startOffset: from, endOffset: to,
            text: text ?? chapter.substring(with: NSRange(location: from, length: to - from)),
            before: chapter.substring(with: beforeRange), after: chapter.substring(with: afterRange))
    }
}

/// Пометка участника клуба: цитата с заметкой, заметка на полях или реакция.
/// Ответ — та же пометка с `replyTo`: ветка всегда одного уровня, ответ на ответ
/// отвечает корню. Якорь ответа — копия якоря корня: ответ виден ровно там же,
/// где корень, и гейт спойлеров для него тот же.
public struct MarginNote: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case quote
        case note
        case reaction
    }

    /// Откуда пометка у автора: его цитата и заметка-закладка пересобираются из книги
    /// при каждом проходе, а заметка клуба (ответ, реакция) живёт сама по себе.
    public enum Origin: String, Codable, Sendable {
        case highlight
        case bookmark
        case club
    }

    public let id: UUID
    public var kind: Kind
    public var origin: Origin
    public var anchor: MarginAnchor
    /// Текст заметки; у цитаты без заметки — nil.
    public var text: String?
    /// Эмодзи реакции.
    public var reaction: String?
    public var color: HighlightColor?
    public var replyTo: UUID?
    public let createdAt: Date
    public var modifiedAt: Date
    /// Метка удаления: удалённый ответ не воскресает из копии другого устройства.
    public var deleted: Bool

    public init(
        id: UUID = UUID(), kind: Kind, origin: Origin = .club, anchor: MarginAnchor, text: String? = nil, reaction: String? = nil,
        color: HighlightColor? = nil, replyTo: UUID? = nil, createdAt: Date = Date(), modifiedAt: Date? = nil, deleted: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.origin = origin
        self.anchor = anchor
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = trimmed?.isEmpty == false ? trimmed : nil
        self.reaction = reaction
        self.color = color
        self.replyTo = replyTo
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt ?? createdAt
        self.deleted = deleted
    }

    /// Цитата читателя — пометкой клуба: id тот же, что у цитаты, чтобы копии
    /// разных устройств сливались, а ответы друзей находили свой корень.
    public init(highlight: Highlight, anchor: MarginAnchor) {
        self.init(id: highlight.id, kind: .quote, origin: .highlight, anchor: anchor, text: highlight.note, color: highlight.color,
                  createdAt: highlight.createdAt, modifiedAt: highlight.modifiedAt ?? highlight.createdAt)
    }

    /// Закладка с заметкой — заметкой на полях у начала страницы.
    public init(bookmark: Bookmark, anchor: MarginAnchor) {
        self.init(id: bookmark.id, kind: .note, origin: .bookmark, anchor: anchor, text: bookmark.note,
                  createdAt: bookmark.createdAt, modifiedAt: bookmark.modifiedAt ?? bookmark.createdAt)
    }

    /// Корень ветки: у ответа — то, на что он отвечает.
    public var threadID: UUID { replyTo ?? id }
}

/// Участник клуба: человек, а не устройство. Тот же `member.json`, что у общей
/// полки ADR-081 (поля совпадают), — клуб можно завести в той же папке.
public struct ClubMember: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    /// Номер цвета из палитры интерфейса (`paletteSize`).
    public var color: Int
    public var updatedAt: Date

    public static let paletteSize = 8

    public init(id: String = UUID().uuidString, name: String, color: Int? = nil, updatedAt: Date = Date()) {
        self.id = id
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed.isEmpty ? String(localized: "Без имени") : trimmed
        self.color = color ?? Self.defaultColor(for: id)
        self.updatedAt = updatedAt
    }

    /// Цвет по умолчанию — от id, как у участника полки: не скачет между запусками.
    public static func defaultColor(for id: String) -> Int {
        let sum = id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return sum % paletteSize
    }

    /// «Маша» → «М», «Анна Петрова» → «АП».
    public static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "-" }).prefix(2)
        let letters = words.compactMap(\.first).map { String($0).uppercased() }
        return letters.isEmpty ? "?" : letters.joined()
    }

    public var initials: String { Self.initials(name) }
}

/// Какая это книга у автора файла: по этому сопоставляется книга между участниками.
public struct ClubBookInfo: Codable, Hashable, Sendable {
    /// SHA-256 файла книги.
    public var hash: String
    public var title: String
    public var authors: [String]
    public var isbn: String?
    /// Версия нарезки на главы (ADR-061): та же у того же файла — смещения верны как есть.
    public var spineVersion: Int?
    /// Длины глав в знаках текста — прикинуть место по доле книги.
    public var chapterSizes: [Int]

    public init(hash: String, title: String, authors: [String], isbn: String? = nil, spineVersion: Int? = nil, chapterSizes: [Int] = []) {
        self.hash = hash
        self.title = title
        self.authors = authors
        self.isbn = isbn
        self.spineVersion = spineVersion
        self.chapterSizes = chapterSizes
    }
}

/// Файл пометок одного устройства участника для одной книги:
/// `members/<участник>/margins/<хеш>/<устройство>.json`. Пишет его только это
/// устройство — одновременных записей одного файла нет.
public struct ClubNotesFile: Codable, Hashable, Sendable {
    public static let formatVersion = 1

    public var format: Int
    public var memberID: String
    public var deviceID: String
    public var book: ClubBookInfo
    public var notes: [MarginNote]
    /// Докуда участник дочитал на этом устройстве — чтобы граница спойлеров у него
    /// самого была общей для его устройств.
    public var furthest: ReadPoint?
    public var updatedAt: Date

    public init(
        format: Int = ClubNotesFile.formatVersion, memberID: String, deviceID: String, book: ClubBookInfo, notes: [MarginNote],
        furthest: ReadPoint? = nil, updatedAt: Date = Date()
    ) {
        self.format = format
        self.memberID = memberID
        self.deviceID = deviceID
        self.book = book
        self.notes = notes
        self.furthest = furthest
        self.updatedAt = updatedAt
    }
}

// MARK: - Слияние

public enum ClubMerge {
    /// Из двух версий одной пометки — свежая правка; при равной дате побеждает удаление.
    public static func newer(_ a: MarginNote, _ b: MarginNote) -> MarginNote {
        if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt ? a : b }
        return b.deleted ? b : a
    }

    /// Списки пометок одного человека — объединение по id, метки удаления остаются.
    public static func merged(_ lists: [[MarginNote]]) -> [MarginNote] {
        var byID: [UUID: MarginNote] = [:]
        for list in lists {
            for note in list { byID[note.id] = byID[note.id].map { newer($0, note) } ?? note }
        }
        return sorted(Array(byID.values))
    }

    /// Пометки участника по копиям его устройств — живые, без меток удаления.
    /// Цитаты и заметки-закладки пересобираются из книги при каждой записи: если
    /// цитаты нет в самой свежей копии, а та записана позже последней правки
    /// цитаты, — цитату удалили (у другого устройства просто старая копия).
    public static func memberNotes(_ files: [ClubNotesFile]) -> [MarginNote] {
        guard let newest = files.max(by: { $0.updatedAt < $1.updatedAt }) else { return [] }
        let inNewest = Set(newest.notes.map(\.id))
        return merged(files.map(\.notes)).filter { note in
            guard !note.deleted else { return false }
            if note.origin != .club, !inNewest.contains(note.id), newest.updatedAt > note.modifiedAt { return false }
            return true
        }
    }

    public static func sorted(_ notes: [MarginNote]) -> [MarginNote] {
        notes.sorted {
            ($0.anchor.spineIndex, $0.anchor.startOffset, $0.createdAt, $0.id.uuidString)
                < ($1.anchor.spineIndex, $1.anchor.startOffset, $1.createdAt, $1.id.uuidString)
        }
    }
}

// MARK: - Та же ли книга

/// Сопоставление книги между участниками: у каждого свой файл — тот же байт в байт,
/// другое издание того же произведения или вовсе книга с другим названием.
public enum ClubBookMatch {
    public enum Kind: Int, Codable, Comparable, Sendable {
        /// Совпал текст пометок, а название и автор — нет (перевод названия, опечатки в FB2).
        case sameText
        /// Название и автор (или ISBN), как в «Дубликатах».
        case sameWork
        /// Тот же файл — хеш.
        case sameFile

        public static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// По сведениям файла, без текста: тот же хеш или та же книга по названию и автору.
    public static func kind(mine: ClubBookInfo, theirs: ClubBookInfo) -> Kind? {
        if mine.hash == theirs.hash { return .sameFile }
        let a = BookMatching.Key(title: mine.title, authors: mine.authors, isbn: mine.isbn)
        let b = BookMatching.Key(title: theirs.title, authors: theirs.authors, isbn: theirs.isbn)
        return BookMatching.matches(a, b) ? .sameWork : nil
    }

    /// Стоит ли сверять текст: общая фамилия автора или то же название — иначе
    /// каждую книгу клуба пришлось бы искать в тексте каждой открытой.
    public static func worthTextCheck(mine: ClubBookInfo, theirs: ClubBookInfo) -> Bool {
        let a = BookMatching.Key(title: mine.title, authors: mine.authors)
        let b = BookMatching.Key(title: theirs.title, authors: theirs.authors)
        let sameTitle = !a.shortTitle.isEmpty && (a.shortTitle == b.shortTitle || a.title == b.title)
        let sharedAuthor = !a.surnames.isDisjoint(with: b.nameWords) || !b.surnames.isDisjoint(with: a.nameWords)
        return sameTitle || sharedAuthor
    }

    /// Сколько кусков текста пометок проверять и какой длины.
    static let probeLimit = 20
    static let probeLength = 80
    static let minimumProbe = 12

    /// Та же книга по тексту: не меньше 60 % кусков (и хотя бы два, если их больше
    /// одного) находятся в тексте этой копии — без регистра и диакритики.
    public static func textMatches(_ notes: [MarginNote], in texts: [String]) -> Bool {
        let probes = notes.lazy
            .map { $0.anchor.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= minimumProbe }
            .map { String($0.prefix(probeLength)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let unique = Array(Set(probes)).sorted().prefix(probeLimit)
        guard !unique.isEmpty else { return false }
        let found = unique.filter { probe in
            texts.contains { ($0 as NSString).range(of: probe, options: [.caseInsensitive, .diacriticInsensitive]).location != NSNotFound }
        }.count
        if unique.count == 1 { return found == 1 && unique[0].count >= 30 }
        return found >= 2 && found * 5 >= unique.count * 3
    }
}

// MARK: - Гейт спойлеров

/// «Видно только дочитанное»: пометка друга показывается, если её место не дальше
/// самого дальнего места, до которого читатель дочитал сам, — не текущего: отлистал
/// назад — увиденное не прячется. Граница двигается только сплошным чтением.
public enum SpoilerGate {
    /// Сколько знаков от прочитанного до начала экрана ещё считается сплошным чтением:
    /// листание вперёд с небольшим перескоком (пара страниц) — да, переход по
    /// оглавлению в конец книги и листание там — нет.
    public static let continuity = 3000

    /// Сквозное смещение от начала книги по длинам глав.
    public static func global(_ point: ReadPoint, sizes: [Int]) -> Int {
        let before = sizes.prefix(max(point.spineIndex, 0)).reduce(0) { $0 + max($1, 0) }
        return before + max(point.offset, 0)
    }

    /// Граница после того, как экран [start, end) показан. Нет границы — первая
    /// встреча с книгой: границей становится конец экрана.
    public static func advanced(_ furthest: ReadPoint?, start: ReadPoint, end: ReadPoint, sizes: [Int]) -> ReadPoint {
        guard let furthest else { return end }
        guard end > furthest else { return furthest }
        guard global(start, sizes: sizes) - global(furthest, sizes: sizes) <= continuity else { return furthest }
        return end
    }

    public static func isRevealed(_ point: ReadPoint, furthest: ReadPoint?) -> Bool {
        guard let furthest else { return false }
        return point <= furthest
    }

    /// Видимые пометки и сколько их впереди — без содержания.
    public static func split(_ notes: [FriendNote], furthest: ReadPoint?) -> (visible: [FriendNote], ahead: Int) {
        var visible: [FriendNote] = []
        var ahead = 0
        for note in notes {
            if isRevealed(note.point, furthest: furthest) { visible.append(note) } else { ahead += 1 }
        }
        return (visible, ahead)
    }

    /// Место по доле книги — для границы с другого своего устройства в другой нарезке.
    public static func point(atProgression value: Double, sizes: [Int]) -> ReadPoint {
        let total = sizes.reduce(0) { $0 + max($1, 0) }
        guard total > 0 else { return ReadPoint(spineIndex: 0, offset: 0) }
        var goal = Int(Double(total) * min(max(value, 0), 1))
        for (index, size) in sizes.enumerated() {
            if goal <= size || index == sizes.count - 1 { return ReadPoint(spineIndex: index, offset: min(goal, max(size, 0))) }
            goal -= max(size, 0)
        }
        return ReadPoint(spineIndex: max(sizes.count - 1, 0), offset: 0)
    }

    public static func progression(_ point: ReadPoint, sizes: [Int]) -> Double {
        let total = sizes.reduce(0) { $0 + max($1, 0) }
        guard total > 0 else { return 0 }
        return min(Double(global(point, sizes: sizes)) / Double(total), 1)
    }
}

// MARK: - Слои друзей у книги

/// Пометка друга, уже привязанная к тексту этой копии книги.
public struct FriendNote: Codable, Hashable, Identifiable, Sendable {
    public var note: MarginNote
    public var spineIndex: Int
    public var startOffset: Int
    public var endOffset: Int
    /// false — текст не нашёлся, место прикинуто по доле книги (только у заметки
    /// без текста; цитата без места в слой не попадает).
    public var exact: Bool

    public init(note: MarginNote, spineIndex: Int, startOffset: Int, endOffset: Int, exact: Bool = true) {
        self.note = note
        self.spineIndex = spineIndex
        self.startOffset = startOffset
        self.endOffset = max(endOffset, startOffset)
        self.exact = exact
    }

    public var id: UUID { note.id }
    public var point: ReadPoint { ReadPoint(spineIndex: spineIndex, offset: startOffset) }
}

/// Слой одного друга у книги: из папки клуба или из присланного `.mbookshare`.
public struct FriendLayer: Codable, Hashable, Identifiable, Sendable {
    public enum Source: String, Codable, Sendable {
        case club
        case file
    }

    /// Постоянный: «club:<участник>» или «file:<отправитель>» — новый проход и новая
    /// присылка того же человека заменяют слой, решение «скрыть» остаётся.
    public let id: String
    public var source: Source
    public var memberID: String
    public var name: String
    public var color: Int
    public var isHidden: Bool
    public var notes: [FriendNote]
    /// Сколько пометок не нашли места в тексте этой копии.
    public var lost: Int
    /// Как сопоставилась книга (у слоя из файла — nil).
    public var match: ClubBookMatch.Kind?
    public var updatedAt: Date

    public init(
        id: String, source: Source, memberID: String, name: String, color: Int, isHidden: Bool = false, notes: [FriendNote] = [],
        lost: Int = 0, match: ClubBookMatch.Kind? = nil, updatedAt: Date = Date()
    ) {
        self.id = id
        self.source = source
        self.memberID = memberID
        self.name = name
        self.color = color
        self.isHidden = isHidden
        self.notes = notes
        self.lost = lost
        self.match = match
        self.updatedAt = updatedAt
    }

    public static func clubID(_ memberID: String) -> String { "club:\(memberID)" }
    public static func fileID(_ senderID: String) -> String { "file:\(senderID)" }

    public var initials: String { ClubMember.initials(name) }
}

/// Всё про клуб у одной книги: `Books/<id>/club.json`. Граница спойлеров, свои
/// ответы и реакции (с метками удаления — они ходят между своими устройствами через
/// папку клуба) и слои друзей в смещениях этой копии.
public struct BookClubState: Codable, Hashable, Sendable {
    public var furthest: ReadPoint?
    public var mine: [MarginNote]
    public var layers: [FriendLayer]

    public init(furthest: ReadPoint? = nil, mine: [MarginNote] = [], layers: [FriendLayer] = []) {
        self.furthest = furthest
        self.mine = mine
        self.layers = layers
    }

    public var isEmpty: Bool { furthest == nil && mine.isEmpty && layers.isEmpty }
    public var liveMine: [MarginNote] { mine.filter { !$0.deleted } }

    /// Новый слой заменяет прежний с тем же id; «скрыто» остаётся решением читателя.
    public mutating func upsert(_ layer: FriendLayer) {
        var layer = layer
        if let index = layers.firstIndex(where: { $0.id == layer.id }) {
            layer.isHidden = layers[index].isHidden
            layers[index] = layer
        } else {
            layers.append(layer)
        }
    }

    /// Граница только растёт.
    public mutating func reveal(upTo point: ReadPoint) {
        if furthest.map({ point > $0 }) ?? true { furthest = point }
    }
}

extension LibraryStore {
    private func clubURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("club.json")
    }

    /// Пометки друзей и свои ответы у книги (ADR-098).
    public func clubState(for bookID: UUID) -> BookClubState {
        guard let data = try? Data(contentsOf: clubURL(bookID)) else { return BookClubState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return (try? decoder.decode(BookClubState.self, from: data)) ?? BookClubState()
    }

    /// Даты — в миллисекундах: «удалил» и «ответил» в одну секунду должны сравниваться честно.
    public func saveClubState(_ state: BookClubState, for bookID: UUID, notify: Bool = true) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        if state.isEmpty {
            try? FileManager.default.removeItem(at: clubURL(bookID))
        } else {
            try encoder.encode(state).write(to: clubURL(bookID), options: .atomic)
        }
        if notify { notifyClubChanged(bookID) }
    }

    /// Правка состояния клуба книги одним шагом внутри хранилища — без гонки между
    /// проходом клуба и ответом из читалки.
    @discardableResult
    public func updateClubState(for bookID: UUID, notify: Bool = true, _ change: @Sendable (inout BookClubState) -> Void) throws -> BookClubState {
        var state = clubState(for: bookID)
        let before = state
        change(&state)
        if state != before { try saveClubState(state, for: bookID, notify: notify) }
        return state
    }

    nonisolated func notifyClubChanged(_ bookID: UUID) {
        Task { @MainActor in
            NotificationCenter.default.post(name: .bookClubChanged, object: nil, userInfo: ["bookID": bookID])
        }
    }
}
