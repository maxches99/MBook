import Foundation

/// Поиск книги сразу во всех подключённых каталогах (OpenSearch): название с
/// фамилией автора. Каталог, который не ответил за разумное время или не умеет
/// искать, просто не даёт результатов — остальные не ждут его.
public enum CatalogSearch {
    public struct Source: Sendable {
        public let catalog: OPDSCatalog
        public let client: OPDSClient

        public init(catalog: OPDSCatalog, client: OPDSClient) {
            self.catalog = catalog
            self.client = client
        }
    }

    public struct Result: Sendable, Identifiable {
        public let catalog: OPDSCatalog
        public let entry: OPDSEntry
        public var id: String { "\(catalog.id.uuidString)|\(entry.id)" }
    }

    public struct Outcome: Sendable {
        public var results: [Result] = []
        /// Каталоги, где поиск не удался, — с причиной.
        public var failures: [(catalog: String, message: String)] = []
        /// Каталоги без поиска.
        public var unsearchable: [String] = []
    }

    /// Все каталоги параллельно. Если по «название фамилия» каталог ничего не
    /// нашёл, пробуем одно название: многие ищут только по нему.
    public static func search(_ sources: [Source], query: String, fallback: String? = nil) async -> Outcome {
        await withTaskGroup(of: Outcome.self) { group in
            for source in sources {
                group.addTask { await search(source, query: query, fallback: fallback) }
            }
            var total = Outcome()
            for await part in group {
                total.results += part.results
                total.failures += part.failures
                total.unsearchable += part.unsearchable
            }
            return total
        }
    }

    static func search(_ source: Source, query: String, fallback: String?) async -> Outcome {
        var outcome = Outcome()
        do {
            let root = try await source.client.feed(at: source.catalog.url)
            guard let search = root.search else {
                outcome.unsearchable.append(source.catalog.title)
                return outcome
            }
            for text in [query, fallback].compactMap({ $0 }).filter({ !$0.isEmpty }) {
                guard let url = try await source.client.searchURL(for: search, query: text, feedURL: source.catalog.url) else { break }
                let books = try await booksInResults(url, client: source.client)
                outcome.results = books.map { Result(catalog: source.catalog, entry: $0) }
                if !books.isEmpty { break }
            }
        } catch {
            outcome.failures.append((source.catalog.title, error.localizedDescription))
        }
        return outcome
    }

    /// Выдача поиска: книги сразу или разделы «книги / авторы / серии» (так у
    /// Флибусты) — тогда заходим в раздел книг. `resolving` > 0: выдача — одни ссылки
    /// на карточки книг (так у Project Gutenberg: «War and Peace» ведёт на фид книги, где
    /// уже ссылки на файлы) — открываем первые `resolving` ссылок по одной и берём из
    /// каждой книгу. Разделы «Авторы», «Темы» книг не дают и пропускаются.
    static func booksInResults(_ url: URL, client: some CatalogTransport, resolving: Int = 0) async throws -> [OPDSEntry] {
        let feed = try await client.feed(at: url)
        let books = feed.entries.filter(\.isBook)
        if !books.isEmpty { return Array(books.prefix(30)) }
        let section = feed.entries.first { entry in
            guard entry.navigationURL != nil else { return false }
            let title = entry.title.lowercased()
            // Раздел — короткая подпись («Поиск книг», «Books»), а не книга с «Book 01» в названии.
            guard title.split(whereSeparator: \.isWhitespace).count <= 3 else { return false }
            return title.contains("книг") || title.contains("book") || title.contains("title")
        }
        if let target = section?.navigationURL {
            return Array(try await client.feed(at: target).entries.filter(\.isBook).prefix(30))
        }
        guard resolving > 0 else { return [] }
        var resolved: [OPDSEntry] = []
        for link in feed.entries.compactMap(\.navigationURL).prefix(resolving) {
            try Task.checkCancellation()
            guard let card = try? await client.feed(at: link), let book = card.entries.first(where: \.isBook) else { continue }
            if !resolved.contains(where: { $0.id == book.id }) { resolved.append(book) }
        }
        return resolved
    }
}
