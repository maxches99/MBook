import Foundation
import MBookDomain
import MBookFormats
import MBookTypeset

extension Notification.Name {
    /// Разметка глав книги сменилась (ADR-085): userInfo["bookID"] — UUID. Места уже
    /// перенесены; открытая читалка перестаёт их писать и открывает книгу заново.
    public static let libraryChaptersChanged = Notification.Name("MBookLibraryChaptersChanged")
}

/// Разметка глав (ADR-085): хранение рядом с книгой, применение при открытии и
/// перенос мест при смене разметки.
extension LibraryStore {
    func chaptersURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent(ChapterMarkup.fileName)
    }

    /// Разметка книги; nil — её никогда не размечали.
    public func chapterMarkup(for bookID: UUID) -> ChapterMarkup? {
        ChapterMarkup.load(from: chaptersURL(bookID))
    }

    /// Можно ли размечать: формат с вёрсткой, не книга-макет, не EPUB с озвучкой
    /// (фразы озвучки держатся за главы файла, ADR-078).
    public nonisolated static func canMarkChapters(_ record: BookRecord) -> Bool {
        ChapterMarkup.supports(record.format) && record.hasMediaOverlay != true
    }

    func withChapterMarkup(_ document: any BookDocument, record: BookRecord) async -> any BookDocument {
        guard Self.canMarkChapters(record), let markup = chapterMarkup(for: record.id) else { return document }
        return await ChapterMarkupDocument.open(base: document, markup: markup)
    }

    /// Блоки книги и её разметка — для экрана «Разметить главы».
    public func chapterSource(for bookID: UUID) async throws -> (units: ChapterUnits, markup: ChapterMarkup?) {
        await load()
        guard let record = records.first(where: { $0.id == bookID }) else { throw BookError.corrupted(String(localized: "книги нет")) }
        let base = try await openFile(record)
        return (await ChapterUnits.make(base), chapterMarkup(for: bookID))
    }

    /// Новая разметка: места чтения, закладки, цитаты, слова, рукописные заметки и
    /// слои чужих заметок переезжают в новую нарезку — по блоку и смещению в нём,
    /// без поиска по тексту. Разметка «как в файле» тоже хранится: она переезжает
    /// на другие устройства, как любая правка.
    public func applyChapterMarkup(_ markup: ChapterMarkup, bookID: UUID) async throws {
        await load()
        guard let record = records.first(where: { $0.id == bookID }), Self.canMarkChapters(record) else { return }
        let previous = chapterMarkup(for: bookID)
        let oldRevision = previous?.effectiveRevision
        let newRevision = markup.effectiveRevision
        if oldRevision != newRevision || record.chaptersRevision != newRevision {
            let base = try await openFile(record)
            let units = await ChapterUnits.make(base)
            func document(_ markup: ChapterMarkup?) -> any BookDocument {
                guard let markup, !markup.isOriginal, base.layout == .reflowable, !units.units.isEmpty else { return base }
                return ChapterMarkupDocument(base: base, units: units, markup: markup)
            }
            // Места сохранены в нарезке записи: если она разошлась с файлом разметки
            // (прервались посреди записи), верить записи.
            let oldMarkup = record.chaptersRevision == oldRevision ? previous : nil
            let oldDocument = document(oldMarkup)
            let newDocument = document(markup)
            var relocation = ChapterRelocation(units: units, old: oldDocument, new: newDocument)

            let source = annotations(for: bookID)
            var annotations = await relocation.apply(to: source)
            var layers = layers(for: bookID)
            for index in layers.indices {
                layers[index].annotations = await relocation.apply(to: layers[index].annotations)
            }
            let sourceLocator = records.first(where: { $0.id == bookID })?.locator
            var locator = await relocation.locator(sourceLocator)
            // Пока переносили, читалка могла записать цитату или место — в старых
            // главах. Перенести ещё раз: таблицы уже посчитаны, это быстро.
            let latest = self.annotations(for: bookID)
            if latest != source { annotations = await relocation.apply(to: latest) }
            let latestLocator = records.first(where: { $0.id == bookID })?.locator
            if latestLocator != sourceLocator { locator = await relocation.locator(latestLocator) }
            try writeChapterMarkup(markup, bookID: bookID)
            try save(annotations, for: bookID, notify: false)
            if !layers.isEmpty { try saveLayers(layers, for: bookID) }
            if let index = records.firstIndex(where: { $0.id == bookID }) {
                let oldKey = records[index].layoutKey
                records[index].locator = locator
                records[index].chaptersRevision = newRevision
                try save()
                if oldKey != records[index].layoutKey, record.chaptersRevision != nil {
                    PaginationCache().removeAll(book: oldKey)
                }
            }
        } else {
            try writeChapterMarkup(markup, bookID: bookID)
        }
        notifyChanged(bookID)
        Task { @MainActor in
            NotificationCenter.default.post(name: .libraryChaptersChanged, object: nil, userInfo: ["bookID": bookID])
        }
    }

    private func writeChapterMarkup(_ markup: ChapterMarkup, bookID: UUID) throws {
        try FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        try markup.data().write(to: chaptersURL(bookID), options: .atomic)
    }

    /// Отметить или снять заголовок главы у строки, где стоит место `spine`/`offset`
    /// открытой нарезки, — из меню выделения в читалке.
    public func setChapterHeading(bookID: UUID, spine: Int, offset: Int, isHeading: Bool) async throws {
        await load()
        guard let record = records.first(where: { $0.id == bookID }), Self.canMarkChapters(record) else { return }
        let base = try await openFile(record)
        let units = await ChapterUnits.make(base)
        let current = chapterMarkup(for: bookID)
        let document: any BookDocument = if let current, !current.isOriginal, !units.units.isEmpty {
            ChapterMarkupDocument(base: base, units: units, markup: current)
        } else {
            base
        }
        var relocation = ChapterRelocation(units: units, old: document, new: document)
        guard let unit = await relocation.unit(spine: spine, offset: offset) else { return }
        var markup = current ?? ChapterMarkup(keepFileChapters: true)
        markup.added.removeAll { units.resolve($0) == unit }
        markup.removed.removeAll { units.resolve($0) == unit }
        let headings = ChapterDetector.headings(markup, units: units)
        if isHeading, headings[unit] == nil {
            markup.added.append(units.mark(unit))
        } else if !isHeading, headings[unit] != nil, unit != 0 {
            markup.removed.append(units.mark(unit))
        }
        try await applyChapterMarkup(markup.edited(), bookID: bookID)
    }

    /// Место из читалки — только если оно в той же нарезке, что сейчас у книги:
    /// читалка, открытая до смены разметки, иначе вернула бы место в старые главы.
    public func updateProgress(bookID: UUID, locator: ReadingLocator, chaptersRevision: UUID?) async {
        await load()
        guard records.first(where: { $0.id == bookID })?.chaptersRevision == chaptersRevision else { return }
        await updateProgress(bookID: bookID, locator: locator)
    }

    /// Заметки из читалки — с той же проверкой нарезки.
    public func save(_ annotations: BookAnnotations, for bookID: UUID, chaptersRevision: UUID?) async throws {
        await load()
        guard records.first(where: { $0.id == bookID })?.chaptersRevision == chaptersRevision else { return }
        try save(annotations, for: bookID)
    }

    // MARK: - Склейка файлов

    /// Несколько файлов — одна книга EPUB, файл — глава (ADR-085). Порядок — как
    /// передан. Книга ложится на полку обычным импортом.
    public func importMerged(_ urls: [URL], title: String, author: String? = nil) async throws -> ImportResult {
        var parts: [BookConcatenation.Part] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let raw = try Data(contentsOf: url)
            let (data, name) = try BookOpener.unpacked(raw, name: url.lastPathComponent)
            let format = try BookFormatDetector.detect(url: URL(fileURLWithPath: name), data: data)
            guard BookConcatenation.formats.contains(format) else {
                throw BookError.unsupportedFormat(String(localized: "\(url.lastPathComponent): склеиваются только TXT, Markdown, DOCX, RTF, ODT, HTML и DOC"))
            }
            let (document, _) = try await BookOpener.open(data: data, format: format, name: name)
            parts.append(.init(title: BookConcatenation.title(for: url), document: document))
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookTitle = cleanTitle.isEmpty ? BookConcatenation.suggestedTitle(urls) : cleanTitle
        let data = try await BookConcatenation.epub(title: bookTitle, author: author, parts: parts)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let safe = bookTitle.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let file = folder.appendingPathComponent("\(safe.isEmpty ? "book" : safe).epub")
        try data.write(to: file)
        return try await importBook(from: file)
    }
}

/// Перенос мест между двумя нарезками одних и тех же блоков (ADR-085). Место —
/// блок и смещение в нём: начала блоков находятся в тексте главы (в смещениях
/// читателя, ADR-004) поиском начала блока по порядку, как в переносе ADR-061.
/// Текст блока в обеих нарезках один и тот же — заголовок остаётся тем же текстом.
struct ChapterRelocation {
    let units: ChapterUnits
    let oldRanges: [Range<Int>]
    let newRanges: [Range<Int>]
    let oldText: BookSearchService
    let newText: BookSearchService
    let newSizes: [Int]
    private var oldStarts: [Int: (starts: [Int], length: Int)] = [:]
    private var newStarts: [Int: (starts: [Int], length: Int)] = [:]

    init(units: ChapterUnits, old: any BookDocument, new: any BookDocument) {
        self.units = units
        oldRanges = (old as? ChapterMarkupDocument)?.ranges ?? units.fileRanges
        newRanges = (new as? ChapterMarkupDocument)?.ranges ?? units.fileRanges
        oldText = BookSearchService(document: old, settings: ReaderSettings())
        newText = BookSearchService(document: new, settings: ReaderSettings())
        newSizes = new.spine.map(\.characterCount)
    }

    /// Начала блоков главы в её тексте.
    static func starts(of range: Range<Int>, in text: String, units: ChapterUnits) -> [Int] {
        // Пробелы любого вида — обычный пробел, длина та же: блок схлопнул их при разборе.
        let flat = String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.whitespacesAndNewlines.contains($0) ? " " : $0
        })) as NSString
        var result: [Int] = []
        var cursor = 0
        for index in range {
            let probe = String(units.units[index].text.prefix(24))
            var start = cursor
            if !probe.isEmpty, cursor < flat.length {
                var found = flat.range(of: probe, options: .literal, range: NSRange(location: cursor, length: flat.length - cursor))
                if found.location == NSNotFound, probe.count > 6 {
                    found = flat.range(of: String(probe.prefix(6)), options: .literal,
                                       range: NSRange(location: cursor, length: flat.length - cursor))
                }
                if found.location != NSNotFound { start = found.location }
                cursor = start + (probe as NSString).length
            }
            result.append(min(start, flat.length))
        }
        return result
    }

    private mutating func table(_ chapter: Int, old: Bool) async -> (starts: [Int], length: Int) {
        if let cached = old ? oldStarts[chapter] : newStarts[chapter] { return cached }
        let ranges = old ? oldRanges : newRanges
        guard ranges.indices.contains(chapter) else { return ([], 0) }
        let text: String = await (old ? oldText : newText).chapterText(at: chapter)
        let entry = (Self.starts(of: ranges[chapter], in: text, units: units), (text as NSString).length)
        if old { oldStarts[chapter] = entry } else { newStarts[chapter] = entry }
        return entry
    }

    static func chapter(of unit: Int, in ranges: [Range<Int>]) -> Int? {
        ranges.firstIndex { $0.contains(unit) }
    }

    /// Блок под местом старой нарезки.
    mutating func unit(spine: Int, offset: Int) async -> Int? {
        guard oldRanges.indices.contains(spine), !oldRanges[spine].isEmpty else { return nil }
        let table = await table(spine, old: true)
        let local = (table.starts.lastIndex { $0 <= offset }) ?? 0
        return oldRanges[spine].lowerBound + local
    }

    mutating func point(spine: Int, offset: Int) async -> (spine: Int, offset: Int) {
        guard oldRanges.indices.contains(spine) else { return (spine, offset) }
        let range = oldRanges[spine]
        guard !range.isEmpty else {
            // Глава без блоков (не разобралась): ближайшая глава после неё.
            let next = range.lowerBound < units.count ? range.lowerBound : max(units.count - 1, 0)
            return (Self.chapter(of: next, in: newRanges) ?? 0, 0)
        }
        let old = await table(spine, old: true)
        let local = (old.starts.lastIndex { $0 <= offset }) ?? 0
        let unit = range.lowerBound + local
        let within = max(0, offset - old.starts[local])
        guard let target = Self.chapter(of: unit, in: newRanges) else { return (spine, offset) }
        let new = await table(target, old: false)
        let index = unit - newRanges[target].lowerBound
        let start = new.starts[index]
        let limit = index + 1 < new.starts.count ? new.starts[index + 1] : new.length
        return (target, min(start + within, max(limit, start)))
    }

    mutating func range(spine: Int, start: Int, end: Int) async -> (spine: Int, start: Int, end: Int) {
        let from = await point(spine: spine, offset: start)
        let to = await point(spine: spine, offset: max(start, end - 1))
        guard to.spine == from.spine else {
            // Цитата легла через новую границу глав — до конца главы, где она начинается.
            let length = await table(from.spine, old: false).length
            return (from.spine, from.offset, max(from.offset, length))
        }
        return (from.spine, from.offset, max(from.offset, to.offset + 1))
    }

    mutating func locator(_ old: ReadingLocator?) async -> ReadingLocator? {
        guard let old else { return nil }
        let place = await point(spine: old.spineIndex, offset: old.characterOffset)
        return ReadingLocator(spineIndex: place.spine, characterOffset: place.offset, elementID: old.elementID,
                              progression: progression(spine: place.spine, offset: place.offset),
                              normalizerVersion: old.normalizerVersion)
    }

    func progression(spine: Int, offset: Int) -> Double {
        let total = max(newSizes.reduce(0, +), 1)
        let before = newSizes.prefix(spine).reduce(0, +)
        return min(max(Double(before + offset) / Double(total), 0), 1)
    }

    mutating func apply(to annotations: BookAnnotations) async -> BookAnnotations {
        var result = annotations
        for (index, mark) in annotations.bookmarks.enumerated() {
            let moved = await point(spine: mark.spineIndex, offset: mark.characterOffset)
            var copy = Bookmark(id: mark.id, spineIndex: moved.spine, characterOffset: moved.offset, elementID: mark.elementID,
                                preview: mark.preview, note: mark.note, createdAt: mark.createdAt)
            copy.modifiedAt = mark.modifiedAt
            result.bookmarks[index] = copy
        }
        for (index, highlight) in annotations.highlights.enumerated() {
            let moved = await range(spine: highlight.spineIndex, start: highlight.startOffset, end: highlight.endOffset)
            result.highlights[index] = highlight.relocated(spineIndex: moved.spine, startOffset: moved.start, endOffset: moved.end)
        }
        for (index, word) in annotations.words.enumerated() {
            let moved = await point(spine: word.spineIndex, offset: word.characterOffset)
            var copy = VocabularyWord(id: word.id, term: word.term, context: word.context, contextOffset: word.contextOffset,
                                      spineIndex: moved.spine, characterOffset: moved.offset, language: word.language,
                                      translation: word.translation, card: word.card, createdAt: word.createdAt)
            copy.modifiedAt = word.modifiedAt
            result.words[index] = copy
        }
        for (index, ink) in annotations.inks.enumerated() {
            let moved = await range(spine: ink.spineIndex, start: ink.startOffset, end: ink.endOffset)
            result.inks[index].spineIndex = moved.spine
            result.inks[index].startOffset = moved.start
            result.inks[index].endOffset = moved.end
        }
        return result
    }
}
