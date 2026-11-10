import Accelerate
import Foundation

extension ReadNext {
    /// Книга, которой поставили оценку: с полки (дочитанная) или из истории чтения (ADR-056).
    struct Rated {
        let title: String
        let rating: Int
        /// 5 — 1, 4 — 0,8: пятёрка весит больше.
        let weight: Double
        /// Авторы и теги — номерами в словарях подбора: сравнений тысячи на кандидата.
        let authors: Set<Int>
        let series: String?
        let tags: Set<Int>
        /// Сумма редкости тегов.
        let tagWeight: Double
        let bookID: UUID?
    }

    /// Автор, цикл и теги кандидата номерами словарей подбора.
    struct Features {
        let authors: Set<Int>
        let tags: [Int]
        let tagWeight: Double
        let series: String?
    }

    // MARK: Вес признаков (ADR-121)

    static let baseNextInSeries = 0.55
    static let baseInProgress = 0.45
    static let baseAbandoned = 0.3
    static let baseUnread = 0.2
    static let deadlineBonus = 0.8
    static let similarityWeight = 0.9
    static let dislikeWeight = 0.4
    static let timeWeight = 0.7
    static let shortWeight = 0.6
    static let heavinessWeight = 0.7
    static let recentWeight = 0.2
    /// Причина сходства показывается, если её вклад не меньше этого.
    static let similarityReasonFloor = 0.18

    /// Жанры и теги «полегче» и «посерьёзнее» — по вхождению подстроки в тег.
    static let lightMarkers = [
        "детектив", "иронич", "юмор", "humor", "humour", "комеди", "comedy", "приключен", "adventure", "фэнтези",
        "fantasy", "любовн", "romance", "young adult", "подростк", "детск", "children", "сказк", "fairy", "cozy",
        "уютн", "манга", "manga", "комикс", "comic", "фанфик", "fanfic", "боевик", "action", "триллер", "thriller",
        "mystery", "ромком", "легк", "развлекат",
    ]
    static let heavyMarkers = [
        "классическ", "classic", "философ", "philosoph", "поэз", "poetry", "модерн", "modernis", "интеллектуальн",
        "literary fiction", "психологическ", "социальн", "антиутоп", "dystop", "трагед", "tragedy", "эпопе",
    ]

    struct Scorer {
        let request: ReadNextRequest
        let context: ReadNextContext
        let liked: [Rated]
        let disliked: [Rated]
        private let likedIndex: Index
        private let dislikedIndex: Index
        /// Теги полки по номеру: название и редкость. Общий для всех «роман» почти ничего не говорит.
        private let tagNames: [String]
        private let idf: [Double]
        /// Авторы оценённых книг: только с ними и есть что сравнивать.
        private let authorIDs: [String: Int]
        /// Тег как на полке → номер: ключ тега (`tagKey`) считается раз на тег, а не на книгу.
        private let rawTagIDs: [String: Int]
        /// Тег как на полке → «лёгкий», «тяжёлый», признаки нон-фикшна; только если просили
        /// полегче или посерьёзнее. Подстроки ищутся раз на тег, а не на каждую книгу.
        private let markers: [String: Markers]
        private let days: DayCounter
        /// Векторы аннотаций понравившихся подряд (строка — книга): сходство с кандидатом —
        /// одно умножение матрицы на вектор.
        private let likedMatrix: [Float]
        private let likedRows: [Int]
        private let dimension: Int
        /// Счётчики сходства на кандидата: одни на весь подбор, после кандидата обнуляются
        /// только тронутые — не выделять и не чистить сотни ячеек на каждую книгу.
        private let scratch: Scratch

        final class Scratch {
            var seen: [Bool]
            var common: [Double]
            var author: [Double]
            var genre: [Int]
            var touched: [Int] = []

            init(count: Int) {
                seen = Array(repeating: false, count: count)
                common = Array(repeating: 0, count: count)
                author = Array(repeating: 0, count: count)
                genre = Array(repeating: -1, count: count)
            }

            func touch(_ item: Int) {
                if !seen[item] { seen[item] = true; touched.append(item) }
            }

            func reset() {
                for item in touched { seen[item] = false; common[item] = 0; author[item] = 0; genre[item] = -1 }
                touched.removeAll(keepingCapacity: true)
            }
        }
        /// Знаков в секунду.
        private let pace: Double
        let hasLikedVectors: Bool

        struct Markers {
            var light = false
            var heavy = false
            /// Подстроки `NonfictionGenre` (ADR-110): явная пометка, художественное, признак нон-фикшна.
            var explicit = false
            var fiction = false
            var positive = false
        }

        /// То же, что `NonfictionGenre.isLikely`, по готовым признакам тегов.
        static func isNonfiction(_ flags: [Markers]) -> Bool {
            flags.contains { $0.explicit } || !flags.contains { $0.fiction } && flags.contains { $0.positive }
        }

        struct Index {
            var byAuthor: [Int: [Int]] = [:]
            var byTag: [Int: [Int]] = [:]
            var bySeries: [String: [Int]] = [:]

            init(_ list: [Rated]) {
                for (index, item) in list.enumerated() {
                    for author in item.authors { byAuthor[author, default: []].append(index) }
                    for tag in item.tags { byTag[tag, default: []].append(index) }
                    if let series = item.series { bySeries[series, default: []].append(index) }
                }
            }

        }

        init(books: [BookRecord], request: ReadNextRequest, context: ReadNextContext) {
            self.request = request
            self.context = context
            pace = context.reading.charactersPerSecond ?? ReadingProfile.defaultPace

            days = DayCounter(now: context.now, calendar: context.calendar)
            var tagged = 0
            var rawTagIDs: [String: Int] = [:]
            var tagIDs: [String: Int] = [:]
            var tagNames: [String] = []
            var frequency: [Int] = []
            for book in books {
                guard let raw = book.tags, !raw.isEmpty else { continue }
                var ids: [Int] = []
                for tag in raw {
                    if let id = rawTagIDs[tag] {
                        if !ids.contains(id) { ids.append(id) }
                        continue
                    }
                    guard let key = ReadNext.tagKey(tag) else { continue }
                    let id: Int
                    if let known = tagIDs[key] {
                        id = known
                    } else {
                        id = tagNames.count
                        tagIDs[key] = id
                        tagNames.append(key)
                        frequency.append(0)
                    }
                    rawTagIDs[tag] = id
                    if !ids.contains(id) { ids.append(id) }
                }
                if !ids.isEmpty { tagged += 1 }
                for id in ids { frequency[id] += 1 }
            }
            self.rawTagIDs = rawTagIDs
            let total = Double(tagged + 1)
            let idf = frequency.map { log(total / Double($0 + 1)) + 0.1 }

            var markers: [String: Markers] = [:]
            if request.moods.contains(.lighter) || request.moods.contains(.serious) {
                for book in books {
                    for tag in book.tags ?? [] where markers[tag] == nil {
                        let lower = tag.lowercased(), key = ReadNext.folded(tag)
                        markers[tag] = Markers(
                            light: lightMarkers.contains { key.contains($0) }, heavy: heavyMarkers.contains { key.contains($0) },
                            explicit: NonfictionGenre.explicit.contains { lower.contains($0) },
                            fiction: NonfictionGenre.fiction.contains { lower.contains($0) },
                            positive: NonfictionGenre.positive.contains { lower.contains($0) }
                        )
                    }
                }
            }
            self.markers = markers

            var authorIDs: [String: Int] = [:]
            func rated(title: String, rating: Int, authors: [String], series: String?, tags: Set<Int>, bookID: UUID?) -> Rated {
                var ids = Set<Int>()
                for key in authors.compactMap(ReadNext.authorKey) {
                    if let id = authorIDs[key] {
                        ids.insert(id)
                    } else {
                        ids.insert(authorIDs.count)
                        authorIDs[key] = authorIDs.count
                    }
                }
                return Rated(title: title, rating: rating, weight: rating >= 5 ? 1 : 0.8, authors: ids,
                             series: series, tags: tags, tagWeight: tags.reduce(0) { $0 + idf[$1] }, bookID: bookID)
            }

            var liked: [Rated] = []
            var disliked: [Rated] = []
            var seen = Set<String>()
            // Свежие оценки первыми: при равном сходстве в причине — то, что читали недавно.
            let ratedBooks = books.filter { $0.isFinished && $0.rating != nil }
                .map { ($0, $0.finishedAt ?? $0.addedAt, $0.id.uuidString) }
                .sorted { ($0.1, $0.2) > ($1.1, $1.2) }.map(\.0)
            for book in ratedBooks {
                guard let rating = book.rating else { continue }
                seen.insert(Self.titleKey(book.title, book.authors))
                guard rating >= 4 || rating <= 2 else { continue }
                let item = rated(title: book.title, rating: rating, authors: book.authors, series: Shelf.seriesKey(book.series),
                                 tags: Set((book.tags ?? []).compactMap { rawTagIDs[$0] }), bookID: book.id)
                if rating >= 4 { liked.append(item) } else { disliked.append(item) }
            }
            let history = context.history.filter { $0.rating != nil }
                .sorted { ($0.finishedAt ?? $0.addedAt, $0.id.uuidString) > ($1.finishedAt ?? $1.addedAt, $1.id.uuidString) }
            for entry in history {
                guard let rating = entry.rating, seen.insert(Self.titleKey(entry.title, entry.authors)).inserted,
                      rating >= 4 || rating <= 2 else { continue }
                let item = rated(title: entry.title, rating: rating, authors: entry.authors, series: nil, tags: [], bookID: nil)
                if rating >= 4 { liked.append(item) } else { disliked.append(item) }
            }
            self.tagNames = tagNames
            self.idf = idf
            self.authorIDs = authorIDs
            self.liked = liked
            self.disliked = disliked
            likedIndex = Index(liked)
            dislikedIndex = Index(disliked)

            var matrix: [Float] = []
            var rows: [Int] = []
            var dimension = 0
            if !context.vectors.isEmpty {
                for (index, item) in liked.enumerated() {
                    guard let id = item.bookID, let vector = context.vectors[id], !vector.isEmpty else { continue }
                    if dimension == 0 { dimension = vector.count }
                    guard vector.count == dimension else { continue }
                    rows.append(index)
                    matrix.append(contentsOf: vector)
                }
            }
            scratch = Scratch(count: max(liked.count, disliked.count))
            likedMatrix = matrix
            likedRows = rows
            self.dimension = dimension
            hasLikedVectors = !rows.isEmpty
        }

        func features(_ book: BookRecord) -> Features {
            let tags = Set((book.tags ?? []).compactMap { rawTagIDs[$0] }).sorted()
            return Features(
                authors: Set(book.authors.compactMap { ReadNext.authorKey($0).flatMap { authorIDs[$0] } }),
                tags: tags, tagWeight: tags.reduce(0) { $0 + idf[$1] }, series: Shelf.seriesKey(book.series)
            )
        }

        static func titleKey(_ title: String, _ authors: [String]) -> String {
            title.lowercased().trimmingCharacters(in: .whitespaces) + "|" + (authors.first.flatMap(ReadNext.authorKey) ?? "")
        }

        // MARK: Время

        private func totalCharacters(_ book: BookRecord) -> Double? {
            if let outline = context.outlines[book.id] {
                let sum = outline.spineCharacters.reduce(0, +)
                if sum > 0 { return Double(sum) }
            }
            return ReadingProfile.estimatedCharacters(book)
        }

        /// Минут на долю книги: аудио — по длительности, читанная книга — по своему темпу на ней,
        /// иначе знаки (из глав, если книгу открывали, или по размеру файла) на общий темп.
        func minutes(_ book: BookRecord, fraction: Double) -> Double? {
            let fraction = min(max(fraction, 0), 1)
            if book.format.isAudio { return book.audioDuration.map { $0 * fraction / 60 } }
            if let seconds = context.reading.secondsPerBook[book.id] { return seconds * fraction / 60 }
            guard let characters = totalCharacters(book) else { return nil }
            return characters * fraction / pace / 60
        }

        func minutesLeft(_ book: BookRecord) -> Double? { minutes(book, fraction: 1 - book.progression) }

        /// Глава, где остановились, и минут до её конца — у начатых книг с главами.
        func chapter(_ book: BookRecord) -> (title: String?, minutes: Double?)? {
            guard book.progression > startedAbove, let outline = context.outlines[book.id],
                  let index = outline.chapterIndex(at: book.progression) else { return nil }
            let chapter = outline.chapters[index]
            let title = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return (title.isEmpty ? nil : title, minutes(book, fraction: chapter.end - book.progression))
        }

        // MARK: Оценка

        func score(_ candidate: Candidate) -> Scored {
            let book = candidate.book
            let moods = request.moods
            var total = 0.0
            var reasons: [Weighed] = []
            let left = minutesLeft(book)
            let place = chapter(book)
            let percent = Int((book.progression * 100).rounded())
            var seriesName: String { book.series.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") } ?? "" }

            switch candidate.kind {
            case .nextInSeries:
                let base = baseNextInSeries + (moods.contains(.series) ? 0.3 : 0)
                total += base
                reasons.append(Weighed(reason: .nextInSeries(series: seriesName), rank: 1, weight: base))
            case .abandoned:
                let days = candidate.lastTouched.map(self.days.since)
                // Брошенная больше года назад — скорее всего, разонравилась.
                let base = baseAbandoned - ((days ?? 0) > 365 ? 0.1 : 0) + (moods.contains(.continueStarted) ? 0.3 : 0)
                total += base
                reasons.append(Weighed(reason: .abandoned(percent: percent, days: days, chapter: place?.title), rank: 1, weight: base))
            case .inProgress:
                let base = baseInProgress + (moods.contains(.continueStarted) ? 0.3 : 0)
                total += base
                reasons.append(Weighed(reason: .inProgress(percent: percent, chapter: place?.title), rank: 1, weight: base))
            case .unread:
                total += baseUnread
            }
            if candidate.seriesStart {
                let bonus = moods.contains(.series) ? 0.15 : 0
                total += bonus
                reasons.append(Weighed(reason: .seriesStart(series: seriesName), rank: 2, weight: max(bonus, 0.05)))
            }

            // Срок «дочитать к» (ADR-088) — сами просили: такие книги выдаются первыми.
            let deadline = book.deadline?.date(calendar: context.calendar)
            if let deadline {
                total += deadlineBonus
                reasons.append(Weighed(reason: .deadline(deadline), rank: 0, weight: deadlineBonus))
            }

            // Время: дочитать целиком или до конца главы за выбранное.
            var timeReason: ReadNextReason?
            if let budget = request.time.minutes {
                let fit: Double
                if let left, left <= budget * 1.15 {
                    fit = left >= budget * 0.25 ? 1 : 0.75
                    timeReason = .finishFits(minutes: ReadNextText.rounded(minutes: left))
                } else if let minutes = place?.minutes, minutes <= budget * 1.15, minutes >= max(3, budget * 0.2) {
                    fit = 0.85
                    timeReason = .chapterFits(minutes: ReadNextText.rounded(minutes: minutes))
                } else if left == nil {
                    fit = 0.35
                } else {
                    // Длинная книга: на вечер — нормально, на 15 минут — нет.
                    fit = budget <= 30 ? 0.1 : budget <= 60 ? 0.3 : 0.5
                }
                total += timeWeight * fit
            }

            if moods.contains(.shorter) {
                let shortness = left.map { min(max(1 - log10(max($0, 1) / 20) / log10(60), 0), 1) } ?? 0.3
                total += shortWeight * shortness
                if let left, left <= 180 {
                    reasons.append(Weighed(reason: .short(minutes: ReadNextText.rounded(minutes: left)), rank: 2,
                                           weight: shortWeight * shortness))
                }
            }

            if moods.contains(.lighter) || moods.contains(.serious) {
                let weight = heaviness(book)
                if moods.contains(.lighter) {
                    total += heavinessWeight * (1 - weight.value)
                    if weight.value <= 0.4, let label = weight.light {
                        reasons.append(Weighed(reason: .light(label), rank: 2, weight: heavinessWeight * (1 - weight.value)))
                    }
                } else {
                    total += heavinessWeight * weight.value
                    if weight.value >= 0.6, let label = weight.heavy {
                        reasons.append(Weighed(reason: .serious(label), rank: 2, weight: heavinessWeight * weight.value))
                    }
                }
            }

            if moods.contains(.foreign), let code = book.language.map(ReadNext.baseLanguage) {
                let level = context.difficulty[book.id]
                let bonus: Double = switch level {
                case .fit: 0.3
                case .easy: 0.25
                case .hard: 0.1
                case nil: 0.15
                }
                total += bonus
                reasons.append(Weighed(reason: .foreign(language: code, level: level), rank: 2, weight: bonus))
            }

            // Недавно добавленная — интерес ещё свежий.
            let addedDays = days.since(book.addedAt)
            let recent = recentWeight * max(0, 1 - Double(addedDays) / 60)
            total += recent
            if addedDays <= 14 {
                reasons.append(Weighed(reason: .added(days: addedDays), rank: 2, weight: recent))
            }

            // Сходство с тем, что понравилось, и с тем, что нет.
            let features = features(book)
            let dislike = likeness(features, disliked, dislikedIndex).map { Self.combine($0.author, $0.tags, 0) }.max() ?? 0
            total -= dislikeWeight * dislike

            var scored = Scored(
                candidate: candidate, score: total, reasons: reasons, timeReason: timeReason, minutesLeft: left,
                deadline: deadline, series: features.series,
                genre: book.tags?.first.flatMap { rawTagIDs[$0] }, similarity: 0
            )
            applySimilarity(&scored, likeness: likeness(features), vectors: [:])
            return scored
        }

        /// Понравившиеся, с которыми есть общее: автор, цикл, жанр.
        private func likeness(_ features: Features) -> [Likeness] {
            likeness(features, liked, likedIndex)
        }

        /// Сходство со всеми оценёнными, у которых есть общее с кандидатом, — одним проходом по
        /// спискам указателя: общие теги складываются в массив, без множеств на каждую пару.
        private func likeness(_ features: Features, _ list: [Rated], _ index: Index) -> [Likeness] {
            guard !list.isEmpty else { return [] }
            let s = scratch
            defer { s.reset() }
            for tag in features.tags {
                for item in index.byTag[tag] ?? [] {
                    s.touch(item)
                    s.common[item] += idf[tag]
                    // В причине — самый редкий из общих жанров: он и объясняет сходство.
                    let current = s.genre[item]
                    if current < 0 || idf[tag] > idf[current] || idf[tag] == idf[current] && tagNames[tag] < tagNames[current] {
                        s.genre[item] = tag
                    }
                }
            }
            for name in features.authors {
                for item in index.byAuthor[name] ?? [] {
                    s.touch(item)
                    s.author[item] = max(s.author[item], 0.75)
                }
            }
            if let series = features.series {
                for item in index.bySeries[series] ?? [] {
                    s.touch(item)
                    s.author[item] = 1
                }
            }
            s.touched.sort()
            return s.touched.map { item in
                guard s.common[item] > 0 else { return Likeness(index: item, author: s.author[item], tags: 0, genre: nil) }
                let union = features.tagWeight + list[item].tagWeight - s.common[item]
                let value = union > 0 ? min(0.7, 0.9 * s.common[item] / union) : 0
                return Likeness(index: item, author: s.author[item], tags: value, genre: s.genre[item])
            }
        }

        /// «Или»: любое из совпадений делает книги похожими, вместе — ещё похожее.
        static func combine(_ author: Double, _ tags: Double, _ annotation: Double) -> Double {
            1 - (1 - author) * (1 - tags) * (1 - annotation)
        }

        /// Аннотация → вклад: косинус центрированных векторов 0,2 и ниже — ничего, 0,6 — 0,6.
        static func annotationPart(_ cosine: Double) -> Double {
            min(max((cosine - 0.2) / 0.4, 0), 1) * 0.6
        }

        /// Лучшая из понравившихся: вклад в оценку и причина (если вклад заметный).
        private func applySimilarity(_ scored: inout Scored, likeness: [Likeness], vectors: [Int: Double]) {
            var best: (likeness: Likeness, annotation: Double, value: Double)?
            var indices = likeness
            // Понравившиеся, похожие только аннотацией, — тоже кандидаты в «похожа на».
            for index in vectors.keys.sorted() where !indices.contains(where: { $0.index == index }) {
                indices.append(Likeness(index: index, author: 0, tags: 0, genre: nil))
            }
            for item in indices {
                let annotation = vectors[item.index] ?? 0
                let value = Self.combine(item.author, item.tags, annotation) * liked[item.index].weight
                if best.map({ value > $0.value }) ?? (value > 0) { best = (item, annotation, value) }
            }
            scored.score -= scored.similarity
            scored.reasons.removeAll(where: \.isSimilarity)
            scored.similarity = similarityWeight * (best?.value ?? 0)
            scored.score += scored.similarity
            guard let best, scored.similarity >= similarityReasonFloor else { return }
            let item = liked[best.likeness.index]
            // Следующая в цикле той же книги — уже сказано в причине цикла.
            if best.likeness.author == 1, scored.candidate.kind == .nextInSeries { return }
            let reason: ReadNextReason
            if best.likeness.author >= max(best.likeness.tags, best.annotation), best.likeness.author > 0 {
                reason = .sameAuthor(title: item.title, rating: item.rating)
            } else {
                reason = .similar(title: item.title, rating: item.rating,
                                  genre: best.likeness.tags >= best.annotation ? best.likeness.genre.map { tagNames[$0] } : nil)
            }
            scored.reasons.append(Weighed(reason: reason, rank: 2, weight: scored.similarity, isSimilarity: true))
        }

        /// Второй проход для лучших: сходство аннотаций с понравившимися.
        func addEmbedding(to scored: inout Scored) {
            let id = scored.candidate.book.id
            guard dimension > 0, let own = context.vectors[id], own.count == dimension else { return }
            var cosines = [Float](repeating: 0, count: likedRows.count)
            vDSP_mmul(likedMatrix, 1, own, 1, &cosines, 1, vDSP_Length(likedRows.count), 1, vDSP_Length(dimension))
            var parts: [Int: Double] = [:]
            for (row, index) in likedRows.enumerated() where liked[index].bookID != id {
                let part = Self.annotationPart(Double(cosines[row]))
                if part > 0 { parts[index] = part }
            }
            guard !parts.isEmpty else { return }
            applySimilarity(&scored, likeness: likeness(features(scored.candidate.book)), vectors: parts)
        }

        // MARK: Тяжесть

        /// 0 — лёгкое, 1 — тяжёлое: среднее того, что известно, — жанры, вид, сложность языка,
        /// длина, ваш темп на этой книге. Ничего не известно — середина.
        func heaviness(_ book: BookRecord) -> (value: Double, light: String?, heavy: String?) {
            var signals: [Double] = []
            var light: String?
            var heavy: String?
            let tags = book.tags ?? []
            let flags = tags.map { markers[$0] ?? Markers() }
            let lightTag = tags.indices.first { flags[$0].light }.map { tags[$0].lowercased() }
            var heavyTag = tags.indices.first { flags[$0].heavy }.map { tags[$0].lowercased() }
            // Нон-фикшн (ADR-110) — тоже «посерьёзнее»; в причине — тег, по которому узнали.
            if heavyTag == nil, Self.isNonfiction(flags) {
                heavyTag = tags.indices.first { flags[$0].explicit || flags[$0].positive }.map { tags[$0].lowercased() }
                    ?? String(localized: "нон-фикшн")
            }
            switch (lightTag, heavyTag) {
            case let (l?, nil): signals.append(0.2); light = l
            case let (nil, h?): signals.append(0.8); heavy = h
            case (_?, _?): signals.append(0.5)
            case (nil, nil): break
            }
            switch SmartCollection.Kind.of(book) {
            case .comic: signals.append(0.15); light = light ?? String(localized: "комикс")
            case .article: signals.append(0.35)
            case .fanfic: signals.append(0.25); light = light ?? String(localized: "фанфик")
            case .book, .audio: break
            }
            if let level = context.difficulty[book.id] {
                switch level {
                case .easy: signals.append(0.2); light = light ?? String(localized: "простой для вас язык")
                case .fit: signals.append(0.5)
                case .hard: signals.append(0.85); heavy = heavy ?? String(localized: "трудный для вас язык")
                }
            }
            if let total = minutes(book, fraction: 1) {
                signals.append(total <= 120 ? 0.25 : total <= 480 ? 0.45 : total <= 900 ? 0.6 : 0.75)
            }
            // Свой темп на этой книге против обычного: шла заметно медленнее — тяжёлая для вас.
            if let usual = context.reading.charactersPerSecond, let seconds = context.reading.secondsPerBook[book.id],
               seconds > 0, let outline = context.outlines[book.id] {
                let own = Double(outline.spineCharacters.reduce(0, +)) / seconds
                let relative = own / usual
                signals.append(relative < 0.75 ? 0.8 : relative > 1.2 ? 0.3 : 0.5)
            }
            guard !signals.isEmpty else { return (0.5, nil, nil) }
            return (signals.reduce(0, +) / Double(signals.count), light, heavy)
        }
    }

    // MARK: Выдача

    /// 1–2 причины: сначала срок и состояние книги, затем самая весомая; если просили
    /// время и книга в него укладывается — вторая причина про время.
    static func pick(_ scored: Scored, request: ReadNextRequest, days: DayCounter) -> ReadNextPick {
        let ordered = scored.reasons.enumerated().sorted { a, b in
            if a.element.rank != b.element.rank { return a.element.rank < b.element.rank }
            if a.element.weight != b.element.weight { return a.element.weight > b.element.weight }
            return a.offset < b.offset
        }.map(\.element.reason)
        var reasons = Array(ordered.prefix(1))
        if request.time.minutes != nil, let time = scored.timeReason {
            reasons.append(time)
        } else if ordered.count > 1 {
            reasons.append(ordered[1])
        }
        if reasons.isEmpty {
            reasons = [.added(days: days.since(scored.candidate.book.addedAt))]
        }
        let book = scored.candidate.book
        return ReadNextPick(
            book: book, kind: scored.candidate.kind, score: scored.score, reasons: reasons,
            minutesLeft: scored.minutesLeft,
            remindsBeforeReading: scored.candidate.kind == .abandoned && ReadNext.supportsReminder(book)
        )
    }
}
