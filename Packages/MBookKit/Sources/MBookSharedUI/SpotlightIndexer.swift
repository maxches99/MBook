import CoreSpotlight
import Foundation
import MBookLibrary
import UniformTypeIdentifiers

/// Книги и цитаты в Spotlight: найти «Рукописи не горят» из поиска системы и
/// попасть прямо в это место книги.
public enum SpotlightIndexer {
    public static let booksDomain = "com.maxchesnikov.mbook.books"
    public static let quotesDomain = "com.maxchesnikov.mbook.quotes"

    /// Что открыть по найденному: книгу и, если это цитата, её саму.
    public struct Target: Equatable, Sendable {
        public let bookID: UUID
        public let highlightID: UUID?
    }

    public static func identifier(book: UUID) -> String { "book:\(book.uuidString)" }
    public static func identifier(book: UUID, highlight: UUID) -> String { "quote:\(book.uuidString):\(highlight.uuidString)" }

    public static func target(from identifier: String) -> Target? {
        let parts = identifier.split(separator: ":").map(String.init)
        switch parts.first {
        case "book" where parts.count == 2:
            return UUID(uuidString: parts[1]).map { Target(bookID: $0, highlightID: nil) }
        case "quote" where parts.count == 3:
            guard let book = UUID(uuidString: parts[1]), let highlight = UUID(uuidString: parts[2]) else { return nil }
            return Target(bookID: book, highlightID: highlight)
        default:
            return nil
        }
    }

    static func bookItem(_ record: BookRecord, cover: Data?) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = record.title
        attributes.displayName = record.title
        var description = record.authorLine
        if let series = record.series { description += " · \(series)" }
        if let annotation = record.annotation { description += "\n" + String(annotation.prefix(300)) }
        attributes.contentDescription = description
        attributes.authorNames = record.authors
        attributes.keywords = ["книга"] + record.authors + (record.series.map { [$0] } ?? [])
        attributes.thumbnailData = cover
        attributes.lastUsedDate = record.openedAt
        return CSSearchableItem(uniqueIdentifier: identifier(book: record.id), domainIdentifier: booksDomain, attributeSet: attributes)
    }

    static func quoteItem(_ highlight: Highlight, record: BookRecord) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = "«\(String(highlight.text.prefix(80)))\(highlight.text.count > 80 ? "…" : "")»"
        attributes.contentDescription = [highlight.text, highlight.note, "\(record.title) — \(record.authorLine)"]
            .compactMap { $0 }.joined(separator: "\n")
        attributes.textContent = highlight.text
        attributes.keywords = ["цитата", record.title]
        return CSSearchableItem(
            uniqueIdentifier: identifier(book: record.id, highlight: highlight.id),
            domainIdentifier: quotesDomain, attributeSet: attributes
        )
    }

    /// Переиндексировать всё: полка небольшая, а так не остаётся призраков
    /// удалённых книг и цитат.
    public static func reindex(_ store: LibraryStore) async {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        var items: [CSSearchableItem] = []
        for record in await store.books() {
            let cover = await store.coverData(for: record).flatMap(WidgetPublisher.thumbnail)
            items.append(bookItem(record, cover: cover))
            for highlight in await store.annotations(for: record.id).highlights {
                items.append(quoteItem(highlight, record: record))
            }
        }
        let index = CSSearchableIndex.default()
        try? await index.deleteSearchableItems(withDomainIdentifiers: [booksDomain, quotesDomain])
        try? await index.indexSearchableItems(items)
    }
}
