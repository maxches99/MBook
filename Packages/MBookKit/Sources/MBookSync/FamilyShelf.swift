import Foundation
import MBookDomain
import MBookLibrary

/// Участник общей полки (ADR-081): человек, а не устройство. У одного человека
/// с iPhone и Mac — один участник; его устройства пишут копии внутри
/// `members/<id>/`, как устройства в ADR-027. Лежит в `members/<id>/member.json`.
public struct FamilyMember: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    /// Номер цвета кружка из палитры интерфейса (`FamilyMember.paletteSize`).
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

    /// Цвет по умолчанию — от id: у разных людей обычно разный, и не скачет между запусками.
    public static func defaultColor(for id: String) -> Int {
        let sum = id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return sum % paletteSize
    }

    /// «Анна Петрова» → «АП», «мама» → «М».
    public var initials: String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "-" }).prefix(2)
        let letters = words.compactMap(\.first).map { String($0).uppercased() }
        return letters.isEmpty ? "?" : letters.joined()
    }
}

/// Книга, положенная участником на общую полку. Сам файл — `books/<хеш>.<расширение>`,
/// а сведения о нём — в `members/<id>/shelf.json` того, кто положил: так в общий
/// файл никто не пишет, а чужие файлы никто не переписывает.
public struct FamilyShelfBook: Codable, Hashable, Sendable {
    public var hash: String
    public var title: String
    public var authors: [String]
    /// Имя файла в `books/`.
    public var fileName: String
    public var fileSize: Int
    public var addedAt: Date

    public init(hash: String, title: String, authors: [String], fileName: String, fileSize: Int, addedAt: Date = Date()) {
        self.hash = hash
        self.title = title
        self.authors = authors
        self.fileName = fileName
        self.fileSize = fileSize
        self.addedAt = addedAt
    }
}

/// Что участник положил на полку и что с неё убрал: `members/<id>/shelf.json`.
/// Метки удаления — по хешу и времени: убранная книга не воскресает из копии
/// того, кто давно не включал приложение, а положенная заново позже метки — возвращается.
public struct FamilyMemberShelf: Codable, Hashable, Sendable {
    public var added: [FamilyShelfBook]
    public var removed: [String: Date]

    public init(added: [FamilyShelfBook] = [], removed: [String: Date] = [:]) {
        self.added = added
        self.removed = removed
    }
}

/// Книга общей полки после слияния всех участников.
public struct FamilyShelfEntry: Hashable, Identifiable, Sendable {
    public var book: FamilyShelfBook
    /// Кто положил первым (из живых добавлений).
    public var addedBy: String
    public var id: String { book.hash }

    public init(book: FamilyShelfBook, addedBy: String) {
        self.book = book
        self.addedBy = addedBy
    }
}

/// Кто читает книгу и где он: самое свежее место среди устройств участника.
public struct FamilyReader: Hashable, Sendable {
    public var memberID: String
    public var progression: Double
    public var updatedAt: Date

    public init(memberID: String, progression: Double, updatedAt: Date) {
        self.memberID = memberID
        self.progression = progression
        self.updatedAt = updatedAt
    }

    public var isFinished: Bool { progression >= Shelf.finishedThreshold }
    /// Процент для кружка: «0%» у только что открытой книги — тоже правда.
    public var percent: Int { Int((min(max(progression, 0), 1) * 100).rounded()) }
}

/// Что из своего уходит в общую папку. Место чтения — по умолчанию да (ради «кто
/// на каком проценте»), цитаты — по умолчанию нет; чужие цитаты по умолчанию не показываются.
public struct FamilyPrivacy: Codable, Hashable, Sendable {
    public var shareProgress: Bool
    public var shareQuotes: Bool
    public var showFamilyQuotes: Bool

    public init(shareProgress: Bool = true, shareQuotes: Bool = false, showFamilyQuotes: Bool = false) {
        self.shareProgress = shareProgress
        self.shareQuotes = shareQuotes
        self.showFamilyQuotes = showFamilyQuotes
    }
}

/// Слияние общей полки: чистые функции, проверяются тестами без папки.
public enum FamilyShelfMerge {
    /// Книги всех участников: книга жива, пока её последнее добавление позже
    /// последней метки удаления (чьей угодно). Положивший — самый ранний из живых.
    public static func entries(_ shelves: [String: FamilyMemberShelf]) -> [FamilyShelfEntry] {
        let removed = removals(shelves)
        var additions: [String: [(member: String, book: FamilyShelfBook)]] = [:]
        for (member, shelf) in shelves {
            for book in shelf.added { additions[book.hash, default: []].append((member, book)) }
        }
        var result: [FamilyShelfEntry] = []
        for (hash, list) in additions {
            let alive = list.filter { item in removed[hash].map { $0 < item.book.addedAt } ?? true }
            guard let first = alive.min(by: { ($0.book.addedAt, $0.member) < ($1.book.addedAt, $1.member) }) else { continue }
            result.append(FamilyShelfEntry(book: first.book, addedBy: first.member))
        }
        return result.sorted { ($0.book.addedAt, $0.book.hash) > ($1.book.addedAt, $1.book.hash) }
    }

    /// Последние метки удаления по каждой книге.
    public static func removals(_ shelves: [String: FamilyMemberShelf]) -> [String: Date] {
        var removed: [String: Date] = [:]
        for shelf in shelves.values {
            for (hash, date) in shelf.removed { removed[hash] = max(date, removed[hash] ?? date) }
        }
        return removed
    }

    /// «Новое на общей полке»: положили другие и позже, чем вы в последний раз
    /// смотрели полку. Ни разу не смотрели — новым считается всё чужое.
    public static func newEntries(_ entries: [FamilyShelfEntry], me: String, seenAt: Date?) -> [FamilyShelfEntry] {
        entries.filter { $0.addedBy != me && $0.book.addedAt > (seenAt ?? .distantPast) }
    }

    /// Убрать книгу может кто угодно, но не положивший — только «для всех» с подтверждением.
    public static func needsConfirmation(_ entry: FamilyShelfEntry, me: String) -> Bool {
        entry.addedBy != me
    }

    /// Самое свежее место участника по копиям его устройств. Копии в другой
    /// нарезке на главы на процент не влияют — доля книги от нарезки не зависит.
    public static func reader(_ memberID: String, states: [BookSyncState]) -> FamilyReader? {
        guard let newest = SyncMerge.newestProgress(states) else { return nil }
        return FamilyReader(memberID: memberID, progression: newest.locator.progression, updatedAt: newest.updatedAt)
    }

    /// Цитаты и закладки участника — слитые копии его устройств. Копии в другой
    /// нарезке на главы не берём: смещения в них указывали бы не туда (ADR-061).
    public static func annotations(_ states: [BookSyncState], spineVersion: Int?) -> BookAnnotations {
        states.filter { $0.spineVersion == spineVersion }.map(\.annotations).reduce(BookAnnotations(), BookAnnotations.merged)
    }

    /// Копия, которая уходит в общую папку: без того, чем делиться не решили.
    /// Оценка и отзыв не уходят никогда — это личное, и пустой отзыв в копии
    /// перебил бы настоящий на другом своём устройстве.
    public static func published(_ state: BookSyncState, privacy: FamilyPrivacy) -> BookSyncState {
        var copy = state
        if !privacy.shareProgress { copy.progress = nil }
        if !privacy.shareQuotes { copy.annotations = BookAnnotations() }
        copy.review = nil
        return copy
    }

    /// Слой чужих цитат участника (ADR-063): id постоянный, от полки и участника, —
    /// новый проход заменяет прежний слой, а «скрыто» читателя остаётся.
    public static func layer(for member: FamilyMember, shelfID: String, annotations: BookAnnotations, at date: Date = Date()) -> NotesLayer {
        let id = stableUUID("family:\(shelfID):\(member.id)")
        var layer = NotesLayer(
            id: id, senderID: id, author: member.name, importedAt: date,
            highlights: annotations.highlights, bookmarks: annotations.bookmarks, inks: annotations.inks
        )
        layer.familyMemberID = member.id
        return layer
    }

    /// UUID из строки: первые 16 байт SHA-256 с метками версии 5.
    static func stableUUID(_ text: String) -> UUID {
        let hash = LibraryStore.contentHash(of: Data(text.utf8))
        var bytes = stride(from: 0, to: 32, by: 2).map { offset -> UInt8 in
            let start = hash.index(hash.startIndex, offsetBy: offset)
            return UInt8(hash[start ..< hash.index(start, offsetBy: 2)], radix: 16) ?? 0
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
