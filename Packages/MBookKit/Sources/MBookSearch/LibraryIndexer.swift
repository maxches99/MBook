import CoreGraphics
import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookOCR
import MBookTypeset
import PDFKit

/// Текст книги по главам — тот же, по которому ищет поиск внутри книги
/// (`BookSearchService`): вёрстка без переносов и атрибутов. Поэтому смещение
/// из индекса — ровно `ReadingLocator.characterOffset`, и книга откроется там,
/// где нашлось.
final class BookTextSource {
    enum Kind {
        case text
        /// Текста нет по природе книги: комикс, книга-макет.
        case skipped
        /// Могло быть, но нет: DjVu без скрытого текста.
        case noText
    }

    let document: any BookDocument
    let kind: Kind
    private let pdf: PDFDocument?
    private let settings: ReaderSettings
    /// Распознанный текст сканов (ADR-062): у страницы без своего текстового слоя — он.
    private let ocr: OCRPageStore
    private let contentHash: String

    init(document: any BookDocument, contentHash: String = "", ocr: OCRPageStore = .shared) {
        self.document = document
        self.contentHash = contentHash
        self.ocr = ocr
        var plain = ReaderSettings()
        plain.hyphenation = false
        settings = plain
        if let book = document as? PDFBookDocument {
            // PDF не верстается: текст страницы — из PDFKit, смещения — в нём же.
            pdf = PDFDocument(data: book.data)
            kind = .text
        } else if let djvu = document as? DjVuBookDocument {
            pdf = nil
            let recognized = !contentHash.isEmpty && ocr.doneCount(hash: contentHash) > 0
            kind = recognized || (0..<djvu.djvu.pageCount).contains { djvu.djvu.hasText(page: $0) } ? .text : .noText
        } else {
            pdf = nil
            kind = document.layout.isFixed ? .skipped : .text
        }
    }

    var count: Int { document.spine.count }

    func text(at index: Int) async -> String {
        if let pdf {
            let native = pdf.page(at: index)?.string ?? ""
            if NativeText.isUsable(native) || contentHash.isEmpty { return native }
            return ocr.text(hash: contentHash, index: index) ?? ""
        }
        if let djvu = document as? DjVuBookDocument, !DjVuScanSource(document: djvu.djvu).hasNativeText(page: index) {
            return contentHash.isEmpty ? "" : ocr.text(hash: contentHash, index: index) ?? ""
        }
        guard document.spine.indices.contains(index),
              let node = try? await document.content(of: document.spine[index]) else { return "" }
        return AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: index, columnWidth: 320, columnHeight: 520,
            bookLanguage: document.metadata.language, textOnly: true
        )).attributed.string
    }
}

/// Индексация одной книги: по главе за шаг, каждая глава — своей транзакцией.
/// Отмена задачи прерывает между главами; следующий раз книга продолжится с той
/// главы, на которой остановились.
public struct LibraryIndexer: Sendable {
    public enum Outcome: Sendable, Equatable {
        case indexed(characters: Int)
        case upToDate
        case skipped
        case noText
        case interrupted
    }

    public let index: LibraryTextIndex
    /// Кэш распознанных сканов: книга переиндексируется, когда в нём прибавилось страниц.
    public let ocr: OCRPageStore

    public init(index: LibraryTextIndex, ocr: OCRPageStore = .shared) {
        self.index = index
        self.ocr = ocr
    }

    /// Ключ, под которым книга лежит в индексе: хеш файла и, у сканов, число
    /// распознанных страниц. Распознавание продвинулось — ключ другой, книга собирается заново.
    public static func indexKey(_ record: BookRecord, ocrStamp: String = "") -> String {
        // Своя разметка глав (ADR-085) — другие главы, найденное указывало бы не туда.
        record.layoutKey + ocrStamp
    }

    /// Отпечаток кэша распознавания для записи: пустой у книг, которые не сканируют.
    public static func ocrStamp(for record: BookRecord, in store: OCRPageStore) -> String {
        ScanSources.supports(record.format) ? store.stamp(hash: record.contentHash) : ""
    }

    /// Комикс и аудиокнига — текста нет, файл даже не открываем.
    public static func hasNoText(_ record: BookRecord) -> Bool {
        record.format.isAudio || record.isComic
    }

    /// Книгу надо (до)индексировать: новая, файл сменился, извлечение текста
    /// поменялось или прошлый раз прервались.
    public static func needsWork(_ record: BookRecord, state: LibraryTextIndex.BookState?, ocrStamp: String = "") -> Bool {
        guard let state else { return true }
        return state.contentHash != indexKey(record, ocrStamp: ocrStamp)
            || state.version != LibraryTextIndex.extractorVersion
            || state.status == .partial
    }

    /// Открыть файл книги и проиндексировать. Файл читается здесь, а не в
    /// `LibraryStore`: разбор толстой книги не должен держать актор библиотеки.
    public func index(_ record: BookRecord, fileURL: URL, progress: @Sendable (Double) -> Void = { _ in }) async throws -> Outcome {
        let stamp = Self.ocrStamp(for: record, in: ocr)
        guard Self.needsWork(record, state: await index.state(of: record.id), ocrStamp: stamp) else { return .upToDate }
        if Self.hasNoText(record) {
            try await index.markSkipped(bookID: record.id, contentHash: record.contentHash)
            return .skipped
        }
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let (file, _) = try await BookOpener.open(data: data, format: record.format, name: record.originalFileName)
        // Слой текста — как в читалке: вёрстка PDF и исправленный текст (ADR-109).
        let layered = await TextLayer.apply(file, record: record, nextTo: fileURL)
        // Главы — как в читалке: по своей разметке, если она есть (ADR-085).
        let markup = LibraryStore.canMarkChapters(record) ? ChapterMarkup.load(nextTo: fileURL) : nil
        let document = await ChapterMarkupDocument.open(base: layered, markup: markup)
        return try await index(record, document: document, progress: progress)
    }

    public func index(_ record: BookRecord, document: any BookDocument, progress: @Sendable (Double) -> Void = { _ in }) async throws -> Outcome {
        let state = await index.state(of: record.id)
        let key = Self.indexKey(record, ocrStamp: Self.ocrStamp(for: record, in: ocr))
        guard Self.needsWork(record, state: state, ocrStamp: Self.ocrStamp(for: record, in: ocr)) else { return .upToDate }
        if Self.hasNoText(record) {
            try await index.markSkipped(bookID: record.id, contentHash: record.contentHash)
            return .skipped
        }
        let source = BookTextSource(document: document, contentHash: record.contentHash, ocr: ocr)
        switch source.kind {
        case .skipped:
            try await index.markSkipped(bookID: record.id, contentHash: record.contentHash)
            return .skipped
        case .noText:
            try await index.begin(bookID: record.id, contentHash: key, spineCount: source.count)
            try await index.finish(bookID: record.id, status: .noText)
            return .noText
        case .text:
            break
        }

        var start = 0
        if let state, state.status == .partial, state.contentHash == key,
           state.version == LibraryTextIndex.extractorVersion, state.spineCount == source.count {
            start = min(state.nextSpine, source.count)
        } else {
            try await index.begin(bookID: record.id, contentHash: key, spineCount: source.count)
        }
        for spine in start..<source.count {
            if Task.isCancelled { return .interrupted }
            let text = await source.text(at: spine)
            try await index.add(bookID: record.id, spineIndex: spine, chunks: TextChunker.chunks(of: text))
            progress(Double(spine + 1) / Double(max(source.count, 1)))
            await Task.yield()
        }
        let characters = await index.state(of: record.id)?.characters ?? 0
        try await index.finish(bookID: record.id, status: characters == 0 ? .noText : .done)
        return characters == 0 ? .noText : .indexed(characters: characters)
    }
}
