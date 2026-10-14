import Foundation

/// «Глава дочитана» (ADR-110). Дочитанной считается глава, из которой читатель
/// перешёл в следующую, побывав у её конца: дальняя точка, до которой он видел
/// текст, — не ближе `threshold` от конца. Прыжок по оглавлению из середины
/// главы — не «дочитал». Последняя глава книги дочитана, когда виден её конец.
public struct ChapterCompletion: Sendable, Equatable {
    /// Доля главы, после которой глава считается пройденной до конца: последние
    /// страницы часто — примечания и врезки, их можно пролистать.
    public static let threshold = 0.9
    /// Глава короче — титул, эпиграф, оглавление: вопросов по ней не задаём.
    public static let minimumLength = 1500

    /// Дальняя увиденная доля по главам этого захода.
    public private(set) var furthest: [Int: Double] = [:]

    public init() {}

    /// Читатель видит текст главы `spine` до доли `fraction` (конец экрана).
    public mutating func note(spine: Int, fraction: Double) {
        let clamped = min(max(fraction, 0), 1)
        if clamped > furthest[spine] ?? -1 { furthest[spine] = clamped }
    }

    /// Переход между главами: дочитана ли глава `old`. Только вперёд на одну главу
    /// и только если её конец был на экране; короткие главы не в счёт.
    public func finished(leaving old: Int, to new: Int, length: Int) -> Bool {
        guard new == old + 1, length >= Self.minimumLength else { return false }
        return (furthest[old] ?? 0) >= Self.threshold
    }

    /// Последняя глава: дочитана, когда на экране её конец.
    public func finishedLast(spine: Int, chapterCount: Int, length: Int) -> Bool {
        guard spine == chapterCount - 1, length >= Self.minimumLength else { return false }
        return (furthest[spine] ?? 0) >= 0.98
    }

    /// Глава прочитана — по ней можно показывать вопросы и карту: она позади места
    /// чтения или отмечена дочитанной.
    public static func isRead(spine: Int, limitSpine: Int, finished: Set<Int>) -> Bool {
        spine < limitSpine || finished.contains(spine)
    }
}

/// Похоже ли на нон-фикшн — по жанрам и тегам книги. Только чтобы предложить
/// активное чтение, а не включить его: ошибка стоит одного «Не надо».
public enum NonfictionGenre {
    /// Явные пометки: им верим, даже если рядом стоит «история» или «роман».
    static let explicit = ["non-fiction", "nonfiction", "non fiction", "нон-фикшн", "нонфикшн", "нон-фикшен", "документальн",
                           "научно-популяр", "научпоп", "popular science", "nonf_", "sci_"]
    /// Признаки нон-фикшна, если художественного рядом нет.
    static let positive = ["science", "наук", "психолог", "psycholog", "бизнес", "business", "экономик", "econom",
                           "философ", "philosoph", "self-help", "саморазвит", "менеджмент", "management",
                           "биограф", "biograph", "мемуар", "memoir", "history", "история", "истори", "политик", "politic",
                           "социолог", "sociolog", "педагог", "education", "образован", "медицин", "medicine", "health", "здоров",
                           "финанс", "financ", "маркетинг", "marketing", "программир", "programming", "computer", "компьютер",
                           "публицист", "essay", "эссе", "учебн", "textbook", "справочн", "reference", "лингвист", "linguist",
                           "religion", "религи", "культуролог", "антрополог", "anthropolog", "нейро", "neuro", "биолог", "biolog",
                           "физик", "physics", "математ", "mathemat", "productivity", "продуктивн", "leadership", "лидерств"]
    /// Художественное: при таких тегах «история» — это исторический роман.
    static let fiction = ["fiction", "роман", "novel", "фантаст", "fantasy", "фэнтези", "детектив", "detective", "mystery",
                          "thriller", "триллер", "romance", "любовн", "проза", "prose", "поэзи", "poetry", "стих", "сказк",
                          "fairy", "приключен", "adventure", "horror", "ужас", "фанфик", "fanfic", "манга", "manga", "comic", "комикс"]

    public static func isLikely(tags: [String]) -> Bool {
        let lower = tags.map { $0.lowercased() }
        if lower.contains(where: { tag in explicit.contains { tag.contains($0) } }) { return true }
        let isFiction = lower.contains { tag in
            fiction.contains { marker in
                // «non-fiction» уже разобрали выше; здесь «fiction» — только художественное.
                tag.contains(marker)
            }
        }
        guard !isFiction else { return false }
        return lower.contains { tag in positive.contains { tag.contains($0) } }
    }
}
