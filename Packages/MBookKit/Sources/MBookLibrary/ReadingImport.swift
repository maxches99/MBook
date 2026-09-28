import Foundation

/// Сервис, чью историю чтения переносим.
public enum ReadingService: String, Sendable, CaseIterable, Codable {
    case goodreads, storyGraph, liveLib

    public var title: String {
        switch self {
        case .goodreads: "Goodreads"
        case .storyGraph: "StoryGraph"
        case .liveLib: "LiveLib"
        }
    }
}

/// Книга из экспорта — уже в понятиях MBook: статус, дата, оценка 1–5.
public struct ImportedBook: Sendable, Hashable, Identifiable {
    public enum Status: String, Sendable, Hashable {
        case read, toRead, reading, didNotFinish
    }

    /// Ключ строки: сервис и его id книги (или ссылка, ISBN, название с автором).
    /// По нему повторный импорт узнаёт то, что уже переносили.
    public let id: String
    public var title: String
    public var authors: [String]
    public var isbn: String?
    public var status: Status
    public var finishedAt: Date?
    public var addedAt: Date?
    /// Оценка в шкале MBook (1–5), переведённая из шкалы сервиса.
    public var rating: Int?
    public var review: String?
    /// Прочие полки и теги: «любимое», «фантастика», «перечитать».
    public var shelves: [String]
    public var link: URL?

    public var matchKey: BookMatching.Key { BookMatching.Key(title: title, authors: authors, isbn: isbn) }
}

/// Файл экспорта: чей он и что в нём.
public struct ReadingExport: Sendable {
    public enum ParseError: LocalizedError, Equatable {
        case unknownFormat
        case empty

        public var errorDescription: String? {
            switch self {
            case .unknownFormat:
                String(localized: "Это не похоже на экспорт Goodreads, StoryGraph или LiveLib: нет колонок с названием и автором.")
            case .empty:
                String(localized: "В файле нет ни одной книги.")
            }
        }
    }

    public let service: ReadingService
    public let books: [ImportedBook]

    /// Сервис — по заголовку таблицы. Имя файла нужно LiveLib: выгрузка
    /// livelib-backup делается по одной странице («прочитал», «хочу прочитать»),
    /// и статус книги есть только в имени файла.
    public static func parse(_ data: Data, fileName: String? = nil) throws -> ReadingExport {
        let table = CSVTable(data: data)
        let names = Set(table.header.map { $0.lowercased() })
        let service: ReadingService
        if names.contains("read status") || names.contains("star rating") || names.contains("isbn/uid") {
            service = .storyGraph
        } else if names.contains("title"), names.contains("author") || names.contains("authors") {
            service = .goodreads
        } else if !names.isDisjoint(with: ["название", "наименование"]) {
            service = .liveLib
        } else {
            throw ParseError.unknownFormat
        }
        let books: [ImportedBook] = switch service {
        case .goodreads: goodreads(table, fileName: fileName)
        case .storyGraph: storyGraph(table)
        case .liveLib: liveLib(table, fileName: fileName)
        }
        guard !books.isEmpty else { throw ParseError.empty }
        return ReadingExport(service: service, books: books)
    }

    // MARK: - Goodreads

    /// Колонки: Book Id, Title, Author, Additional Authors, ISBN, ISBN13, My Rating,
    /// Date Read, Date Added, Bookshelves, Exclusive Shelf, My Review… Оценка 0 —
    /// «не оценена». Название с серией в скобках: «Title (Series, #1)».
    /// Тот же формат отдаёт livelib-backup «для импорта в Goodreads» — там вместо
    /// Exclusive Shelf колонка Shelves, а дата — первое число месяца.
    static func goodreads(_ table: CSVTable, fileName: String?) -> [ImportedBook] {
        let exclusive: Set<String> = ["read", "to-read", "currently-reading", "unread"]
        return table.rows.compactMap { row in
            guard let title = table.value(row, "Title") else { return nil }
            let authors = splitNames(table.value(row, "Author", "Authors")) + splitNames(table.value(row, "Additional Authors"))
            let shelf = (table.value(row, "Exclusive Shelf") ?? table.value(row, "Shelves")?.split(separator: ",").first.map(String.init))?
                .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            let dateRead = date(table.value(row, "Date Read"))
            let readCount = table.value(row, "Read Count").flatMap(Int.init) ?? 0
            let status: ImportedBook.Status = switch shelf {
            case "to-read": .toRead
            case "currently-reading": .reading
            case "unread", "did-not-finish", "dnf": .didNotFinish
            case "read": .read
            default: dateRead != nil || readCount > 0 ? .read : .toRead
            }
            let shelves = (table.value(row, "Bookshelves") ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !exclusive.contains($0.lowercased()) }
            let isbn = [table.value(row, "ISBN13"), table.value(row, "ISBN")].compactMap { $0.flatMap(BookMatching.normalizedISBN) }.first
            let id = table.value(row, "Book Id").map { "goodreads:\($0)" }
                ?? "goodreads:" + (isbn ?? BookMatching.Key(title: title, authors: authors).identity)
            return ImportedBook(
                id: id, title: title, authors: authors, isbn: isbn, status: status,
                finishedAt: status == .read ? dateRead : nil,
                addedAt: date(table.value(row, "Date Added")),
                rating: rating(table.value(row, "My Rating")),
                review: plainReview(table.value(row, "My Review")),
                shelves: shelves, link: nil
            )
        }
    }

    // MARK: - StoryGraph

    /// Колонки: Title, Authors, Contributors, ISBN/UID, Format, Read Status,
    /// Date Added, Last Date Read, Dates Read, Read Count, Moods, Pace…, Star Rating,
    /// Review, Content Warnings, Tags, Owned?. Оценка — с четвертями (3.75).
    /// «Dates Read» — «2023/01/20-2023/02/01», несколько прочтений через запятую.
    static func storyGraph(_ table: CSVTable) -> [ImportedBook] {
        table.rows.compactMap { row in
            guard let title = table.value(row, "Title") else { return nil }
            let authors = splitNames(table.value(row, "Authors", "Author"))
            let status: ImportedBook.Status = switch table.value(row, "Read Status")?.lowercased() ?? "" {
            case "read": .read
            case "currently-reading": .reading
            case "did-not-finish", "paused": .didNotFinish
            default: .toRead
            }
            // Последнее прочтение: «Last Date Read», иначе конец последнего диапазона.
            let lastRange = table.value(row, "Dates Read")?.split(separator: ",").last
                .map { $0.split(separator: "-").last.map(String.init) ?? String($0) }
            let finished = date(table.value(row, "Last Date Read")) ?? date(lastRange?.trimmingCharacters(in: .whitespaces))
            let uid = table.value(row, "ISBN/UID")
            let isbn = uid.flatMap(BookMatching.normalizedISBN)
            var shelves = (table.value(row, "Tags") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if status == .didNotFinish { shelves.append(String(localized: "Не дочитано")) }
            return ImportedBook(
                id: "storygraph:" + (uid ?? BookMatching.Key(title: title, authors: authors).identity),
                title: title, authors: authors, isbn: isbn, status: status,
                finishedAt: status == .read ? finished : nil,
                addedAt: date(table.value(row, "Date Added")),
                rating: rating(table.value(row, "Star Rating")),
                review: plainReview(table.value(row, "Review")),
                shelves: shelves, link: nil
            )
        }
    }

    // MARK: - LiveLib

    /// Своего экспорта у LiveLib нет — выгружают сторонними сервисами:
    /// livelib-backup (chimildic): «Название;Автор;Дата прочтения;Моя оценка;ISBN…»,
    /// разделитель «;», дата — «Декабрь 2025 г.»; livelib-backup (pplevar): через
    /// табуляцию «Наименование, Автор(ы), Статус (read/reading/wish), Моя оценка,
    /// Дата прочтения, Ссылка на книгу». Пересохранённый в Excel файл приходит в
    /// Windows-1251 — кодировку разбирает `CSVTable`. Оценки — с половинками.
    static func liveLib(_ table: CSVTable, fileName: String?) -> [ImportedBook] {
        let pageStatus = fileName.flatMap(liveLibStatus(fileName:))
        return table.rows.compactMap { row in
            guard let title = table.value(row, "Название", "Наименование") else { return nil }
            let authors = splitNames(table.value(row, "Автор", "Автор(ы)", "Авторы"))
            let statusText = table.value(row, "Статус")?.lowercased() ?? ""
            let finished = date(table.value(row, "Дата прочтения"))
            let status: ImportedBook.Status = switch statusText {
            case "read", "прочитал", "прочитано", "прочитана": .read
            case "wish", "хочу прочитать": .toRead
            case "reading", "читаю", "читаю сейчас": .reading
            case "unread", "не дочитал", "не дочитано": .didNotFinish
            // Без статуса и подсказки в имени файла — страница «Прочитал», её выгружают чаще всего.
            default: pageStatus ?? .read
            }
            let isbn = table.value(row, "ISBN")?.split(separator: ",").lazy.compactMap { BookMatching.normalizedISBN(String($0)) }.first
            let link = table.value(row, "Ссылка на книгу").flatMap(URL.init(string:))
            var shelves: [String] = []
            if status == .didNotFinish { shelves.append(String(localized: "Не дочитано")) }
            return ImportedBook(
                id: "livelib:" + (link?.absoluteString ?? isbn ?? BookMatching.Key(title: title, authors: authors).identity),
                title: title, authors: authors, isbn: isbn, status: status,
                finishedAt: status == .read ? finished : nil, addedAt: nil,
                rating: rating(table.value(row, "Моя оценка")),
                review: plainReview(table.value(row, "Рецензия", "Отзыв")),
                shelves: shelves, link: link
            )
        }
    }

    /// «livelib-maria-wish-28.09.2026.csv» → «хочу прочитать».
    static func liveLibStatus(fileName: String) -> ImportedBook.Status? {
        let parts = Set(fileName.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        if parts.contains("wish") { return .toRead }
        if parts.contains("reading") { return .reading }
        if parts.contains("unread") { return .didNotFinish }
        if parts.contains("read") { return .read }
        return nil
    }

    // MARK: - Поля

    /// Авторы через запятую или «&». «Herbert, Frank» — один автор (фамилия,
    /// имя), это видно по одному слову до запятой и одному-двум после.
    static func splitNames(_ text: String?) -> [String] {
        guard let text else { return [] }
        let parts = text.components(separatedBy: CharacterSet(charactersIn: ",&"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if parts.count == 2, !parts[0].contains(" "), parts[1].split(separator: " ").count <= 2, text.contains(",") {
            return ["\(parts[1]) \(parts[0])"]
        }
        return parts
    }

    /// Оценка сервиса → 1–5 MBook. Goodreads — целые 1–5 (0 — нет оценки),
    /// StoryGraph — с четвертями, LiveLib — с половинками: округляем до целых,
    /// половинки вверх. Число больше 5 — десятибалльная шкала.
    static func rating(_ text: String?) -> Int? {
        guard let text, let value = Double(text.replacingOccurrences(of: ",", with: ".")), value > 0 else { return nil }
        let five = value > 5 ? value / 2 : value
        return min(max(Int(five.rounded(.toNearestOrAwayFromZero)), 1), 5)
    }

    /// Отзыв Goodreads — с `<br/>` и тегами: переводы строк оставляем, теги прочь.
    static func plainReview(_ text: String?) -> String? {
        guard let text else { return nil }
        let plain = text
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? nil : plain
    }

    private static let dateFormats = ["yyyy/MM/dd", "yyyy-MM-dd", "dd.MM.yyyy", "yyyy/MM/dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy/MM", "yyyy-MM"]

    /// Дата прочтения — полдень того дня по местному времени: в другом часовом
    /// поясе она не съедет на соседний день (и год). «Декабрь 2025 г.» (LiveLib) —
    /// первое число месяца.
    static func date(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        for format in dateFormats {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) {
                return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date)
            }
        }
        // «Декабрь 2025 г.», «декабря 2025»
        let stems = ["янв", "фев", "мар", "апр", "ма", "июн", "июл", "авг", "сен", "окт", "ноя", "дек"]
        let lower = text.lowercased()
        guard let match = lower.range(of: #"^(\p{L}+)\s+(\d{4})"#, options: .regularExpression) else { return nil }
        let parts = lower[match].split(separator: " ")
        guard parts.count == 2, let year = Int(parts[1]),
              let month = stems.firstIndex(where: { parts[0].hasPrefix($0) }) else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month + 1, day: 1, hour: 12))
    }
}

// MARK: - План импорта

/// Что сделает импорт — для экрана предпросмотра. Считается заново при каждом
/// открытии файла, поэтому повторный импорт того же файла показывает «уже
/// перенесено» и ничего не меняет.
public struct ReadingImportPlan: Sendable {
    public enum Field: String, Sendable, Hashable {
        case finished, rating, review
    }

    /// Поле книги полки, которое импорт заполнит или предложит заменить.
    public struct Change: Sendable, Hashable, Identifiable {
        public let bookID: UUID
        public let field: Field
        /// Было в MBook — для конфликта; пусто — поле не заполнено.
        public let current: String?
        public let incoming: String
        public var id: String { "\(bookID.uuidString)|\(field.rawValue)" }
        public var isConflict: Bool { current != nil }
    }

    public struct Match: Sendable, Hashable, Identifiable {
        public let imported: ImportedBook
        public let book: BookRecord
        public let changes: [Change]
        public var id: String { imported.id }
    }

    public let service: ReadingService
    public let matched: [Match]
    /// Новые записи «Хочу прочитать» и истории.
    public let wishlist: [WishlistItem]
    public let history: [ReadingHistoryEntry]
    /// Уже перенесено раньше или уже есть — повтор ничего не добавит.
    public let alreadyKnown: Int
    /// Не пригодилось: брошенные книги без файла и то, что удалили после прошлого импорта.
    public let skipped: [ImportedBook]
    /// Прочие полки и теги → книги полки, попавшие на них.
    public let shelves: [String: [UUID]]

    /// Заполнить пустое — без спроса.
    public var fills: [Change] { matched.flatMap(\.changes).filter { !$0.isConflict } }
    /// Заменить заполненное — только если попросят.
    public var conflicts: [Change] { matched.flatMap(\.changes).filter(\.isConflict) }
    public var isEmpty: Bool { fills.isEmpty && conflicts.isEmpty && wishlist.isEmpty && history.isEmpty }
}

public enum ReadingImporter {
    public static func plan(
        _ export: ReadingExport,
        books: [BookRecord],
        wishlist: [WishlistItem],
        deletedWishlist: [UUID: Date] = [:],
        history: [ReadingHistoryEntry],
        deletedHistory: [UUID: Date] = [:],
        now: Date = Date()
    ) -> ReadingImportPlan {
        let bookKeys = books.map { (book: $0, key: BookMatching.key($0)) }
        let wishKeys = wishlist.map(\.matchKey)
        let historyKeys = history.map(\.matchKey)
        let knownWish = Set(wishlist.map(\.id))
        let knownHistory = Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var matched: [ReadingImportPlan.Match] = []
        var newWishlist: [WishlistItem] = []
        var newHistory: [ReadingHistoryEntry] = []
        var known = 0
        var skipped: [ImportedBook] = []
        var shelves: [String: [UUID]] = [:]
        var seenBooks: Set<UUID> = []
        var seenRows: Set<String> = []

        for item in export.books {
            // Одна и та же строка дважды в файле — считаем один раз.
            guard seenRows.insert(item.id).inserted else { continue }
            let key = item.matchKey
            if let match = bookKeys.first(where: { BookMatching.matches(key, $0.key) })?.book {
                for shelf in item.shelves where !(shelves[shelf]?.contains(match.id) ?? false) {
                    shelves[shelf, default: []].append(match.id)
                }
                guard seenBooks.insert(match.id).inserted else { continue }
                matched.append(.init(imported: item, book: match, changes: changes(item, match)))
                continue
            }
            let id = BookMatching.stableID(item.id)
            switch item.status {
            case .toRead, .reading:
                if knownWish.contains(id) || wishKeys.contains(where: { BookMatching.matches(key, $0) })
                    || newWishlist.contains(where: { BookMatching.matches(key, $0.matchKey) }) {
                    known += 1
                } else if deletedWishlist[id] != nil {
                    skipped.append(item)
                } else {
                    var wish = WishlistItem(
                        id: id, title: BookMatching.titleWithoutSeries(item.title), authors: item.authors, isbn: item.isbn,
                        recommendedBy: export.service.title, link: item.link, addedAt: item.addedAt ?? now
                    )
                    if item.status == .reading { wish.note = String(localized: "Читаю в \(export.service.title)") }
                    newWishlist.append(wish)
                }
            case .read:
                if let existing = knownHistory[id] {
                    let updated = historyEntry(item, id: id, service: export.service, now: now, existing: existing)
                    if updated == existing { known += 1 } else { newHistory.append(updated) }
                } else if historyKeys.contains(where: { BookMatching.matches(key, $0) })
                            || newHistory.contains(where: { BookMatching.matches(key, $0.matchKey) }) {
                    // Та же книга уже пришла из другого сервиса — дважды её в году не считаем.
                    known += 1
                } else if deletedHistory[id] != nil {
                    skipped.append(item)
                } else {
                    newHistory.append(historyEntry(item, id: id, service: export.service, now: now, existing: nil))
                }
            case .didNotFinish:
                skipped.append(item)
            }
        }
        return ReadingImportPlan(
            service: export.service, matched: matched, wishlist: newWishlist, history: newHistory,
            alreadyKnown: known, skipped: skipped, shelves: shelves
        )
    }

    /// Что поменяется у книги полки. Пустое заполняется, заполненное иначе — конфликт.
    static func changes(_ item: ImportedBook, _ book: BookRecord) -> [ReadingImportPlan.Change] {
        var result: [ReadingImportPlan.Change] = []
        if item.status == .read {
            let incoming = item.finishedAt.map(dayText) ?? String(localized: "прочитана")
            if let current = book.finishedAt {
                if let date = item.finishedAt, !Calendar.current.isDate(current, inSameDayAs: date) {
                    result.append(.init(bookID: book.id, field: .finished, current: dayText(current), incoming: incoming))
                }
            } else if book.isFinished {
                // Дочитана до конца без отметки — дата из сервиса ничего не затирает.
                if item.finishedAt != nil {
                    result.append(.init(bookID: book.id, field: .finished, current: nil, incoming: incoming))
                }
            } else if book.progression > 0.001 {
                let current = String(localized: "читаю, \(Int((book.progression * 100).rounded())) %")
                result.append(.init(bookID: book.id, field: .finished, current: current, incoming: incoming))
            } else {
                result.append(.init(bookID: book.id, field: .finished, current: nil, incoming: incoming))
            }
        }
        if let rating = item.rating, rating != book.rating {
            result.append(.init(bookID: book.id, field: .rating, current: book.rating.map(stars), incoming: stars(rating)))
        }
        if let review = item.review, review != book.review?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let current = book.review.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            result.append(.init(bookID: book.id, field: .review, current: current, incoming: review))
        }
        return result
    }

    static func historyEntry(_ item: ImportedBook, id: UUID, service: ReadingService, now: Date,
                             existing: ReadingHistoryEntry?) -> ReadingHistoryEntry {
        var entry = existing ?? ReadingHistoryEntry(
            id: id, title: BookMatching.titleWithoutSeries(item.title), authors: item.authors, source: service.title, addedAt: now
        )
        let before = entry
        entry.isbn = item.isbn ?? entry.isbn
        entry.finishedAt = item.finishedAt ?? entry.finishedAt
        entry.rating = item.rating ?? entry.rating
        entry.review = item.review ?? entry.review
        if entry != before || existing == nil { entry.updatedAt = now }
        return entry
    }

    static func dayText(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    static func stars(_ rating: Int) -> String {
        String(repeating: "★", count: rating)
    }
}

// MARK: - Применение

extension LibraryStore {
    public struct ReadingImportReport: Sendable, Equatable {
        public var updatedBooks = 0
        public var wishlist = 0
        public var history = 0
        public var collections = 0
    }

    /// План по текущему состоянию библиотеки.
    public func planReadingImport(_ export: ReadingExport) async -> ReadingImportPlan {
        await load()
        return ReadingImporter.plan(
            export, books: records, wishlist: wishlist(), deletedWishlist: deletedWishlist(),
            history: readingHistory(), deletedHistory: deletedReadingHistory()
        )
    }

    /// Выполнить план. Пустое заполняется всегда, заполненное — только в
    /// конфликтах из `replacing`. Прочие полки — коллекциями, если просят.
    public func applyReadingImport(
        _ plan: ReadingImportPlan, replacing: Set<String> = [], shelvesAsCollections: Bool = false, now: Date = Date()
    ) async throws -> ReadingImportReport {
        await load()
        var report = ReadingImportReport()
        for match in plan.matched {
            let accepted = match.changes.filter { !$0.isConflict || replacing.contains($0.id) }
            guard !accepted.isEmpty, let index = records.firstIndex(where: { $0.id == match.book.id }) else { continue }
            for change in accepted {
                switch change.field {
                case .finished:
                    if let date = match.imported.finishedAt {
                        records[index].finishedAt = date
                    }
                    // Дата неизвестна — прочитана, но ни в какой год не попадает.
                    records[index].progression = max(records[index].progression, 1)
                case .rating:
                    records[index].rating = match.imported.rating
                case .review:
                    records[index].review = match.imported.review
                }
            }
            records[index].reviewUpdatedAt = now
            report.updatedBooks += 1
            notifyChanged(match.book.id)
        }
        if report.updatedBooks > 0 { try save() }

        if !plan.wishlist.isEmpty {
            try addWishlistItems(plan.wishlist)
            report.wishlist = plan.wishlist.count
        }
        if !plan.history.isEmpty {
            try saveReadingHistory(plan.history)
            report.history = plan.history.count
        }
        if shelvesAsCollections {
            let existing = collections()
            for (shelf, ids) in plan.shelves.sorted(by: { $0.key < $1.key }) {
                if let collection = existing.first(where: { $0.name.localizedCaseInsensitiveCompare(shelf) == .orderedSame }) {
                    for id in ids where !collection.bookIDs.contains(id) { try setBook(id, in: collection.id, member: true) }
                } else {
                    try createCollection(named: shelf, with: ids)
                    report.collections += 1
                }
            }
        }
        return report
    }
}
