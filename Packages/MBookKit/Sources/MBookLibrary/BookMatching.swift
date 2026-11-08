import CryptoKit
import Foundation

/// Та же ли это книга: запись «Хочу прочитать» или строка экспорта Goodreads
/// против книги на полке. Файла нет — узнаём по названию и автору (или ISBN).
///
/// Названия сравниваются нормализованными: без регистра, диакритики («ё» — «е»),
/// пунктуации, артикля в начале и серии в скобках («Дюна (Хроники Дюны, #1)»).
/// Подзаголовок после двоеточия не обязателен: «Sapiens: A Brief History» и
/// «Sapiens» — одна книга. Автор — по фамилии: «Толстой Лев» и «Лев Толстой»,
/// «Herbert, Frank» и «Frank Herbert» совпадают.
public enum BookMatching {
    /// Ключ книги для сравнения и для «уже есть» при импорте.
    public struct Key: Hashable, Sendable {
        public let title: String
        /// Название без подзаголовка — если он был.
        public let shortTitle: String
        /// Фамилии авторов.
        public let surnames: Set<String>
        /// Все слова имён авторов: фамилия может стоять и первой.
        public let nameWords: Set<String>
        public let isbn: String?

        public init(title: String, authors: [String], isbn: String? = nil) {
            let full = BookMatching.normalizedTitle(title)
            self.title = full
            let short = BookMatching.normalizedTitle(BookMatching.withoutSubtitle(title))
            shortTitle = short.isEmpty ? full : short
            surnames = Set(authors.compactMap(BookMatching.surname))
            nameWords = Set(authors.flatMap(BookMatching.nameWords))
            self.isbn = isbn.flatMap(BookMatching.normalizedISBN)
        }

        /// Строка для идентификатора импорта: название и первая фамилия.
        public var identity: String {
            "\(shortTitle)|\(surnames.sorted().first ?? "")"
        }
    }

    public static func key(_ record: BookRecord) -> Key {
        Key(title: record.title, authors: record.authors, isbn: record.isbn)
    }

    /// Совпадают ли книги. ISBN, если он есть у обеих, решает сразу; иначе —
    /// название и хотя бы одна общая фамилия. Если автора нет ни у одной,
    /// хватает длинного названия (короткое вроде «Дом» совпадёт с чем угодно).
    public static func matches(_ a: Key, _ b: Key) -> Bool {
        if let x = a.isbn, let y = b.isbn, x == y { return true }
        guard !a.title.isEmpty, !b.title.isEmpty else { return false }
        let sameTitle = a.title == b.title || a.shortTitle == b.title || a.title == b.shortTitle || a.shortTitle == b.shortTitle
        guard sameTitle else { return false }
        if a.surnames.isEmpty || b.surnames.isEmpty {
            return a.surnames.isEmpty && b.surnames.isEmpty && a.title.count >= 8
        }
        return !a.surnames.isDisjoint(with: b.nameWords) || !b.surnames.isDisjoint(with: a.nameWords)
    }

    /// Первая книга полки, совпадающая с ключом.
    public static func firstMatch(_ key: Key, in books: [BookRecord]) -> BookRecord? {
        books.first { matches(key, self.key($0)) }
    }

    // MARK: - Нормализация

    /// «The Hunger Games (The Hunger Games, #1)» → «hunger games».
    public static func normalizedTitle(_ title: String) -> String {
        var text = title
        // Серия в скобках в конце: Goodreads так пишет почти каждую книгу цикла.
        while let range = text.range(of: #"\s*[\(\[][^\(\)\[\]]*[\)\]]\s*$"#, options: .regularExpression), range.lowerBound > text.startIndex {
            text.removeSubrange(range)
        }
        text = fold(text)
        let words = words(text)
        let articles: Set<String> = ["the", "a", "an"]
        let trimmed = words.first.map(articles.contains) == true && words.count > 1 ? Array(words.dropFirst()) : words
        return trimmed.joined(separator: " ")
    }

    /// «The Hunger Games (The Hunger Games, #1)» → «The Hunger Games»: серия в
    /// скобках — приписка Goodreads, в названии книги её нет.
    public static func titleWithoutSeries(_ title: String) -> String {
        guard let range = title.range(of: #"\s*\([^()]*#\s*[\d.]+\)\s*$"#, options: .regularExpression),
              range.lowerBound > title.startIndex else { return title }
        return String(title[..<range.lowerBound])
    }

    /// Название до подзаголовка: «Sapiens: краткая история» → «Sapiens».
    public static func withoutSubtitle(_ title: String) -> String {
        for separator in [":", " — ", " – "] {
            if let range = title.range(of: separator), range.lowerBound > title.startIndex {
                return String(title[..<range.lowerBound])
            }
        }
        return title
    }

    /// «Herbert, Frank» → «herbert»; «Фрэнк Герберт» → «герберт»;
    /// «Толстой Л. Н.» → «толстой» (инициалы не фамилия).
    static func surname(_ author: String) -> String? {
        let trimmed = author.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let comma = trimmed.firstIndex(of: ",") {
            return words(fold(String(trimmed[..<comma]))).last
        }
        let parts = words(fold(trimmed)).filter { $0.count > 1 }
        return parts.last ?? words(fold(trimmed)).last
    }

    static func nameWords(_ author: String) -> [String] {
        words(fold(author)).filter { $0.count > 1 }
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "ё", with: "е")
    }

    static func words(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// ISBN — только цифры (и X в конце ISBN-10), ISBN-10 переводится в ISBN-13:
    /// в экспорте и в книге одно и то же издание бывает записано по-разному.
    /// Goodreads пишет `="0439023483"` — кавычки и знак равенства отбрасываются.
    public static func normalizedISBN(_ text: String) -> String? {
        let raw = text.uppercased().filter { $0.isNumber || $0 == "X" }
        if raw.count == 13, raw.allSatisfy(\.isNumber), raw.hasPrefix("978") || raw.hasPrefix("979") { return raw }
        guard raw.count == 10, raw.dropLast().allSatisfy(\.isNumber) else { return nil }
        let core = "978" + raw.prefix(9)
        let sum = core.enumerated().reduce(0) { total, item in
            total + (Int(String(item.element)) ?? 0) * (item.offset % 2 == 0 ? 1 : 3)
        }
        return core + String((10 - sum % 10) % 10)
    }

    /// Устойчивый id из строки: одна и та же строка экспорта на любом
    /// устройстве и при любом повторе даёт одну и ту же запись.
    public static func stableID(_ text: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
