import Foundation
import MBookDomain

/// Что за группа в «Дубликатах и старых версиях» (ADR-077).
public enum DuplicateKind: Sendable, Hashable {
    /// Один и тот же файл (SHA-256) — копии.
    case exact
    /// Та же книга в разных файлах или форматах.
    case sameBook
    /// Та же книга, и одна копия — начало другой: в полной дописаны главы.
    case newerVersion
}

/// Группа похожих книг и что о каждой известно.
public struct DuplicateGroup: Sendable, Identifiable, Hashable {
    public struct Entry: Sendable, Identifiable, Hashable {
        public enum Note: Sendable, Hashable {
            /// Тот же файл, что у другой книги группы.
            case copy
            /// Другой файл той же книги.
            case otherFile
            /// Самая полная версия: на столько глав больше самой короткой.
            case fullest(addedChapters: Int)
            /// Более ранняя версия: на столько глав меньше полной.
            case earlier(missingChapters: Int)
        }

        public var record: BookRecord
        public var note: Note
        /// Глав с текстом; nil — не считали (выгружена в iCloud, комикс, аудиокнига).
        public var chapters: Int?
        /// Сколько места освободит её удаление.
        public var bytes: Int64
        public var highlights = 0
        public var bookmarks = 0
        public var inks = 0
        public var words = 0
        public var id: UUID { record.id }

        public init(record: BookRecord, note: Note, chapters: Int? = nil, bytes: Int64 = 0) {
            self.record = record
            self.note = note
            self.chapters = chapters
            self.bytes = bytes
        }

        /// Есть что терять: цитаты, закладки, рукописные заметки, слова словарика.
        public var hasNotes: Bool { highlights + bookmarks + inks + words > 0 }
    }

    public var kind: DuplicateKind
    public var entries: [Entry]
    /// Какую оставить, если не думать: полную версию, ту, где больше читали и записали.
    public var suggested: UUID
    /// Версии: новая → ближайшая прежняя, из которой она выросла (ADR-048).
    /// «Оставить эту» у новой обновляет прежнюю её файлом, а не сливает по тексту.
    public var versions: [UUID: UUID]

    public var id: String { entries.map(\.record.id.uuidString).sorted().joined(separator: ",") }
    public var ids: [UUID] { entries.map(\.record.id) }

    /// Сколько места освободится, если оставить `keep`.
    public func freedBytes(keeping keep: UUID) -> Int64 {
        entries.filter { $0.id != keep }.reduce(0) { $0 + $1.bytes }
    }
}

/// Поиск дубликатов по всей полке (ADR-077). Кандидаты — по записям (название и
/// автор, ISBN, идентификатор из файла, адрес источника, хеш файла): это быстро и
/// не трогает файлы. Тексты сравниваются только внутри найденных групп и по
/// отпечаткам (`BookFingerprint`), а отпечаток снимается один раз на файл и лежит в
/// кэше: повторный поиск по той же полке книги не открывает.
public struct DuplicateFinder: Sendable {
    private let store: LibraryStore
    private let cache: BookFingerprintCache

    public init(store: LibraryStore, cache: BookFingerprintCache = BookFingerprintCache()) {
        self.store = store
        self.cache = cache
    }

    /// Все группы. `progress` — доля сделанного, 0…1, зовётся вне главного потока.
    public func scan(progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> [DuplicateGroup] {
        let books = await store.books()
        let dismissed = await store.dismissedDuplicates()
        // Идентификатор из файла у книг, добавленных раньше, знает только отпечаток.
        var enriched = books
        for index in enriched.indices where enriched[index].bookIdentifier == nil {
            enriched[index].bookIdentifier = await cache.fingerprint(for: enriched[index].contentHash)?.identifier
        }
        let candidates = Duplicates.candidates(enriched, dismissed: dismissed)
        progress(0.05)

        var prints: [String: BookFingerprint] = [:]
        let pending = Array(Set(candidates.joined().filter(Self.comparable).map(\.contentHash)))
        let byHash = Dictionary(candidates.joined().map { ($0.contentHash, $0) }, uniquingKeysWith: { first, _ in first })
        for (done, hash) in pending.enumerated() {
            if Task.isCancelled { return [] }
            if let cached = await cache.fingerprint(for: hash) {
                prints[hash] = cached
            } else if let record = byHash[hash], let document = try? await store.open(record),
                      let fingerprint = await BookFingerprint.make(document) {
                prints[hash] = fingerprint
                await cache.store(fingerprint, for: hash)
            }
            progress(0.05 + 0.9 * Double(done + 1) / Double(max(pending.count, 1)))
            await Task.yield()
        }
        await cache.save(keeping: Set(books.map(\.contentHash)))

        var groups: [DuplicateGroup] = []
        for books in candidates {
            var group = Self.classify(books, prints: prints)
            for index in group.entries.indices {
                let record = group.entries[index].record
                group.entries[index].bytes = await store.allocatedBytes(of: record)
                let notes = await store.annotations(for: record.id)
                group.entries[index].highlights = notes.highlights.count
                group.entries[index].bookmarks = notes.bookmarks.count
                group.entries[index].inks = notes.inks.count
                group.entries[index].words = notes.words.count
            }
            group.suggested = Self.suggestion(group)
            groups.append(group)
        }
        progress(1)
        return groups
    }

    /// Текст есть и его стоит сравнивать: у комиксов, сканов и аудиокниг
    /// глав-текстов нет, а выгруженную пришлось бы скачивать из iCloud.
    static func comparable(_ book: BookRecord) -> Bool {
        !book.format.isAudio && !book.isComic && !book.isOffloaded && ![.pdf, .djvu].contains(book.format)
    }

    // MARK: - Разбор группы

    /// Что за группа и кто в ней кто — по отпечаткам (хеш файла → отпечаток).
    public static func classify(_ books: [BookRecord], prints: [String: BookFingerprint]) -> DuplicateGroup {
        let hashes = Dictionary(grouping: books, by: \.contentHash)
        func print(_ book: BookRecord) -> BookFingerprint? { comparable(book) ? prints[book.contentHash] : nil }

        // Версии: новая → ближайшая прежняя (меньше всего добавлено).
        var versions: [UUID: (old: UUID, added: Int)] = [:]
        for new in books {
            guard let newPrint = print(new) else { continue }
            for old in books where old.id != new.id && old.contentHash != new.contentHash {
                guard let oldPrint = print(old),
                      case .continuation(let added)? = BookFingerprint.compare(old: oldPrint, new: newPrint) else { continue }
                if let known = versions[new.id], known.added <= added { continue }
                versions[new.id] = (old.id, added)
            }
        }

        let kind: DuplicateKind = !versions.isEmpty ? .newerVersion : hashes.count == 1 ? .exact : .sameBook
        // Полная — та, что сама ничьё не начало и длиннее всех.
        let earlier = Set(versions.values.map(\.old))
        let fullest = kind == .newerVersion
            ? books.filter { !earlier.contains($0.id) && versions[$0.id] != nil }
                .max { (print($0)?.chapters.count ?? 0, print($0)?.words ?? 0) < (print($1)?.chapters.count ?? 0, print($1)?.words ?? 0) }
            : nil
        let fullChapters = fullest.flatMap(print)?.chapters.count ?? 0
        let shortest = books.compactMap { print($0)?.chapters.count }.min() ?? 0

        var entries: [DuplicateGroup.Entry] = []
        for book in books {
            let chapters = print(book)?.chapters.count
            let note: DuplicateGroup.Entry.Note
            if let fullest, book.id == fullest.id {
                note = .fullest(addedChapters: max(fullChapters - shortest, 0))
            } else if fullest != nil, earlier.contains(book.id) || versions[book.id] != nil, let chapters {
                note = .earlier(missingChapters: max(fullChapters - chapters, 0))
            } else if (hashes[book.contentHash]?.count ?? 0) > 1 {
                note = .copy
            } else {
                note = .otherFile
            }
            entries.append(DuplicateGroup.Entry(record: book, note: note, chapters: chapters))
        }
        // Полная — первой, дальше как пришли (недавно открытые раньше).
        if let fullest, let index = entries.firstIndex(where: { $0.id == fullest.id }) {
            entries.insert(entries.remove(at: index), at: 0)
        }
        var group = DuplicateGroup(kind: kind, entries: entries, suggested: entries[0].id,
                                   versions: versions.mapValues(\.old))
        group.suggested = suggestion(group)
        return group
    }

    /// Какую оставить: полную версию; иначе — где больше заметок и дальше читали,
    /// потом EPUB (читается лучше всего), потом раньше добавленную (у неё статистика).
    static func suggestion(_ group: DuplicateGroup) -> UUID {
        if group.kind == .newerVersion,
           let full = group.entries.first(where: { if case .fullest = $0.note { true } else { false } }) {
            return full.id
        }
        let formats: [BookFormat] = [.epub, .fb2]
        return group.entries.max { a, b in
            let x = (a.highlights + a.bookmarks + a.inks + a.words, a.record.progression)
            let y = (b.highlights + b.bookmarks + b.inks + b.words, b.record.progression)
            if x != y { return x < y }
            let fa = formats.firstIndex(of: a.record.format) ?? formats.count
            let fb = formats.firstIndex(of: b.record.format) ?? formats.count
            if fa != fb { return fa > fb }
            return a.record.addedAt > b.record.addedAt
        }?.id ?? group.entries[0].id
    }
}
