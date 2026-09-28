import CoreGraphics
import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary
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

    init(document: any BookDocument) {
        self.document = document
        var plain = ReaderSettings()
        plain.hyphenation = false
        settings = plain
        if let book = document as? PDFBookDocument {
            // PDF не верстается: текст страницы — из PDFKit, смещения — в нём же.
            pdf = PDFDocument(data: book.data)
            kind = .text
        } else if let djvu = document as? DjVuBookDocument {
            pdf = nil
            kind = (0..<djvu.djvu.pageCount).contains { djvu.djvu.hasText(page: $0) } ? .text : .noText
        } else {
            pdf = nil
            kind = document.layout.isFixed ? .skipped : .text
        }
    }

    var count: Int { document.spine.count }

    func text(at index: Int) async -> String {
        if let pdf {
            return pdf.page(at: index)?.string ?? ""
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

    public init(index: LibraryTextIndex) {
        self.index = index
    }

    /// Комикс и аудиокнига — текста нет, файл даже не открываем.
    public static func hasNoText(_ record: BookRecord) -> Bool {
        record.format.isAudio || record.isComic
    }

    /// Книгу надо (до)индексировать: новая, файл сменился, извлечение текста
    /// поменялось или прошлый раз прервались.
    public static func needsWork(_ record: BookRecord, state: LibraryTextIndex.BookState?) -> Bool {
        guard let state else { return true }
        return state.contentHash != record.contentHash
            || state.version != LibraryTextIndex.extractorVersion
            || state.status == .partial
    }

    /// Открыть файл книги и проиндексировать. Файл читается здесь, а не в
    /// `LibraryStore`: разбор толстой книги не должен держать актор библиотеки.
    public func index(_ record: BookRecord, fileURL: URL, progress: @Sendable (Double) -> Void = { _ in }) async throws -> Outcome {
        guard Self.needsWork(record, state: await index.state(of: record.id)) else { return .upToDate }
        if Self.hasNoText(record) {
            try await index.markSkipped(bookID: record.id, contentHash: record.contentHash)
            return .skipped
        }
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let (document, _) = try await BookOpener.open(data: data, format: record.format, name: record.originalFileName)
        return try await index(record, document: document, progress: progress)
    }

    public func index(_ record: BookRecord, document: any BookDocument, progress: @Sendable (Double) -> Void = { _ in }) async throws -> Outcome {
        let state = await index.state(of: record.id)
        guard Self.needsWork(record, state: state) else { return .upToDate }
        if Self.hasNoText(record) {
            try await index.markSkipped(bookID: record.id, contentHash: record.contentHash)
            return .skipped
        }
        let source = BookTextSource(document: document)
        switch source.kind {
        case .skipped:
            try await index.markSkipped(bookID: record.id, contentHash: record.contentHash)
            return .skipped
        case .noText:
            try await index.begin(bookID: record.id, contentHash: record.contentHash, spineCount: source.count)
            try await index.finish(bookID: record.id, status: .noText)
            return .noText
        case .text:
            break
        }

        var start = 0
        if let state, state.status == .partial, state.contentHash == record.contentHash,
           state.version == LibraryTextIndex.extractorVersion, state.spineCount == source.count {
            start = min(state.nextSpine, source.count)
        } else {
            try await index.begin(bookID: record.id, contentHash: record.contentHash, spineCount: source.count)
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
