import Foundation
import MBookDomain
import MBookTypeset

/// Совпадение в тексте книги: место, по которому читалка откроется, и фрагмент
/// для списка с подсветкой всех слов запроса.
public struct LibraryTextHit: Sendable, Hashable, Identifiable {
    public let spineIndex: Int
    /// Смещение первого совпадения в тексте главы без переносов — как у `ReadingLocator`.
    public let characterOffset: Int
    public let length: Int
    /// Найденное слово как в книге («Наташу»): по нему просмотрщики DjVu и PDF
    /// подсвечивают место на странице.
    public let matchedText: String
    public let snippet: String
    public let highlights: [NSRange]

    public var id: String { "\(spineIndex):\(characterOffset)" }

    /// То же место для читалки: переход и подсветка — как у поиска внутри книги.
    public var searchHit: SearchHit {
        SearchHit(spineIndex: spineIndex, characterOffset: characterOffset, length: length, snippet: snippet,
                  highlight: highlights.first ?? NSRange(location: 0, length: 0))
    }
}

/// Книга в выдаче: сколько в ней мест с совпадениями и первые из них.
public struct LibraryTextResult: Sendable, Identifiable {
    public let bookID: UUID
    /// Фрагментов (абзацев), где встретились все слова запроса.
    public let count: Int
    public let hits: [LibraryTextHit]
    public var id: UUID { bookID }
}

/// Полнотекстовый индекс библиотеки: SQLite FTS5 из системного libsqlite3 (ADR-051).
/// Лежит в Caches — расходный: пропал или не открылся — строится заново.
///
/// Строка индекса — абзац главы (`TextChunk`). rowid = номер книги << 32 | номер
/// куска: книга — непрерывный диапазон rowid, и по нему FTS5 и отбирает, и удаляет
/// без полного прохода. Сам текст хранится в обычной таблице `chunk` (FTS5 с
/// внешним содержимым), а в индекс уходит свёрнутый: «ё» → «е» — `unicode61` её
/// не сворачивает.
public actor LibraryTextIndex {
    /// Версия извлечения текста: сменилась (другая вёрстка текста, другие куски) —
    /// книги переиндексируются сами. 2 — FB2 режется на главы по вложенным
    /// секциям (ADR-061): номера глав у мест в индексе стали другими.
    public static let extractorVersion = 2
    /// Версия схемы базы: сменилась — база пересоздаётся целиком.
    static let schemaVersion: Int32 = 1

    public enum Status: Int, Sendable {
        /// Индексация начата и прервана: продолжится с `nextSpine`.
        case partial = 0
        case done = 1
        /// Комикс, аудиокнига, книга-макет — текста для поиска нет и не будет.
        case skipped = 2
        /// Текстового слоя нет: скан PDF, DjVu без скрытого текста.
        case noText = 3
    }

    public struct BookState: Sendable, Equatable {
        public let bookID: UUID
        public let contentHash: String
        public let version: Int
        public let status: Status
        public let nextSpine: Int
        public let spineCount: Int
        public let characters: Int
    }

    public struct Statistics: Sendable, Equatable {
        public var books = 0
        public var searchable = 0
        public var chunks = 0
        public var characters = 0
        public var fileSize = 0

        public init() {}
    }

    public let url: URL
    private var database: SQLiteDatabase?
    /// Следующий номер куска по книгам, чтобы не спрашивать базу на каждую главу.
    private var nextChunk: [Int64: Int64] = [:]

    public init(url: URL? = nil) {
        self.url = url ?? Self.defaultURL()
    }

    /// Caches/MBook/fulltext.sqlite: система может его стереть — не беда.
    public static func defaultURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("MBook/fulltext.sqlite")
    }

    // MARK: - База

    private func db() throws -> SQLiteDatabase {
        if let database { return database }
        do {
            let opened = try open()
            database = opened
            return opened
        } catch {
            // Битый файл или чужая схема — индекс расходный, строим заново.
            remove()
            let opened = try open()
            database = opened
            return opened
        }
    }

    private func open() throws -> SQLiteDatabase {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try SQLiteDatabase(url: url)
        var version: Int32 = 0
        try db.rows("PRAGMA user_version") { version = Int32($0.int(0)) }
        if version != Self.schemaVersion {
            guard version == 0 else { throw SQLiteDatabase.Failure(message: "схема индекса \(version)") }
            try db.execute("PRAGMA journal_mode=WAL")
            try db.transaction {
                try db.execute("""
                CREATE TABLE book(
                    key INTEGER PRIMARY KEY,
                    id TEXT NOT NULL UNIQUE,
                    hash TEXT NOT NULL,
                    version INTEGER NOT NULL,
                    status INTEGER NOT NULL,
                    next_spine INTEGER NOT NULL,
                    spines INTEGER NOT NULL,
                    chars INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE chunk(id INTEGER PRIMARY KEY, spine INTEGER NOT NULL, start INTEGER NOT NULL, text TEXT NOT NULL);
                CREATE VIRTUAL TABLE chunk_fts USING fts5(
                    text, content='chunk', content_rowid='id', tokenize='unicode61 remove_diacritics 2'
                );
                PRAGMA user_version = \(Self.schemaVersion);
                """)
            }
        }
        try db.execute("PRAGMA synchronous=NORMAL")
        return db
    }

    private func remove() {
        database = nil
        nextChunk = [:]
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    /// Стереть индекс целиком (настройки, тесты).
    public func reset() {
        remove()
    }

    // MARK: - Состояние книг

    public func states() -> [UUID: BookState] {
        var result: [UUID: BookState] = [:]
        try? db().rows("SELECT id, hash, version, status, next_spine, spines, chars FROM book") { row in
            guard let state = Self.state(row) else { return }
            result[state.bookID] = state
        }
        return result
    }

    public func state(of bookID: UUID) -> BookState? {
        var result: BookState?
        try? db().rows("SELECT id, hash, version, status, next_spine, spines, chars FROM book WHERE id = ?",
                       [.text(bookID.uuidString)]) { result = Self.state($0) }
        return result
    }

    private static func state(_ row: Statement) -> BookState? {
        guard let id = UUID(uuidString: row.text(0)) else { return nil }
        return BookState(
            bookID: id, contentHash: row.text(1), version: Int(row.int(2)),
            status: Status(rawValue: Int(row.int(3))) ?? .partial,
            nextSpine: Int(row.int(4)), spineCount: Int(row.int(5)), characters: Int(row.int(6))
        )
    }

    private func key(of bookID: UUID) throws -> Int64? {
        var key: Int64?
        try db().rows("SELECT key FROM book WHERE id = ?", [.text(bookID.uuidString)]) { key = $0.int(0) }
        return key
    }

    /// Начать книгу заново: прежний текст (другой файл, другая версия) стирается.
    public func begin(bookID: UUID, contentHash: String, spineCount: Int) throws {
        let db = try db()
        try db.transaction {
            if let key = try key(of: bookID) {
                try deleteChunks(key: key, in: db)
                try db.run("UPDATE book SET hash = ?, version = ?, status = ?, next_spine = 0, spines = ?, chars = 0 WHERE key = ?",
                           [.text(contentHash), .int(Int64(Self.extractorVersion)), .int(Int64(Status.partial.rawValue)),
                            .int(Int64(spineCount)), .int(key)])
            } else {
                try db.run("INSERT INTO book(id, hash, version, status, next_spine, spines) VALUES (?, ?, ?, ?, 0, ?)",
                           [.text(bookID.uuidString), .text(contentHash), .int(Int64(Self.extractorVersion)),
                            .int(Int64(Status.partial.rawValue)), .int(Int64(spineCount))])
            }
        }
    }

    /// Глава в индекс — одной транзакцией вместе с отметкой, откуда продолжать:
    /// прерванная индексация не теряет и не дублирует главы.
    public func add(bookID: UUID, spineIndex: Int, chunks: [TextChunk]) throws {
        let db = try db()
        guard let key = try key(of: bookID) else { return }
        var next = try nextChunk[key] ?? firstFreeChunk(key: key, in: db)
        var characters = 0
        try db.transaction {
            let content = try db.prepare("INSERT INTO chunk(id, spine, start, text) VALUES (?, ?, ?, ?)")
            let index = try db.prepare("INSERT INTO chunk_fts(rowid, text) VALUES (?, ?)")
            for chunk in chunks {
                let rowid = key << 32 | next
                try content.bind([.int(rowid), .int(Int64(spineIndex)), .int(Int64(chunk.start)), .text(chunk.text)])
                _ = try content.step()
                try index.bind([.int(rowid), .text(SearchFolding.indexText(chunk.text))])
                _ = try index.step()
                next += 1
                characters += (chunk.text as NSString).length
            }
            try db.run("UPDATE book SET next_spine = ?, chars = chars + ? WHERE key = ?",
                       [.int(Int64(spineIndex + 1)), .int(Int64(characters)), .int(key)])
        }
        nextChunk[key] = next
    }

    public func finish(bookID: UUID, status: Status) throws {
        try db().run("UPDATE book SET status = ? WHERE id = ?", [.int(Int64(status.rawValue)), .text(bookID.uuidString)])
    }

    /// Книга без текста (комикс, аудио) — запись без кусков, чтобы не проверять её снова.
    public func markSkipped(bookID: UUID, contentHash: String) throws {
        try begin(bookID: bookID, contentHash: contentHash, spineCount: 0)
        try finish(bookID: bookID, status: .skipped)
    }

    /// Книгу удалили с полки — из индекса тоже.
    public func remove(bookID: UUID) throws {
        let db = try db()
        guard let key = try key(of: bookID) else { return }
        try db.transaction {
            try deleteChunks(key: key, in: db)
            try db.run("DELETE FROM book WHERE key = ?", [.int(key)])
        }
    }

    private func firstFreeChunk(key: Int64, in db: SQLiteDatabase) throws -> Int64 {
        var maximum: Int64?
        try db.rows("SELECT max(id) FROM chunk WHERE id BETWEEN ? AND ?", [.int(key << 32), .int(key << 32 | 0xFFFF_FFFF)]) { row in
            let value = row.int(0)
            if value > 0 { maximum = value & 0xFFFF_FFFF }
        }
        return (maximum ?? -1) + 1
    }

    /// Внешнее содержимое: FTS5 не знает, что было в индексе, — удаляем тем же
    /// свёрнутым текстом, каким добавляли.
    private func deleteChunks(key: Int64, in db: SQLiteDatabase) throws {
        let range: [SQLiteDatabase.Value] = [.int(key << 32), .int(key << 32 | 0xFFFF_FFFF)]
        let delete = try db.prepare("INSERT INTO chunk_fts(chunk_fts, rowid, text) VALUES ('delete', ?, ?)")
        try db.rows("SELECT id, text FROM chunk WHERE id BETWEEN ? AND ?", range) { row in
            try? delete.bind([.int(row.int(0)), .text(SearchFolding.indexText(row.text(1)))])
            _ = try? delete.step()
        }
        try db.run("DELETE FROM chunk WHERE id BETWEEN ? AND ?", range)
        nextChunk[key] = nil
    }

    public func statistics() -> Statistics {
        var result = Statistics()
        try? db().rows("SELECT count(*), sum(status = 1), sum(chars) FROM book") { row in
            result.books = Int(row.int(0))
            result.searchable = Int(row.int(1))
            result.characters = Int(row.int(2))
        }
        try? db().rows("SELECT count(*) FROM chunk") { result.chunks = Int($0.int(0)) }
        for suffix in ["", "-wal"] {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path + suffix)
            result.fileSize += attributes?[.size] as? Int ?? 0
        }
        return result
    }

    // MARK: - Поиск

    /// Книги с совпадениями: сколько мест в каждой и первые `hitsPerBook` из них.
    /// Порядок — по числу мест, книги с поровну — как в индексе.
    public func search(_ query: LibraryQuery, hitsPerBook: Int = 3, bookLimit: Int = 200) -> [LibraryTextResult] {
        guard !query.isEmpty, let db = try? db() else { return [] }
        var counts: [(key: Int64, count: Int)] = []
        do {
            try db.rows("SELECT rowid >> 32 AS k, count(*) FROM chunk_fts WHERE chunk_fts MATCH ? GROUP BY k",
                        [.text(query.matchExpression)]) { row in
                counts.append((row.int(0), Int(row.int(1))))
            }
        } catch {
            return []
        }
        var ids: [Int64: UUID] = [:]
        try? db.rows("SELECT key, id FROM book") { row in ids[row.int(0)] = UUID(uuidString: row.text(1)) }
        return counts
            .sorted { ($0.count, -$0.key) > ($1.count, -$1.key) }
            .prefix(bookLimit)
            .compactMap { entry in
                guard let id = ids[entry.key] else { return nil }
                return LibraryTextResult(bookID: id, count: entry.count,
                                         hits: hits(key: entry.key, query: query, limit: hitsPerBook, in: db))
            }
    }

    /// Только книги с совпадениями, без мест и отрывков — для умных полок (ADR-082).
    public func bookIDs(_ query: LibraryQuery) -> Set<UUID> {
        guard !query.isEmpty, let db = try? db() else { return [] }
        var keys: Set<Int64> = []
        do {
            try db.rows("SELECT DISTINCT rowid >> 32 FROM chunk_fts WHERE chunk_fts MATCH ?",
                        [.text(query.matchExpression)]) { row in keys.insert(row.int(0)) }
        } catch {
            return []
        }
        var result: Set<UUID> = []
        try? db.rows("SELECT key, id FROM book") { row in
            if keys.contains(row.int(0)), let id = UUID(uuidString: row.text(1)) { result.insert(id) }
        }
        return result
    }

    /// Куски, где может быть фрагмент бумажной страницы (ADR-097): любое из слов,
    /// лучшие по BM25 первыми, с `radius` соседними кусками той же главы с каждой
    /// стороны — страница бумажной книги длиннее абзаца. Пересекающиеся куски
    /// одной главы склеиваются в один.
    public func paperPassages(stems: [String], bookID: UUID? = nil, limit: Int = 30, radius: Int64 = 2) -> [PaperPassage] {
        let words = stems.filter { !$0.isEmpty && $0.unicodeScalars.allSatisfy(SearchFolding.isWordScalar) }
        guard !words.isEmpty, let db = try? db() else { return [] }
        let expression = words.map { "\"\($0)\"*" }.joined(separator: " OR ")
        var sql = "SELECT rowid FROM chunk_fts WHERE chunk_fts MATCH ?"
        var arguments: [SQLiteDatabase.Value] = [.text(expression)]
        if let bookID {
            guard let key = try? key(of: bookID) else { return [] }
            sql += " AND rowid BETWEEN ? AND ?"
            arguments += [.int(key << 32), .int(key << 32 | 0xFFFF_FFFF)]
        }
        sql += " ORDER BY rank LIMIT ?"
        arguments.append(.int(Int64(limit)))
        var centers: [Int64] = []
        do {
            try db.rows(sql, arguments) { centers.append($0.int(0)) }
        } catch {
            return []
        }
        guard !centers.isEmpty else { return [] }
        var ids: [Int64: UUID] = [:]
        try? db.rows("SELECT key, id FROM book") { row in ids[row.int(0)] = UUID(uuidString: row.text(1)) }

        // Диапазоны rowid вокруг найденного, слитые там, где касаются.
        var ranges: [ClosedRange<Int64>] = []
        for center in centers.sorted() {
            let low = max(center - radius, center & ~0xFFFF_FFFF)
            let range = low...(center + radius)
            if let last = ranges.last, last.overlaps(range) || last.upperBound + 1 == range.lowerBound, last.lowerBound >> 32 == center >> 32 {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                ranges.append(range)
            }
        }
        let rank = Dictionary(centers.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var passages: [(order: Int, passage: PaperPassage)] = []
        for range in ranges {
            guard let book = ids[range.lowerBound >> 32] else { continue }
            var rows: [(id: Int64, spine: Int, chunk: TextChunk)] = []
            try? db.rows("SELECT id, spine, start, text FROM chunk WHERE id BETWEEN ? AND ? ORDER BY id",
                         [.int(range.lowerBound), .int(range.upperBound)]) { row in
                rows.append((row.int(0), Int(row.int(1)), TextChunk(start: Int(row.int(2)), text: row.text(3))))
            }
            // Глава у соседей может быть другой — куски режутся по главам.
            for (spine, group) in Dictionary(grouping: rows, by: \.spine) {
                let order = group.compactMap { rank[$0.id] }.min()
                guard let order else { continue }
                passages.append((order, PaperPassage(bookID: book, spineIndex: spine, segments: group.map(\.chunk))))
            }
        }
        return passages.sorted { $0.order < $1.order }.map(\.passage)
    }

    /// Места в одной книге по порядку чтения — «Показать все» в выдаче.
    public func hits(bookID: UUID, query: LibraryQuery, limit: Int = 200) -> [LibraryTextHit] {
        guard !query.isEmpty, let db = try? db(), let key = try? key(of: bookID) else { return [] }
        return hits(key: key, query: query, limit: limit, in: db)
    }

    private func hits(key: Int64, query: LibraryQuery, limit: Int, in db: SQLiteDatabase) -> [LibraryTextHit] {
        var result: [LibraryTextHit] = []
        try? db.rows("""
            SELECT c.spine, c.start, c.text FROM chunk_fts JOIN chunk c ON c.id = chunk_fts.rowid
            WHERE chunk_fts MATCH ? AND chunk_fts.rowid BETWEEN ? AND ? ORDER BY chunk_fts.rowid LIMIT ?
            """, [.text(query.matchExpression), .int(key << 32), .int(key << 32 | 0xFFFF_FFFF), .int(Int64(limit))]) { row in
            let text = row.text(2)
            let matches = query.matches(in: text)
            guard let first = matches.first else { return }
            let snippet = SearchSnippet.make(text: text, around: first, highlights: matches)
            result.append(LibraryTextHit(
                spineIndex: Int(row.int(0)), characterOffset: Int(row.int(1)) + first.location, length: first.length,
                matchedText: (text as NSString).substring(with: first), snippet: snippet.text, highlights: snippet.highlights
            ))
        }
        return result
    }
}
