import Foundation
import MBookDomain

/// Отпечаток книги для «Дубликатов и старых версий» (ADR-077): по главе — заголовок,
/// число слов и два хеша слов (первых 64 и всех). Весит сотни байт, а не мегабайты
/// текста, поэтому хранится в кэше по хешу файла: библиотеку на тысячи книг можно
/// сравнивать, не открывая книги второй раз и не держа их текст в памяти.
///
/// Сравнение — то же, что у версий при импорте (ADR-048, `BookVersions.compare`), но
/// по отпечаткам: главы прежней — начало новой, последняя могла дописаться. Правка
/// опечатки меняет хеш главы целиком, но не её начало и не длину — такая глава
/// считается той же, если совпали заголовок, начало и число слов (±2 %).
public struct BookFingerprint: Codable, Sendable, Hashable {
    public struct Chapter: Codable, Sendable, Hashable {
        /// Заголовок из оглавления, нормализованный; пусто — оглавление о главе молчит.
        public var title: String
        public var words: Int
        /// Хеш первых 64 слов.
        public var head: UInt64
        /// Хеш всех слов.
        public var full: UInt64

        public init(title: String, words: Int, head: UInt64, full: UInt64) {
            self.title = title
            self.words = words
            self.head = head
            self.full = full
        }

        /// Глава из текста: слова — как в `BookVersions` (регистр, «ё», знаки не важны).
        public init(title: String, text: String) {
            let words = BookVersions.words(text)
            self.title = BookMatching.words(BookMatching.fold(title)).joined(separator: " ")
            self.words = words.count
            head = Self.hash(words.prefix(Self.headWords))
            full = Self.hash(words[...])
        }

        static let headWords = 64

        /// FNV-1a: `Hasher` в каждом запуске свой, а отпечаток живёт на диске.
        static func hash(_ words: ArraySlice<String>) -> UInt64 {
            var value: UInt64 = 0xcbf2_9ce4_8422_2325
            for word in words {
                for byte in word.utf8 {
                    value ^= UInt64(byte)
                    value = value &* 0x0000_0100_0000_01B3
                }
                value ^= 0x20
                value = value &* 0x0000_0100_0000_01B3
            }
            return value
        }
    }

    /// Главы с текстом по порядку: обложка и пустые страницы не в счёт.
    public var chapters: [Chapter]
    /// Идентификатор из файла — для книг, добавленных до того, как его стали запоминать.
    public var identifier: String?

    public init(chapters: [Chapter], identifier: String? = nil) {
        self.chapters = chapters
        self.identifier = identifier
    }

    public var words: Int { chapters.reduce(0) { $0 + $1.words } }

    /// Отпечаток открытой книги: главы читаются по одной, текст не копится.
    public static func make(_ document: any BookDocument) async -> BookFingerprint? {
        var titles: [Int: String] = [:]
        func collect(_ entries: [TOCEntry]) {
            for entry in entries {
                if titles[entry.spineIndex] == nil { titles[entry.spineIndex] = entry.title }
                collect(entry.children)
            }
        }
        collect(document.toc)
        var chapters: [Chapter] = []
        for item in document.spine {
            if Task.isCancelled { return nil }
            let text = (try? await document.content(of: item))?.plainText ?? ""
            let chapter = Chapter(title: titles[item.index] ?? "", text: text)
            if chapter.words > 0 { chapters.append(chapter) }
        }
        return BookFingerprint(chapters: chapters, identifier: document.metadata.identifier)
    }

    // MARK: - Сравнение

    /// Как `new` соотносится с `old`, по отпечаткам. nil — не понять: текста нет,
    /// главы разбиты иначе (FB2 и EPUB) или текст переписан, — тогда это просто
    /// та же книга в другом файле.
    public static func compare(old: BookFingerprint, new: BookFingerprint) -> VersionRelation? {
        let a = old.chapters, b = new.chapters
        guard !a.isEmpty, !b.isEmpty else { return nil }
        if a.map(\.full) == b.map(\.full) { return .same }
        let grew = b.count > a.count || Double(new.words) > Double(old.words) * 1.02
        let shrank = a.count > b.count || Double(old.words) > Double(new.words) * 1.02
        if grew, isPrefix(a, of: b) { return .continuation(addedChapters: b.count - a.count) }
        if shrank, isPrefix(b, of: a) { return .older(missingChapters: a.count - b.count) }
        return nil
    }

    /// Главы `short` — начало `long`: все, кроме последней, те же; последняя
    /// начинается так же и в длинной не короче (её могли дописать).
    static func isPrefix(_ short: [Chapter], of long: [Chapter]) -> Bool {
        guard short.count <= long.count else { return false }
        for index in short.indices {
            let a = short[index], b = long[index]
            if a.full == b.full { continue }
            guard a.title == b.title || a.title.isEmpty || b.title.isEmpty else { return false }
            // Короткая глава, которую дописали: её 64 слов ещё нет — хватит заголовка.
            let started = a.head == b.head || (a.words < Chapter.headWords && b.words > a.words && !a.title.isEmpty && a.title == b.title)
            guard started else { return false }
            if index == short.count - 1 {
                if Double(b.words) < Double(a.words) * 0.98 { return false }
            } else if abs(a.words - b.words) > max(2, a.words / 50) {
                return false
            }
        }
        return true
    }
}

/// Отпечатки книг на диске, по хешу файла: тот же файл — тот же отпечаток.
/// Стирается вместе с кэшем в «Хранилище».
public actor BookFingerprintCache {
    private struct Stored: Codable {
        var version: Int
        var books: [String: BookFingerprint]
    }

    /// Растёт, когда меняется способ снимать отпечаток, — старые пересчитываются.
    static let version = 1
    private let url: URL
    private var books: [String: BookFingerprint]?
    private var dirty = false

    public init(url: URL = StorageCache.duplicates.url) {
        self.url = url
    }

    public func fingerprint(for hash: String) -> BookFingerprint? {
        loaded()[hash]
    }

    public func store(_ fingerprint: BookFingerprint, for hash: String) {
        var all = loaded()
        all[hash] = fingerprint
        books = all
        dirty = true
    }

    /// Записать на диск; отпечатки книг, которых на полке нет, отбрасываются.
    public func save(keeping hashes: Set<String>? = nil) {
        guard var all = books else { return }
        if let hashes {
            let before = all.count
            all = all.filter { hashes.contains($0.key) }
            if all.count != before { dirty = true }
            books = all
        }
        guard dirty else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Stored(version: Self.version, books: all)) {
            try? data.write(to: url, options: .atomic)
        }
        dirty = false
    }

    private func loaded() -> [String: BookFingerprint] {
        if let books { return books }
        let stored = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        let result = stored?.version == Self.version ? stored?.books ?? [:] : [:]
        books = result
        return result
    }
}
