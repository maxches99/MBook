import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// «Поделиться книгой с заметками» (ADR-063): сборка файла `.mbookshare` из книги
/// и ваших заметок. Чужие слои в файл не попадают — уходит только своё.
public struct SharedNotesExporter: Sendable {
    public enum ExportError: LocalizedError {
        case unsupported

        public var errorDescription: String? {
            String(localized: "Аудиокнигу с заметками пока передать нельзя — только текстовую книгу.")
        }
    }

    /// Сколько знаков текста до и после якоря берётся в окружение.
    static let contextLength = 48

    private let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    public func package(
        bookID: UUID, includeBook: Bool = true, senderName: String? = SharingProfile.senderName(),
        senderID: UUID? = SharingProfile.senderID()
    ) async throws -> SharePackage {
        guard let record = await store.book(id: bookID) else { throw CocoaError(.fileNoSuchFile) }
        guard !record.format.isAudio else { throw ExportError.unsupported }
        let document = try await store.open(record)
        let search = BookSearchService(document: document, settings: ReaderSettings())
        var texts: [NSString] = []
        for index in 0..<document.spine.count {
            let text: String = await search.chapterText(at: index)
            texts.append(text as NSString)
        }

        let own = await store.annotations(for: bookID)
        var notes = SharePackage.Notes(highlights: own.sortedHighlights, bookmarks: own.sortedBookmarks, inks: own.sortedInks)
        for highlight in notes.highlights {
            notes.contexts[highlight.id] = Self.context(in: texts, spine: highlight.spineIndex, start: highlight.startOffset, end: highlight.endOffset)
        }
        for bookmark in notes.bookmarks {
            notes.contexts[bookmark.id] = Self.context(in: texts, spine: bookmark.spineIndex, start: bookmark.characterOffset, end: bookmark.characterOffset)
        }
        for ink in notes.inks {
            notes.contexts[ink.id] = Self.context(in: texts, spine: ink.spineIndex, start: ink.startOffset, end: ink.endOffset)
        }

        let ext = (record.fileName as NSString).pathExtension
        let fileName = (SharePackage.fileName(for: record.title) as NSString).deletingPathExtension + (ext.isEmpty ? "" : "." + ext)
        let manifest = SharePackage.Manifest(
            senderID: senderID, senderName: senderName, title: record.title, authors: record.authors,
            contentHash: record.contentHash, bookFileName: fileName, hasBook: includeBook,
            spineVersion: document.spineVersion == 1 ? nil : document.spineVersion,
            chapterSizes: texts.map(\.length), language: record.language, isbn: record.isbn
        )
        let file = includeBook ? try Data(contentsOf: await store.fileURL(for: record), options: .mappedIfSafe) : nil
        return SharePackage(manifest: manifest, notes: notes, book: file)
    }

    /// Файл во временной папке — для «Поделиться» и AirDrop.
    public func write(
        bookID: UUID, includeBook: Bool = true, senderName: String? = SharingProfile.senderName(),
        senderID: UUID? = SharingProfile.senderID()
    ) async throws -> URL {
        let package = try await package(bookID: bookID, includeBook: includeBook, senderName: senderName, senderID: senderID)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(SharePackage.fileName(for: package.manifest.title))
        try package.data().write(to: url, options: .atomic)
        return url
    }

    static func context(in texts: [NSString], spine: Int, start: Int, end: Int) -> SharePackage.Context {
        guard texts.indices.contains(spine) else { return SharePackage.Context(before: "", after: "") }
        let chapter = texts[spine]
        let from = min(max(start, 0), chapter.length)
        let to = min(max(end, from), chapter.length)
        let beforeRange = chapter.rangeOfComposedCharacterSequences(
            for: NSRange(location: max(from - contextLength, 0), length: from - max(from - contextLength, 0)))
        let afterRange = chapter.rangeOfComposedCharacterSequences(
            for: NSRange(location: to, length: min(contextLength, chapter.length - to)))
        return SharePackage.Context(before: chapter.substring(with: beforeRange), after: chapter.substring(with: afterRange))
    }
}

/// Что делать с присланным файлом.
public enum SharedNotesChoice: String, Sendable, Hashable, CaseIterable, Identifiable {
    /// Книга уже на полке: не плодить копию, влить только заметки слоем.
    case notesOnExisting
    /// Добавить книгу из файла (рядом с прежней, если она есть) и заметки к ней.
    case bookWithNotes
    /// Только книга, без заметок.
    case bookOnly

    public var id: String { rawValue }
}

/// Присланный файл, разобранный и сверенный с полкой.
public struct SharedNotesOffer: Sendable, Identifiable {
    public let id: UUID
    /// Копия файла во временной папке — на время решения.
    public let fileURL: URL
    public let title: String
    public let authors: [String]
    public let senderName: String?
    public let highlights: Int
    public let bookmarks: Int
    public let inks: Int
    public let hasBook: Bool
    /// Та же книга на полке: тот же файл или другая версия (ADR-048).
    public let existing: BookRecord?
    public let relation: VersionRelation?

    public var noteCount: Int { highlights + bookmarks + inks }
    /// Тот же файл — копия книги не нужна.
    public var isSameFile: Bool { relation == .same }

    /// Что можно сделать; первое — по умолчанию.
    public var choices: [SharedNotesChoice] {
        if existing != nil {
            if noteCount == 0 { return hasBook && !isSameFile ? [.bookWithNotes] : [] }
            return hasBook && !isSameFile ? [.notesOnExisting, .bookWithNotes] : [.notesOnExisting]
        }
        guard hasBook else { return [] }
        return noteCount > 0 ? [.bookWithNotes, .bookOnly] : [.bookOnly]
    }
}

public struct SharedNotesResult: Sendable, Equatable {
    public var book: BookRecord
    /// Сколько цитат, закладок и рукописных заметок легло в слой.
    public var added = 0
    /// Сколько не нашли места в тексте этой копии.
    public var lost = 0
    public var layerID: UUID?
    public var addedBook = false
    /// Заметки легли слоем друга с гейтом спойлеров (ADR-098), а не слоем ADR-063.
    public var friendLayerID: String?
}

/// Разбор присланного файла и вливание заметок отдельным слоем (ADR-063).
public struct SharedNotesImporter: Sendable {
    let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    /// Копия файла во временной папке. Делается сразу, пока система держит файл для
    /// нас: «Входящие» и доступ к выбранному файлу живут недолго, а окно с вопросом
    /// открывается позже.
    public static func stage(_ url: URL) throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-in-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return copy
    }

    /// Прочитать файл и найти книгу на полке. Ничего не меняет. `staged` — файл уже
    /// скопирован `stage`; иначе копия делается здесь.
    public func inspect(_ url: URL, staged: Bool = false) async throws -> SharedNotesOffer {
        let copy = staged ? url : try Self.stage(url)
        let folder = copy.deletingLastPathComponent()
        do {
            let package = try SharePackage(contentsOf: copy)
            let manifest = package.manifest
            // Тот же файл находится по хешу без разбора книги; иначе сравниваем тексты.
            var texts: [String]?
            if let book = package.book, await store.books().contains(where: { $0.contentHash == manifest.contentHash }) == false {
                texts = await Self.texts(of: book, name: manifest.bookFileName)
            }
            let match = await BookVersions.shelfMatch(
                title: manifest.title, authors: manifest.authors, contentHash: manifest.contentHash, texts: texts, in: store)
            return SharedNotesOffer(
                id: manifest.id, fileURL: copy, title: manifest.title, authors: manifest.authors, senderName: manifest.senderName,
                highlights: package.notes.highlights.count, bookmarks: package.notes.bookmarks.count, inks: package.notes.inks.count,
                hasBook: package.book != nil, existing: match?.book, relation: match?.relation
            )
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Убрать временную копию файла.
    public func discard(_ offer: SharedNotesOffer) {
        try? FileManager.default.removeItem(at: offer.fileURL.deletingLastPathComponent())
    }

    private static func texts(of book: Data, name: String) async -> [String]? {
        guard let format = try? BookFormatDetector.detect(url: URL(fileURLWithPath: name), data: book),
              let (document, _) = try? await BookOpener.open(data: book, format: format, name: name) else { return nil }
        let texts = await BookVersions.chapterTexts(document)
        return texts.isEmpty ? nil : texts
    }

    /// `asFriend` — заметки слоем друга: видны по мере чтения, без спойлеров (ADR-098).
    public func apply(_ offer: SharedNotesOffer, choice: SharedNotesChoice, asFriend: Bool = false) async throws -> SharedNotesResult {
        let package = try SharePackage(contentsOf: offer.fileURL)
        defer { discard(offer) }
        var addedBook = false
        var record: BookRecord
        switch choice {
        case .notesOnExisting:
            guard let existing = offer.existing else { throw CocoaError(.fileNoSuchFile) }
            record = existing
        case .bookWithNotes, .bookOnly:
            guard let data = package.book else { throw CocoaError(.fileReadCorruptFile) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-book-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent(SharePackage.safeName(package.manifest.bookFileName))
            try data.write(to: file)
            // Версию книги решает читатель здесь же, отдельного вопроса после импорта не нужно.
            switch try await store.importBook(from: file, announce: false) {
            case .imported(let new):
                record = new
                addedBook = true
            case .duplicate(let existing):
                record = existing
            }
        }
        var result = SharedNotesResult(book: record, addedBook: addedBook)
        guard choice != .bookOnly, package.notes.count > 0 else { return result }
        if asFriend {
            let attached = try await attachAsFriend(package, to: record)
            result.added = attached.layer.notes.count
            result.lost = attached.lost
            result.friendLayerID = attached.layer.id
            return result
        }
        let attached = try await attach(package, to: record)
        result.added = attached.layer.count
        result.lost = attached.lost
        result.layerID = attached.layer.id
        record = await store.book(id: record.id) ?? record
        result.book = record
        return result
    }

    // MARK: - Привязка к тексту этой копии

    /// Найти место каждой заметки в тексте книги `record` и положить слой.
    func attach(_ package: SharePackage, to record: BookRecord) async throws -> (layer: NotesLayer, lost: Int) {
        let document = try await store.open(record)
        let search = BookSearchService(document: document, settings: ReaderSettings())
        let sizes = await TextRelocator.sizes(search, chapters: document.spine.count)
        let manifest = package.manifest
        let sameFile = manifest.contentHash == (await store.book(id: record.id)?.contentHash ?? record.contentHash)
            && manifest.spineVersion == (document.spineVersion == 1 ? nil : document.spineVersion)
        let resolver = SharedNotesResolver(search: search, sizes: sizes, sourceSizes: manifest.chapterSizes, sameFile: sameFile)

        var layer = NotesLayer(id: manifest.id, senderID: manifest.senderID, author: manifest.senderName)
        var lost = 0
        for highlight in package.notes.highlights {
            if let placed = await resolver.place(highlight, context: package.notes.contexts[highlight.id]) {
                layer.highlights.append(placed)
            } else { lost += 1 }
        }
        for bookmark in package.notes.bookmarks {
            layer.bookmarks.append(await resolver.place(bookmark, context: package.notes.contexts[bookmark.id]))
        }
        for ink in package.notes.inks {
            if let placed = await resolver.place(ink, context: package.notes.contexts[ink.id]) {
                layer.inks.append(placed)
            } else { lost += 1 }
        }
        try await store.addLayer(layer, to: record.id)
        return (layer, lost)
    }
}

/// Ищет место присланной заметки в тексте этой копии книги: сначала там, где оно
/// было (тот же текст на том же месте), потом по тексту цитаты с выбором среди
/// одинаковых мест по окружению, потом — по доле книги.
struct SharedNotesResolver: Sendable {
    let search: BookSearchService
    let sizes: [Int]
    let sourceSizes: [Int]
    /// Тот же файл и та же нарезка на главы: смещения верны без проверки.
    let sameFile: Bool

    var chapters: Int { sizes.count }

    func mapped(spine: Int, offset: Int) -> (spine: Int, offset: Int) {
        guard !sourceSizes.isEmpty, !sizes.isEmpty else { return (min(max(spine, 0), max(sizes.count - 1, 0)), offset) }
        return ParallelMapping.map(spine: min(spine, sourceSizes.count - 1), offset: offset, source: sourceSizes, target: sizes)
    }

    /// Текст на этом месте — тот же?
    func matches(_ text: String, spine: Int, start: Int) async -> Bool {
        guard spine >= 0, spine < chapters, !text.isEmpty else { return false }
        let body: String = await search.chapterText(at: spine)
        let chapter = body as NSString
        let length = (text as NSString).length
        guard start >= 0, start + length <= chapter.length else { return false }
        return chapter.substring(with: NSRange(location: start, length: length)) == text
    }

    func place(_ highlight: Highlight, context: SharePackage.Context?) async -> Highlight? {
        let length = (highlight.text as NSString).length
        var spine = highlight.spineIndex, start = highlight.startOffset
        if !(await matches(highlight.text, spine: spine, start: start)) {
            let near = mapped(spine: spine, offset: start).spine
            guard let hit = await locate(highlight.text, context: context, near: near) else { return nil }
            (spine, start) = (hit.spine, hit.offset)
            let end = hit.offset + max(length, hit.length)
            return relocated(highlight, spine: spine, start: start, end: min(end, await chapterLength(spine)))
        }
        return relocated(highlight, spine: spine, start: start, end: start + length)
    }

    private func relocated(_ highlight: Highlight, spine: Int, start: Int, end: Int) -> Highlight {
        highlight.relocated(spineIndex: spine, startOffset: start, endOffset: max(end, start))
    }

    /// Закладка не пропадает: не нашлась по тексту — встаёт по доле книги.
    func place(_ bookmark: Bookmark, context: SharePackage.Context?) async -> Bookmark {
        var spine = bookmark.spineIndex, offset = bookmark.characterOffset
        if !sameFile {
            let near = mapped(spine: spine, offset: offset)
            let probe = bookmark.preview.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "…")))
            if probe.count >= 8, let hit = await locate(probe, context: context, near: near.spine) {
                (spine, offset) = (hit.spine, hit.offset)
            } else {
                (spine, offset) = near
            }
        }
        var moved = Bookmark(id: bookmark.id, spineIndex: spine, characterOffset: offset, elementID: sameFile ? bookmark.elementID : nil,
                             preview: bookmark.preview, note: bookmark.note, createdAt: bookmark.createdAt)
        moved.modifiedAt = bookmark.modifiedAt
        return moved
    }

    func place(_ ink: InkNote, context: SharePackage.Context?) async -> InkNote? {
        if sameFile { return ink }
        if await matches(ink.text, spine: ink.spineIndex, start: ink.startOffset) { return ink }
        let near = mapped(spine: ink.spineIndex, offset: ink.startOffset).spine
        guard let hit = await locate(ink.text, context: context, near: near) else { return nil }
        var moved = InkNote(id: ink.id, spineIndex: hit.spine, startOffset: hit.offset,
                            endOffset: hit.offset + max(ink.endOffset - ink.startOffset, 0), text: ink.text,
                            placement: ink.placement, drawing: ink.drawing, createdAt: ink.createdAt)
        moved.modifiedAt = ink.modifiedAt
        return moved
    }

    func chapterLength(_ spine: Int) async -> Int {
        sizes.indices.contains(spine) ? sizes[spine] : 0
    }

    /// Кусок текста — ближайшая к ожидаемой главе, а среди одинаковых мест — то,
    /// у которого совпадает окружение. Ищется по первым 200 знакам.
    func locate(_ text: String, context: SharePackage.Context?, near spine: Int) async -> (spine: Int, offset: Int, length: Int)? {
        let head = String(text.prefix(200))
        let needle = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2 else { return nil }
        let lead = head.prefix { $0.isWhitespace || $0.isNewline }.utf16.count
        let order = ([spine, spine - 1, spine + 1] + Array(0..<chapters)).filter { (0..<chapters).contains($0) }
        var seen = Set<Int>()
        for index in order where seen.insert(index).inserted {
            let chapterText: String = await search.chapterText(at: index)
            let hits = BookSearch.hits(in: chapterText, query: needle, spineIndex: index, limit: 16)
            guard !hits.isEmpty else { continue }
            var best = hits[0]
            if hits.count > 1, let context {
                let chapter = chapterText as NSString
                var bestScore = -1
                for hit in hits {
                    let score = Self.score(context, in: chapter, start: hit.characterOffset, end: hit.characterOffset + hit.length)
                    if score > bestScore { (best, bestScore) = (hit, score) }
                }
            }
            return (index, max(best.characterOffset - lead, 0), best.length + lead)
        }
        return nil
    }

    /// Сколько знаков окружения совпало: с конца «до» и с начала «после».
    static func score(_ context: SharePackage.Context, in chapter: NSString, start: Int, end: Int) -> Int {
        let beforeLength = (context.before as NSString).length
        let from = max(start - beforeLength, 0)
        let before = Array(chapter.substring(with: NSRange(location: from, length: start - from)))
        let expectedBefore = Array(context.before)
        var score = 0
        while score < before.count, score < expectedBefore.count,
              before[before.count - 1 - score] == expectedBefore[expectedBefore.count - 1 - score] { score += 1 }
        let afterLength = (context.after as NSString).length
        let to = min(end + afterLength, chapter.length)
        let after = Array(chapter.substring(with: NSRange(location: min(end, to), length: to - min(end, to))))
        let expectedAfter = Array(context.after)
        var tail = 0
        while tail < after.count, tail < expectedAfter.count, after[tail] == expectedAfter[tail] { tail += 1 }
        return score + tail
    }
}
