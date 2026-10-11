import Foundation
import MBookDomain

extension Notification.Name {
    /// На полку легла новая книга из файла (не с другого устройства): userInfo["bookID"] — UUID.
    /// По нему ищется прежняя версия той же книги (ADR-048).
    public static let libraryBookImported = Notification.Name("MBookLibraryBookImported")
}

/// Как новая книга соотносится с той же книгой, что уже на полке.
public enum VersionRelation: Sendable, Hashable {
    /// Текст тот же — другой файл или формат.
    case same
    /// Новая — продолжение: главы прежней — её начало, либо текст прежней почти
    /// весь есть в новой. `addedChapters` может быть 0 — дописали последнюю главу.
    case continuation(addedChapters: Int)
    /// Новая — более ранняя или неполная: её текст почти весь есть в прежней.
    case older(missingChapters: Int)
    /// Та же вещь, но главы не совпадают началом: переписанный фанфик, другая редакция.
    case revised

    public var summary: String { summary(russian: Locale.preferredLanguages.first?.hasPrefix("ru") ?? true) }

    /// Как у `BookUpdate`: склонение глав — прямо здесь, двумя языками.
    public func summary(russian: Bool) -> String {
        switch self {
        case .same:
            return russian ? "тот же текст" : "same text"
        case .continuation(let n) where n > 0:
            if !russian { return n == 1 ? "+1 chapter" : "+\(n) chapters" }
            return "+\(n) \(VersionRelation.chapters(n))"
        case .continuation:
            return russian ? "дописана последняя глава" : "last chapter extended"
        case .older(let n) where n > 0:
            if !russian { return n == 1 ? "1 chapter fewer" : "\(n) fewer chapters" }
            return "на \(n) \(VersionRelation.chaptersGenitive(n)) меньше"
        case .older:
            return russian ? "текст короче" : "shorter text"
        case .revised:
            return russian ? "текст изменился" : "text changed"
        }
    }

    /// «глава / главы / глав».
    public static func chapters(_ n: Int) -> String {
        let tail = n % 100
        if (11...14).contains(tail) { return "глав" }
        switch n % 10 {
        case 1: return "глава"
        case 2, 3, 4: return "главы"
        default: return "глав"
        }
    }

    /// «на 1 главу / 2 главы / 5 глав меньше».
    static func chaptersGenitive(_ n: Int) -> String {
        let tail = n % 100
        if (11...14).contains(tail) { return "глав" }
        switch n % 10 {
        case 1: return "главу"
        case 2, 3, 4: return "главы"
        default: return "глав"
        }
    }
}

/// Та же книга на полке — и что с ней делать.
public struct VersionOffer: Sendable, Hashable, Identifiable {
    /// Только что добавленная книга.
    public let incoming: BookRecord
    /// Та, что уже была на полке.
    public let existing: BookRecord
    public let relation: VersionRelation
    public var id: UUID { incoming.id }

    public init(incoming: BookRecord, existing: BookRecord, relation: VersionRelation) {
        self.incoming = incoming
        self.existing = existing
        self.relation = relation
    }
}

/// Версии одной книги (ADR-048). Кандидаты — те же, что в «Дубликатах»: название
/// и фамилия автора. Дальше сравнивается текст: главы прежней — начало новой,
/// либо текст одной почти целиком содержится в другой. Текст сравнивается
/// «черепицей» — наборами по четыре слова подряд: правка опечатки портит
/// несколько черепиц, а не всю главу, и порядок глав при этом не важен.
public enum BookVersions {
    /// Доля черепиц одного текста, найденных в другом, — «почти целиком содержится».
    static let containedThreshold = 0.85
    /// Ниже — другая книга с тем же названием.
    static let relatedThreshold = 0.3

    // MARK: - Сравнение текста

    /// Главы прежней версии и новой — простым текстом. nil — разные книги
    /// (или текста нет вовсе: комикс, скан — сравнивать нечего).
    public static func compare(old: [String], new: [String]) -> VersionRelation? {
        let oldChapters = old.map(Chapter.init)
        let newChapters = new.map(Chapter.init)
        let oldWords = oldChapters.reduce(0) { $0 + $1.words.count }
        let newWords = newChapters.reduce(0) { $0 + $1.words.count }
        guard oldWords > 0, newWords > 0 else { return nil }
        if oldChapters.flatMap(\.words) == newChapters.flatMap(\.words) { return .same }

        let grew = newChapters.count > oldChapters.count || Double(newWords) > Double(oldWords) * 1.02
        let shrank = oldChapters.count > newChapters.count || Double(oldWords) > Double(newWords) * 1.02
        let forward = isPrefix(oldChapters, of: newChapters)
        let backward = isPrefix(newChapters, of: oldChapters)
        if forward, grew { return .continuation(addedChapters: newChapters.count - oldChapters.count) }
        if backward, shrank { return .older(missingChapters: oldChapters.count - newChapters.count) }

        // Главы разбиты иначе (FB2 и EPUB, склеенные главы) — по тексту целиком.
        let oldAll = oldChapters.reduce(into: Set<Int>()) { $0.formUnion($1.shingles) }
        let newAll = newChapters.reduce(into: Set<Int>()) { $0.formUnion($1.shingles) }
        let oldInNew = containment(oldAll, in: newAll)
        let newInOld = containment(newAll, in: oldAll)
        if oldInNew >= containedThreshold, grew {
            return .continuation(addedChapters: max(newChapters.count - oldChapters.count, 0))
        }
        if newInOld >= containedThreshold, shrank {
            return .older(missingChapters: max(oldChapters.count - newChapters.count, 0))
        }
        if forward || backward || max(oldInNew, newInOld) >= relatedThreshold { return .revised }
        return nil
    }

    /// Главы `short` — начало `long`: все, кроме последней, почти те же, а
    /// последняя почти целиком есть в своей паре (её могли дописать).
    static func isPrefix(_ short: [Chapter], of long: [Chapter]) -> Bool {
        guard !short.isEmpty, short.count <= long.count else { return false }
        for index in short.indices {
            let a = short[index], b = long[index]
            if a.words == b.words { continue }
            if a.shingles.isEmpty || b.shingles.isEmpty { return false }
            guard containment(a.shingles, in: b.shingles) >= containedThreshold else { return false }
            if index < short.count - 1, containment(b.shingles, in: a.shingles) < containedThreshold { return false }
        }
        return true
    }

    static func containment(_ part: Set<Int>, in whole: Set<Int>) -> Double {
        guard !part.isEmpty else { return whole.isEmpty ? 1 : 0 }
        return Double(part.intersection(whole).count) / Double(part.count)
    }

    /// Слова текста для сравнения: без регистра, «ё» и знаков.
    static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Глава для сравнения: слова без регистра, «ё» и знаков — и черепица из них.
    struct Chapter {
        let words: [String]
        let shingles: Set<Int>

        init(_ text: String) {
            words = BookVersions.words(text)
            let size = 4
            guard words.count >= size else {
                shingles = words.isEmpty ? [] : [words.joined(separator: " ").hashValue]
                return
            }
            var set = Set<Int>(minimumCapacity: words.count)
            for start in 0...(words.count - size) {
                var hasher = Hasher()
                for word in words[start..<(start + size)] { hasher.combine(word) }
                set.insert(hasher.finalize())
            }
            shingles = set
        }
    }

    // MARK: - Полка

    /// Текст глав книги по порядку — то, что видит читатель, без вёрстки.
    public static func chapterTexts(_ document: any BookDocument) async -> [String] {
        var texts: [String] = []
        for item in document.spine {
            if Task.isCancelled { return [] }
            texts.append((try? await document.content(of: item))?.plainText ?? "")
        }
        return texts
    }

    /// Прежняя версия только что добавленной книги, если она есть на полке.
    /// Из нескольких кандидатов — самый близкий: продолжение и тот же текст
    /// важнее другой редакции.
    public static func offer(for bookID: UUID, in store: LibraryStore) async -> VersionOffer? {
        guard let incoming = await store.book(id: bookID), !incoming.format.isAudio else { return nil }
        let candidates = await store.books().filter { $0.id != bookID && !$0.format.isAudio && Duplicates.sameBook($0, incoming) }
        guard !candidates.isEmpty, let document = try? await store.open(incoming) else { return nil }
        let incomingTexts = await chapterTexts(document)
        var best: VersionOffer?
        for existing in candidates {
            guard let old = try? await store.open(existing) else { continue }
            guard let relation = compare(old: await chapterTexts(old), new: incomingTexts) else { continue }
            let offer = VersionOffer(incoming: incoming, existing: existing, relation: relation)
            if best.map({ rank(relation) > rank($0.relation) }) ?? true { best = offer }
        }
        return best
    }

    /// Пары версий среди похожих книг — для «Дубликатов и версий»: какая книга
    /// чья новая версия. Ключ — новая книга.
    public static func relations(in group: [BookRecord], store: LibraryStore) async -> [UUID: VersionOffer] {
        var texts: [UUID: [String]] = [:]
        for book in group where !book.format.isAudio {
            if let document = try? await store.open(book) { texts[book.id] = await chapterTexts(document) }
        }
        var result: [UUID: VersionOffer] = [:]
        for new in group {
            guard let newTexts = texts[new.id] else { continue }
            for old in group where old.id != new.id {
                guard let oldTexts = texts[old.id], let relation = compare(old: oldTexts, new: newTexts),
                      case .continuation(let added) = relation else { continue }
                // Из нескольких прежних — ближайшая: у v3 прежняя — v2, а не v1.
                if case .continuation(let known)? = result[new.id]?.relation, known <= added { continue }
                result[new.id] = VersionOffer(incoming: new, existing: old, relation: relation)
            }
        }
        return result
    }

    static func rank(_ relation: VersionRelation) -> Int {
        switch relation {
        case .continuation: 3
        case .same: 2
        case .older: 1
        case .revised: 0
        }
    }
}
