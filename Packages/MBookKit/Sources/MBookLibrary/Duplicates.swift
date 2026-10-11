import Foundation

extension Notification.Name {
    /// Дубликаты слиты в одну книгу (ADR-077): полке пора перечитаться,
    /// открытой книге — перечитать заметки. userInfo["bookID"] — оставленная.
    public static let libraryDuplicatesResolved = Notification.Name("MBookLibraryDuplicatesResolved")
}

/// Похожие книги: одна и та же вещь в FB2 и EPUB, две редакции фанфика,
/// книга, скачанная дважды из разных мест. Файлы разные — хеши тоже, поэтому
/// сравниваем то, что видит читатель: название и автора, — и то, что книга
/// говорит о себе сама: ISBN, идентификатор из файла, адрес, откуда её скачали.
public enum Duplicates {
    /// Группы одной книги по названию и автору — кандидаты в версии (ADR-048).
    public static func groups(_ books: [BookRecord]) -> [[BookRecord]] {
        candidates(books, identifiers: false)
    }

    /// Группы книг, похожих на одну и ту же (ADR-077): то же название и автор, а с
    /// `identifiers` — ещё тот же файл, ISBN, идентификатор из файла или адрес источника. Пары из
    /// `dismissed` («Не дубликат») не связываются. Книги внутри группы — сначала
    /// недавно открытые; группы — по названию.
    public static func candidates(_ books: [BookRecord], dismissed: Set<DuplicatePair> = [], identifiers: Bool = true) -> [[BookRecord]] {
        var parent = Array(books.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        func link(_ bucket: [Int], _ related: (BookRecord, BookRecord) -> Bool) {
            guard bucket.count > 1 else { return }
            for (n, i) in bucket.enumerated() {
                for j in bucket[(n + 1)...] {
                    let a = books[i], b = books[j]
                    guard a.id != b.id, !dismissed.contains(DuplicatePair(a.id, b.id)), related(a, b) else { continue }
                    parent[root(i)] = root(j)
                }
            }
        }

        let titles = Dictionary(grouping: books.indices) { key(books[$0]) }
        for bucket in titles.values { link(bucket, sameBook) }
        if identifiers {
            // Тот же файл — дубликат при любом названии (бывает, когда два импорта
            // одного файла разминулись, или обновление по ссылке принесло файл, что уже есть).
            for bucket in Dictionary(grouping: books.indices, by: { books[$0].contentHash }).values {
                link(bucket) { _, _ in true }
            }
            func bucketed(_ value: (BookRecord) -> String?) -> [[Int]] {
                var buckets: [String: [Int]] = [:]
                for index in books.indices { if let key = value(books[index]) { buckets[key, default: []].append(index) } }
                return Array(buckets.values)
            }
            for bucket in bucketed({ $0.format.isAudio ? nil : $0.isbn }) { link(bucket, sameEdition) }
            for bucket in bucketed({ $0.format.isAudio ? nil : $0.bookIdentifier.flatMap(normalizedIdentifier) }) {
                link(bucket, sameIdentified)
            }
            for bucket in bucketed({ $0.format.isAudio ? nil : $0.sourceURL.map(normalizedSource) }) { link(bucket, sameEdition) }
        }

        let grouped = Dictionary(grouping: books.indices, by: root)
        return grouped.values
            .filter { $0.count > 1 }
            .map { $0.map { books[$0] }.sorted { ($0.openedAt ?? $0.addedAt) > ($1.openedAt ?? $1.addedAt) } }
            .sorted { $0[0].sortTitle.localizedStandardCompare($1[0].sortTitle) == .orderedAscending }
    }

    // MARK: - Та же книга

    /// Название и автор те же: название без регистра, «ё», знаков и приписок в
    /// скобках, том — тот же; хотя бы одна фамилия общая (или авторов нет у обеих).
    /// Номера в серии, если они есть у обеих, совпадают.
    public static func sameBook(_ a: BookRecord, _ b: BookRecord) -> Bool {
        guard key(a) == key(b), !a.title.isEmpty else { return false }
        return sameAuthors(a, b) && sameSeriesIndex(a, b)
    }

    /// ISBN или адрес источника тот же: это одно издание, даже если название
    /// поправили вручную, — но не разные тома и не текст с аудиокнигой.
    static func sameEdition(_ a: BookRecord, _ b: BookRecord) -> Bool {
        a.format.isAudio == b.format.isAudio && title(a.title).volume == title(b.title).volume && sameSeriesIndex(a, b)
    }

    /// Идентификатор из файла тот же. Им бывает и шаблонная строка конвертера,
    /// поэтому нужен ещё общий автор или то же название.
    static func sameIdentified(_ a: BookRecord, _ b: BookRecord) -> Bool {
        guard sameEdition(a, b) else { return false }
        let authors = !a.authors.isEmpty && !b.authors.isEmpty && sameAuthors(a, b)
        return authors || title(a.title).base == title(b.title).base
    }

    static func sameAuthors(_ a: BookRecord, _ b: BookRecord) -> Bool {
        let x = BookMatching.Key(title: a.title, authors: a.authors)
        let y = BookMatching.Key(title: b.title, authors: b.authors)
        if x.surnames.isEmpty || y.surnames.isEmpty { return x.surnames.isEmpty && y.surnames.isEmpty }
        return !x.surnames.isDisjoint(with: y.nameWords) || !y.surnames.isDisjoint(with: x.nameWords)
    }

    static func sameSeriesIndex(_ a: BookRecord, _ b: BookRecord) -> Bool {
        guard let x = a.seriesIndex, let y = b.seriesIndex else { return true }
        return x == y
    }

    /// Ключ корзины: название без приписок и том. Аудиокнига — не дубль своего
    /// текста, а его аудиоверсия.
    static func key(_ book: BookRecord) -> String {
        let parsed = title(book.title)
        return parsed.base + "#" + (parsed.volume ?? "") + (book.format.isAudio ? "|audio" : "")
    }

    // MARK: - Нормализация

    /// Название для сравнения: без регистра, диакритики («ё» — «е»), кавычек, знаков,
    /// артикля в начале и приписок в скобках («Дюна (fb2)», «Дюна [редакция 2]»).
    /// Том или часть — отдельно и одним видом: «Том 1», «т. I», «(Книга первая)»,
    /// «Vol. 1» — это `volume` «1». Разные тома — разные книги.
    public static func title(_ raw: String) -> (base: String, volume: String?) {
        var text = BookMatching.fold(raw)
        var volume: String?
        if let regex = volumeMarker,
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let number = Range(match.range(at: 2), in: text), let whole = Range(match.range, in: text) {
            volume = volumeNumber(String(text[number]))
            text.replaceSubrange(whole, with: " ")
        }
        text = text.replacingOccurrences(of: #"\([^)]*\)|\[[^\]]*\]"#, with: " ", options: .regularExpression)
        var words = BookMatching.words(text)
        if words.count > 1, ["the", "a", "an"].contains(words[0]) { words.removeFirst() }
        return (words.joined(separator: " "), volume)
    }

    /// «Том 1», «т. I», «Книга первая», «Vol. 2» — разбирается на каждой книге полки,
    /// поэтому собирается один раз.
    private static let volumeMarker: NSRegularExpression? = {
        let marker = #"(?:^|[^\p{L}])(том|тома|т\.|часть|ч\.|книга|кн\.|выпуск|вып\.|vol\.?|volume|part|book|tome)\s*"#
            + #"([0-9]+|[ivxlc]+|первая|первый|первое|вторая|второй|второе|третья|третий|третье|четвертая|четвертый|пятая|пятый|one|two|three|four|five|first|second|third)(?![\p{L}0-9])"#
        return try? NSRegularExpression(pattern: marker)
    }()

    static func volumeNumber(_ text: String) -> String {
        if let number = Int(text) { return String(number) }
        let words: [String: Int] = [
            "первая": 1, "первый": 1, "первое": 1, "вторая": 2, "второй": 2, "второе": 2,
            "третья": 3, "третий": 3, "третье": 3, "четвертая": 4, "четвертый": 4, "пятая": 5, "пятый": 5,
            "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "first": 1, "second": 2, "third": 3,
        ]
        if let number = words[text] { return String(number) }
        // Римские цифры.
        let values: [Character: Int] = ["i": 1, "v": 5, "x": 10, "l": 50, "c": 100]
        var total = 0
        var previous = 0
        for character in text.reversed() {
            let value = values[character] ?? 0
            total += value < previous ? -value : value
            previous = max(previous, value)
        }
        return total > 0 ? String(total) : text
    }

    /// Адрес источника без схемы, «www», запроса и якоря; у работы AO3 и фикбука —
    /// до номера работы: `/works/123/chapters/456` и `/works/123` — одна работа.
    public static func normalizedSource(_ url: URL) -> String {
        var host = (url.host ?? "").lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        var parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        for marker in ["works", "readfic"] {
            if let index = parts.firstIndex(of: marker), index + 1 < parts.count {
                parts = Array(parts[...(index + 1)])
                break
            }
        }
        return ([host] + parts).joined(separator: "/")
    }

    /// Идентификатор из файла: без регистра и префиксов `urn:uuid:`, `urn:isbn:`.
    /// Короткий («1», «id») — не идентификатор.
    static func normalizedIdentifier(_ text: String) -> String? {
        var value = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["urn:uuid:", "urn:isbn:", "uuid:", "isbn:"] where value.hasPrefix(prefix) {
            value.removeFirst(prefix.count)
        }
        return value.count >= 8 ? value : nil
    }
}

/// Пара книг, про которую сказали «Не дубликат» (ADR-077): порядок не важен.
public struct DuplicatePair: Hashable, Codable, Sendable {
    public let first: UUID
    public let second: UUID

    public init(_ a: UUID, _ b: UUID) {
        if a.uuidString < b.uuidString {
            first = a
            second = b
        } else {
            first = b
            second = a
        }
    }
}

extension LibraryStore {
    private var dismissedDuplicatesURL: URL { root.appendingPathComponent("duplicates-dismissed.json") }
    private var removedBooksURL: URL { root.appendingPathComponent("removed-books.json") }

    /// Пары «Не дубликат» — больше не показываются.
    public func dismissedDuplicates() -> Set<DuplicatePair> {
        Set(readJSON([DuplicatePair].self, from: dismissedDuplicatesURL) ?? [])
    }

    /// «Не дубликат» для группы: все пары её книг. Книга, что появится позже,
    /// с ними не помечена — новая копия покажется снова.
    public func dismissDuplicates(_ ids: [UUID]) async throws {
        await load()
        var pairs = dismissedDuplicates()
        for (n, a) in ids.enumerated() { for b in ids[(n + 1)...] { pairs.insert(DuplicatePair(a, b)) } }
        // Пары с книгами, которых на полке уже нет, не копятся.
        let alive = Set(records.map(\.id))
        let kept = pairs.filter { alive.isEmpty || (alive.contains($0.first) && alive.contains($0.second)) }
        try writeJSON(kept.sorted { ($0.first.uuidString, $0.second.uuidString) < ($1.first.uuidString, $1.second.uuidString) },
                      to: dismissedDuplicatesURL)
    }

    /// Файлы, убранные как дубликаты (хеш → когда): синхронизация файлов не
    /// возвращает их на полку из общей папки (ADR-077).
    public func removedBookHashes() -> [String: Date] {
        readJSON([String: Date].self, from: removedBooksURL) ?? [:]
    }

    public func markRemoved(hashes: [String], at date: Date = Date()) throws {
        guard !hashes.isEmpty else { return }
        var removed = removedBookHashes()
        for hash in hashes { removed[hash] = max(date, removed[hash] ?? date) }
        try writeJSON(removed, to: removedBooksURL)
    }

    /// Метки с других устройств — вместе со своими.
    public func replaceRemovedBookHashes(_ removed: [String: Date]) throws {
        try writeJSON(removed, to: removedBooksURL)
    }

    /// Запись `removeID` скоро уйдёт с полки, а то, что держится за её id, переходит
    /// к `keepID` (ADR-077): статистика чтения, теги, год и прочие сведения, которых у
    /// оставленной нет, связи с переводом и аудиоверсией — и ссылки других книг на неё.
    /// Заметки, место и коллекции переносит тот, кто знает тексты (`BookMerger`).
    public func adoptRecord(from removeID: UUID, into keepID: UUID) async {
        await load()
        guard removeID != keepID, let remove = records.first(where: { $0.id == removeID }),
              let index = records.firstIndex(where: { $0.id == keepID }) else { return }
        reassignSessions(from: removeID, to: keepID)
        var keep = records[index]
        let tags = (keep.tags ?? []) + (remove.tags ?? []).filter { tag in !(keep.tags ?? []).contains(tag) }
        keep.tags = tags.isEmpty ? nil : tags
        keep.year = keep.year ?? remove.year
        keep.series = keep.series ?? remove.series
        keep.seriesIndex = keep.seriesIndex ?? remove.seriesIndex
        keep.isbn = keep.isbn ?? remove.isbn
        keep.bookIdentifier = keep.bookIdentifier ?? remove.bookIdentifier
        keep.annotation = keep.annotation ?? remove.annotation
        keep.feedID = keep.feedID ?? remove.feedID
        keep.isArticle = keep.isArticle ?? remove.isArticle
        if keep.sourceURL == nil, let source = remove.sourceURL {
            keep.sourceURL = source
            keep.sourceChapters = remove.sourceChapters
            keep.sourceCheckedAt = remove.sourceCheckedAt
        }
        if keep.audiobookID == nil, remove.audiobookID != keepID { keep.audiobookID = remove.audiobookID }
        records[index] = keep
        // Кто ссылался на уходящую — теперь на оставленную.
        for other in records.indices where records[other].id != removeID {
            if records[other].audiobookID == removeID { records[other].audiobookID = records[other].id == keepID ? nil : keepID }
        }
        try? save()
        if keep.pairedBookID == nil, let paired = remove.pairedBookID, paired != keepID {
            await pair(bookID: keepID, with: paired)
        }
    }

    /// Тот же файл добавили снова сами — метка снимается.
    func unmarkRemoved(hash: String) {
        var removed = removedBookHashes()
        guard removed.removeValue(forKey: hash) != nil else { return }
        try? writeJSON(removed, to: removedBooksURL)
    }
}
