import Foundation
import MBookLibrary
import MBookOPDS

/// Книга, которую будем искать в каталогах (ADR-116): что это, почему и каким запросом.
public struct ReleaseCandidate: Hashable, Sendable {
    public var title: String
    public var authors: [String]
    public var reasons: [ReleaseReason]
    public var link: URL?
    /// Цели, из которых она взялась.
    public var targetIDs: [String]

    public init(title: String, authors: [String], reasons: [ReleaseReason], link: URL? = nil, targetIDs: [String] = []) {
        self.title = title
        self.authors = authors
        self.reasons = reasons
        self.link = link
        self.targetIDs = targetIDs
    }

    public var key: String { ReleaseMatching.key(title: title, authors: authors) }
    public var query: String { ReleaseMatching.query(title: title, authors: authors) }
    /// Запросы по порядку: с фамилией, потом — только название.
    public var queries: [String] { ReleaseMatching.queries(title: title, authors: authors) }
    var matchKey: Duplicates.MatchKey { Duplicates.MatchKey(title: title, authors: authors) }
}

/// Чистые правила новинок (ADR-116): что ждём в цикле, что нового у автора, какая
/// выдача каталога — та самая книга, что уже на полке, о чём уведомлять, когда проверять.
public enum ReleaseMatching {
    /// Ключ находки: название без регистра, «ё» и приписок, том и имя первого автора
    /// (слова по алфавиту — «Лукьяненко Сергей» и «Сергей Лукьяненко» одно).
    public static func key(title: String, authors: [String]) -> String {
        let parsed = Duplicates.title(title)
        let author = authors.lazy.map { AuthorName($0) }.first { !$0.isEmpty }?.key ?? ""
        return parsed.base + "#" + (parsed.volume ?? "") + "|" + author
    }

    /// Запрос в каталог: название без подзаголовка и фамилия первого автора — как у
    /// «Хочу прочитать»: полное имя и серия только сужают выдачу OPDS-поиска.
    public static func query(title: String, authors: [String]) -> String {
        WishlistItem(title: title, authors: authors).searchQuery
    }

    /// Запросы по порядку. Флибуста и её копии ищут книги только по названию — «Девятый
    /// Лукьяненко» там ничего не находит, поэтому без совпадения второй запрос — одно
    /// название; автора сверяем сами. Название из одной-двух букв так не ищем: выдача — шум.
    public static func queries(title: String, authors: [String]) -> [String] {
        let first = query(title: title, authors: authors)
        let bare = BookMatching.withoutSubtitle(title).trimmingCharacters(in: .whitespaces)
        guard bare.count >= 3, bare != first else { return [first] }
        return [first, bare]
    }

    /// В выдаче есть эта книга — найдена она или уже на полке, второй запрос не нужен.
    public static func contains(_ candidate: ReleaseCandidate, in hits: [FederatedSearch.Hit]) -> Bool {
        hits.contains { sameBook(candidate.title, candidate.authors, $0.entry.title, $0.entry.authors) }
    }

    // MARK: - Циклы

    /// Цикл автора на FantLab, который и есть цикл с полки: больше всего книг полки
    /// узнаётся в его составе; если ни одна — то же название.
    public static func cycle(for target: SeriesTarget, among cycles: [SeriesListing]) -> SeriesListing? {
        let records = target.records
        let scored = cycles.map { (listing: $0, matched: $0.shelved(in: records).count) }
        if let best = scored.filter({ $0.matched > 0 }).max(by: { $0.matched < $1.matched }) { return best.listing }
        let name = BookMatching.normalizedTitle(target.name)
        return cycles.first { BookMatching.normalizedTitle($0.ref.name) == name }
    }

    /// Что ждём в цикле: следующая по номеру книга после старшей на полке. Номер — по
    /// составу цикла на FantLab, если книги полки в нём узнаются по названию (нумерация
    /// издательства в FB2 бывает другой); иначе — по номеру из книги. Цикл кончился —
    /// nil; следующая ещё не издана — ожидание без кандидата.
    public static func next(in listing: SeriesListing, for target: SeriesTarget) -> (wait: ReleaseCheckState.SeriesWait?, candidate: ReleaseCandidate?) {
        let numbered = listing.entries.filter { !$0.isExtra && $0.index != nil }
        let shelved = listing.shelved(in: target.records)
        let matched = numbered.filter { shelved[$0.id] != nil }.compactMap(\.index).max()
        let after: Int
        if let matched {
            after = Int(matched.rounded(.down))
        } else if let highest = target.highest {
            after = Int(highest.rounded(.down))
        } else {
            return (nil, nil)
        }
        guard let entry = numbered.first(where: { Int($0.index!.rounded(.down)) == after + 1 }) else { return (nil, nil) }
        let total = numbered.count
        let wait = ReleaseCheckState.SeriesWait(title: entry.title, index: after + 1, total: total, isPublished: !entry.isUnpublished)
        guard !entry.isUnpublished else { return (wait, nil) }
        let candidate = ReleaseCandidate(
            title: entry.title, authors: entry.authors.isEmpty ? target.authors : entry.authors,
            reasons: [.nextInSeries(series: target.name, index: after + 1, total: total)],
            link: entry.link, targetIDs: [target.id]
        )
        return (wait, candidate)
    }

    // MARK: - Авторы

    /// Сколько последних лет — «новинка»: этот год и прошлый.
    public static let recentYears = 1
    /// Книг автора за проход — не больше: у плодовитого автора за два года их бывает много.
    public static let worksPerAuthor = 5

    /// Новые книги автора: изданные в этом или прошлом году — или появившиеся в
    /// библиографии с прошлой проверки (`known` — что уже было; nil — первая проверка:
    /// тогда только свежие, иначе вся библиография стала бы «новой»). Возвращает и что
    /// запомнить: всё изданное.
    public static func newWorks(
        _ bibliography: AuthorBibliography, for target: AuthorTarget, known: Set<String>?, year: Int
    ) -> (candidates: [ReleaseCandidate], known: [String]) {
        let published = bibliography.works.filter(\.isPublished)
        let fresh = published.filter { work in
            let recent = (work.year ?? 0) >= year - recentYears
            guard let known else { return recent }
            return recent || !known.contains(work.id)
        }
        // Свежие первыми; один роман бывает и сборником с тем же названием — одна книга.
        var seen = Set<String>()
        let candidates = fresh
            .sorted { ($0.year ?? .max, $0.id) > ($1.year ?? .max, $1.id) }
            .filter { seen.insert(Duplicates.title($0.title).base).inserted }
            .prefix(worksPerAuthor)
            .map { work in
                ReleaseCandidate(title: work.title, authors: work.authors, reasons: [.newByAuthor(author: target.name, year: work.year)],
                                 link: work.link, targetIDs: [target.id])
            }
        let remembered = Set(known ?? []).union(published.map(\.id))
        return (Array(candidates), remembered.sorted())
    }

    // MARK: - «Хочу прочитать»

    public static func candidate(_ item: WishlistItem) -> ReleaseCandidate {
        ReleaseCandidate(title: item.title, authors: item.authors, reasons: [.wishlist], link: item.link,
                         targetIDs: [ReleaseTargets.wishID(item)])
    }

    // MARK: - Сопоставление

    /// Та же книга: ключ дубликатов (название, том, общая фамилия) — или совпадение, как
    /// у «Хочу прочитать» (подзаголовок необязателен), если тома те же.
    public static func sameBook(_ title: String, _ authors: [String], _ otherTitle: String, _ otherAuthors: [String]) -> Bool {
        if Duplicates.sameBook(Duplicates.MatchKey(title: title, authors: authors),
                               Duplicates.MatchKey(title: otherTitle, authors: otherAuthors)) { return true }
        guard Duplicates.title(title).volume == Duplicates.title(otherTitle).volume else { return false }
        return BookMatching.matches(BookMatching.Key(title: title, authors: authors), BookMatching.Key(title: otherTitle, authors: otherAuthors))
    }

    /// Кандидаты об одной книге (цикл и автор, автор и «Хочу прочитать») — один, с
    /// причинами всех. Название и авторы — у первого по порядку причин.
    public static func merged(_ candidates: [ReleaseCandidate]) -> [ReleaseCandidate] {
        var result: [ReleaseCandidate] = []
        for candidate in candidates.sorted(by: { ($0.reasons.map(\.rank).min() ?? 9) < ($1.reasons.map(\.rank).min() ?? 9) }) {
            if let index = result.firstIndex(where: { sameBook($0.title, $0.authors, candidate.title, candidate.authors) }) {
                for reason in candidate.reasons where !result[index].reasons.contains(reason) { result[index].reasons.append(reason) }
                for id in candidate.targetIDs where !result[index].targetIDs.contains(id) { result[index].targetIDs.append(id) }
                result[index].link = result[index].link ?? candidate.link
            } else {
                result.append(candidate)
            }
        }
        return result
    }

    /// Книга уже на полке или прочитана (история Goodreads/LiveLib) — тот же ключ, что у
    /// «уже на полке» в общем поиске (ADR-114) и у дубликатов.
    public static func isShelved(_ title: String, _ authors: [String], shelf: Duplicates.ShelfIndex) -> Bool {
        shelf.book(matching: Duplicates.MatchKey(title: title, authors: authors)) != nil
    }

    /// Находка из выдачи каталогов: выдачи, где та же книга, — её предложения (лучший
    /// формат первым). Нет такой книги, нечего скачать или она уже на полке под
    /// названием каталога — nil.
    public static func finding(
        _ candidate: ReleaseCandidate, hits: [FederatedSearch.Hit], shelf: Duplicates.ShelfIndex, now: Date
    ) -> ReleaseFinding? {
        let same = hits.filter { sameBook(candidate.title, candidate.authors, $0.entry.title, $0.entry.authors) }
        guard !same.isEmpty else { return nil }
        if same.contains(where: { isShelved($0.entry.title, $0.entry.authors, shelf: shelf) }) { return nil }
        let offers = FederatedSearch.Merged(hits: same).offers.map { offer in
            ReleaseOffer(catalog: offer.catalog, url: offer.acquisition.url, format: offer.format.title, title: offer.entry.title)
        }
        guard !offers.isEmpty else { return nil }
        return ReleaseFinding(id: candidate.key, title: candidate.title, authors: candidate.authors, reasons: candidate.reasons,
                              offers: offers, foundAt: now, link: candidate.link)
    }

    // MARK: - Список и уведомления

    /// Находка держится в списке, пока её не обновят, — не дольше.
    public static let findingLifetime: TimeInterval = 90 * 86400

    /// Список «Новое для вас» после прохода: новые находки заменяют прежние с тем же
    /// ключом (дата первой находки сохраняется), остальные прежние остаются; уходит то,
    /// что уже на полке, скрыто или давно не находилось. Порядок — по причине, потом свежие.
    public static func updated(
        _ old: [ReleaseFinding], with new: [ReleaseFinding], shelf: Duplicates.ShelfIndex, marks: ReleaseMarks, now: Date
    ) -> [ReleaseFinding] {
        var byID: [String: ReleaseFinding] = [:]
        for finding in old { byID[finding.id] = finding }
        for var finding in new {
            if let previous = byID[finding.id] { finding.foundAt = min(previous.foundAt, finding.foundAt) }
            finding.seenAt = now
            byID[finding.id] = finding
        }
        return byID.values
            .filter { finding in
                guard marks.hidden[finding.id] == nil, !isShelved(finding.title, finding.authors, shelf: shelf) else { return false }
                return now.timeIntervalSince(finding.seenAt ?? finding.foundAt) < findingLifetime
            }
            .sorted { a, b in
                (a.primaryReason.rank, b.foundAt, a.title) < (b.primaryReason.rank, a.foundAt, b.title)
            }
    }

    /// О чём уведомить: не скрыто, никто ещё не уведомлял (на любом устройстве) и не
    /// качается сейчас.
    public static func notices(_ findings: [ReleaseFinding], marks: ReleaseMarks, isDownloading: (URL) -> Bool = { _ in false }) -> [ReleaseFinding] {
        findings.filter { finding in
            marks.hidden[finding.id] == nil && marks.announced[finding.id] == nil
                && !finding.offers.contains { isDownloading($0.url) }
        }
    }

    /// Одно сводное уведомление на проверку: заголовок и до трёх строк, остальное — «и ещё N».
    public static func noticeText(_ fresh: [ReleaseFinding]) -> (title: String, body: String)? {
        guard !fresh.isEmpty else { return nil }
        var lines = fresh.prefix(3).map(\.noticeLine)
        if fresh.count > 3 { lines.append(String(localized: "И ещё книг: \(fresh.count - 3)")) }
        return (String(localized: "Новое для вас"), lines.joined(separator: "\n"))
    }
}

/// Когда проверять новинки (ADR-116): раз в неделю; прерванный сроком проход —
/// продолжить, но не раньше, чем через час.
public enum ReleaseSchedule {
    public static let interval: TimeInterval = 7 * 86400
    public static let resumeAfter: TimeInterval = 3600
    /// Цель, проверенная меньше 6 дней назад, в недельный проход не берётся: запас на то,
    /// что проходы сдвигаются.
    public static let targetInterval: TimeInterval = 6 * 86400

    public static func isDue(_ state: ReleaseCheckState, now: Date) -> Bool {
        guard let ranAt = state.ranAt else { return true }
        if let completed = state.completedAt, completed >= ranAt {
            return now.timeIntervalSince(completed) >= interval
        }
        return now.timeIntervalSince(ranAt) >= resumeAfter
    }

    /// Цели прохода по порядку: ни разу не проверенные, потом давние. `force` («Проверить
    /// сейчас») — все, в том же порядке.
    public static func due(_ ids: [String], checked: [String: Date], now: Date, force: Bool = false) -> [String] {
        let unique = ReleaseTargets.orderedUnique(ids)
        let list = force ? unique : unique.filter { id in
            checked[id].map { now.timeIntervalSince($0) >= targetInterval } ?? true
        }
        return list.enumerated().sorted { a, b in
            switch (checked[a.element], checked[b.element]) {
            case (nil, nil): return a.offset < b.offset
            case (nil, _): return true
            case (_, nil): return false
            case let (x?, y?): return x == y ? a.offset < b.offset : x < y
            }
        }
        .map(\.element)
    }
}
