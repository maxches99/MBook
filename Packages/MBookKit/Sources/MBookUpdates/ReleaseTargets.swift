import Foundation
import MBookLibrary

/// Автор, за чьими новыми книгами следим (ADR-116).
public struct AuthorTarget: Hashable, Identifiable, Sendable {
    public enum Why: Hashable, Sendable {
        /// «Следить за автором» нажали сами.
        case chosen
        /// Книги с оценкой 4–5.
        case liked(Int)
        /// Дочитанные без оценки — от двух.
        case finished(Int)
    }

    /// Самое полное имя с полки.
    public var name: String
    /// Как ещё он записан на полке: «Лукьяненко С.», «Лукьяненко, Сергей».
    public var variants: [String]
    public var why: Why

    public init(name: String, variants: [String], why: Why) {
        self.name = name
        self.variants = variants
        self.why = why
    }

    public var key: String { AuthorName(name).key }
    public var id: String { "author:" + key }

    public var whyText: String {
        switch why {
        case .chosen: String(localized: "Вы выбрали следить")
        case .liked(let count): String(localized: "Книг с оценкой 4–5: \(count)")
        case .finished(let count): String(localized: "Дочитано книг: \(count)")
        }
    }
}

/// Цикл с полки, у которого ждём следующую книгу.
public struct SeriesTarget: Hashable, Identifiable, Sendable {
    /// Книга цикла на полке — по ней цикл узнаётся на FantLab.
    public struct Book: Hashable, Sendable {
        public var title: String
        public var authors: [String]
        public var index: Double?

        public init(title: String, authors: [String], index: Double?) {
            self.title = title
            self.authors = authors
            self.index = index
        }
    }

    /// Название, как его пишет большинство книг цикла на полке.
    public var name: String
    /// `Shelf.seriesKey`.
    public var key: String
    public var authors: [String]
    public var books: [Book]

    public init(name: String, key: String, authors: [String], books: [Book]) {
        self.name = name
        self.key = key
        self.authors = authors
        self.books = books
    }

    public var id: String { "series:" + key }

    /// Старший номер на полке; nil — номеров у книг цикла нет.
    public var highest: Double? { books.compactMap(\.index).max() }

    /// Следующий номер после старшего: у «1, 2, 3.5» — 4. Пропуски в середине — не наше
    /// дело (их показывает экран серии, ADR-115): ждём то, что выйдет после.
    public var next: Int? { highest.map { Int($0.rounded(.down)) + 1 } }

    /// Книги цикла как записи — для сопоставления с составом цикла на FantLab.
    var records: [BookRecord] {
        books.map { BookRecord(title: $0.title, authors: $0.authors, series: name, seriesIndex: $0.index, format: .fb2,
                               fileName: "", fileSize: 0, contentHash: "", hasCover: false) }
    }
}

/// Кого и что отслеживать (ADR-116) — чистая функция от полки, истории чтения,
/// «Хочу прочитать» и явного выбора.
public struct ReleaseTargets: Hashable, Sendable {
    public var authors: [AuthorTarget]
    public var series: [SeriesTarget]
    public var wishes: [WishlistItem]

    public init(authors: [AuthorTarget] = [], series: [SeriesTarget] = [], wishes: [WishlistItem] = []) {
        self.authors = authors
        self.series = series
        self.wishes = wishes
    }

    public var isEmpty: Bool { authors.isEmpty && series.isEmpty && wishes.isEmpty }

    public static func wishID(_ item: WishlistItem) -> String { "wish:" + item.id.uuidString }

    /// Все цели по id — для расписания.
    public var ids: [String] { authors.map(\.id) + series.map(\.id) + wishes.map(Self.wishID) }

    // MARK: - Правило

    /// Порог: автор отслеживается сам, если у вас есть его книга с оценкой от 4 — или две
    /// дочитанные без оценки. Оценка 1–3 голосом «за» не считается.
    public enum AuthorRule {
        public static let likedRating = 4
        public static let finishedUnrated = 2
    }

    /// Цикл начат: хотя бы одна книга дочитана, оценена на 4–5 или прочитана на 5%.
    public static let startedProgression = 0.05

    /// Что не в счёт: статьи и выпуски лент, фанфики и самиздат по ссылке (у них свои
    /// обновления, ADR-067/075), комиксы (у серий комиксов — колокольчик, ADR-075).
    public static func counts(_ book: BookRecord) -> Bool {
        book.isArticle != true && book.feedID == nil && !book.isComic && !book.checksSource
    }

    public static func make(
        books: [BookRecord], history: [ReadingHistoryEntry] = [], wishlist: [WishlistItem] = [],
        choices: [FollowedAuthor] = [], scope: ReleaseScope = .seriesAndAuthors
    ) -> ReleaseTargets {
        let shelf = books.filter(counts)
        let read = shelf + history.map(\.placeholderRecord)
        let groups = AuthorName.groups(read.flatMap(\.authors) + choices.map(\.name))
        var person: [String: String] = [:]
        for group in groups { for variant in group.variants { person[variant] = group.name } }
        func who(_ name: String) -> String? { person[name.trimmingCharacters(in: .whitespacesAndNewlines)] }
        let chosen = Dictionary(choices.map { (AuthorName($0.name).key, $0.isFollowed) }, uniquingKeysWith: { _, last in last })
        func choice(_ name: String) -> Bool? {
            let parsed = AuthorName(name)
            if let value = chosen[parsed.key] { return value }
            return choices.last { AuthorName.same(AuthorName($0.name), parsed) }?.isFollowed
        }

        // Авторы.
        var authors: [AuthorTarget] = []
        if scope.includesAuthors {
            var liked: [String: Int] = [:]
            var finished: [String: Int] = [:]
            for book in read {
                let people = Set(book.authors.compactMap(who))
                if let rating = book.rating {
                    if rating >= AuthorRule.likedRating { for name in people { liked[name, default: 0] += 1 } }
                } else if book.isFinished {
                    for name in people { finished[name, default: 0] += 1 }
                }
            }
            for group in groups {
                let name = group.name
                let why: AuthorTarget.Why?
                switch choice(name) {
                case true?: why = .chosen
                case false?: why = nil
                case nil:
                    if let count = liked[name], count > 0 {
                        why = .liked(count)
                    } else if let count = finished[name], count >= AuthorRule.finishedUnrated {
                        why = .finished(count)
                    } else {
                        why = nil
                    }
                }
                if let why { authors.append(AuthorTarget(name: name, variants: group.variants, why: why)) }
            }
        }

        // Циклы.
        var bySeries: [String: [BookRecord]] = [:]
        for book in shelf {
            if let key = Shelf.seriesKey(book.series) { bySeries[key, default: []].append(book) }
        }
        var series: [SeriesTarget] = []
        for (key, members) in bySeries {
            let people = orderedUnique(members.flatMap(\.authors).compactMap(who))
            // «Не следить» за всеми авторами цикла — и цикл не нужен.
            if !people.isEmpty, people.allSatisfy({ choice($0) == false }) { continue }
            let started = members.contains { $0.isFinished || $0.progression >= startedProgression || ($0.rating ?? 0) >= AuthorRule.likedRating }
            guard started || people.contains(where: { choice($0) == true }) else { continue }
            let ordered = members.sorted { ($0.seriesIndex ?? .infinity, $0.title) < ($1.seriesIndex ?? .infinity, $1.title) }
            series.append(SeriesTarget(
                name: commonName(members.compactMap(\.series)), key: key, authors: people,
                books: ordered.map { SeriesTarget.Book(title: $0.title, authors: $0.authors, index: $0.seriesIndex) }
            ))
        }
        series.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let wishes = Wishlist.pending(wishlist)
        return ReleaseTargets(authors: authors, series: series, wishes: wishes)
    }

    /// Как пишется у большинства; поровну — с заглавной, дальше — по алфавиту.
    static func commonName(_ names: [String]) -> String {
        var counts: [String: Int] = [:]
        for name in names { counts[name.split(whereSeparator: \.isWhitespace).joined(separator: " "), default: 0] += 1 }
        return counts.keys.max { a, b in
            (counts[a]!, a.first?.isUppercase == true ? 1 : 0, b) < (counts[b]!, b.first?.isUppercase == true ? 1 : 0, a)
        } ?? ""
    }

    static func orderedUnique(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
}
