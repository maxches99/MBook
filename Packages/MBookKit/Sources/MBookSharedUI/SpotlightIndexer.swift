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

    public static func identifier(book: UUID) -> String { SpotlightPlan.identifier(book: book) }
    public static func identifier(book: UUID, highlight: UUID) -> String { SpotlightPlan.identifier(book: book, highlight: highlight) }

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
        attributes.keywords = SpotlightPlan.quoteKeywords(highlight, record: record)
        return CSSearchableItem(
            uniqueIdentifier: identifier(book: record.id, highlight: highlight.id),
            domainIdentifier: quotesDomain, attributeSet: attributes
        )
    }

    /// Где лежит прошлое состояние индекса. Кэш: система вычистит — индекс просто соберётся заново.
    static var stateURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("spotlight-state.json")
    }

    /// Привести индекс в соответствие с полкой: только новое и изменившееся, исчезнувшее —
    /// удалить (ADR-068). Прошлого состояния нет — индекс собирается с нуля, чтобы не
    /// оставалось призраков удалённых книг и цитат.
    public static func reindex(_ store: LibraryStore) async {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        let items = await SpotlightPlan.items(in: store)
        let diff = SpotlightPlan.diff(items, saved: SpotlightPlan.loadState(from: stateURL))
        if diff.isEmpty { return }

        let index = CSSearchableIndex.default()
        do {
            if diff.isFull {
                try await index.deleteSearchableItems(withDomainIdentifiers: [booksDomain, quotesDomain])
            } else if !diff.removed.isEmpty {
                try await index.deleteSearchableItems(withIdentifiers: diff.removed)
            }
            // Пачками: миниатюры обложек всей полки разом — сотни мегабайт, пачка — единицы.
            for start in stride(from: 0, to: diff.changed.count, by: 100) {
                var batch: [CSSearchableItem] = []
                for item in diff.changed[start..<min(start + 100, diff.changed.count)] {
                    if let highlight = item.highlight {
                        batch.append(quoteItem(highlight, record: item.record))
                    } else {
                        // Обложка — уменьшенная копия прямо из файла, не через полное чтение.
                        let cover = item.record.hasCover ? WidgetPublisher.thumbnail(at: store.coverURL(for: item.record)) : nil
                        batch.append(bookItem(item.record, cover: cover))
                    }
                }
                try await index.indexSearchableItems(batch)
            }
        } catch {
            // Не вышло — состояние не сохраняем, в следующий раз попробуем снова.
            return
        }
        SpotlightPlan.saveState(SpotlightPlan.state(of: items), to: stateURL)
    }
}
