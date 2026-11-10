import CoreGraphics
import Foundation

/// Строка, распознанная на снимке шкафа (ADR-119). Корешки стоят боком, поэтому текст
/// ищется в трёх положениях снимка, а рамка каждой строки возвращается в координаты
/// исходного снимка.
public struct ShelfTextLine: Hashable, Sendable {
    public enum Orientation: String, Hashable, Sendable {
        /// Обычная строка: книга лежит или надпись на корешке поперёк.
        case horizontal
        /// Читается снизу вверх — так подписывают корешки русские и европейские издания.
        case up
        /// Сверху вниз — английские и американские.
        case down

        public var isVertical: Bool { self != .horizontal }
    }

    public var text: String
    /// Рамка в долях снимка, начало — левый верхний угол.
    public var box: CGRect
    public var orientation: Orientation
    public var confidence: Double

    public init(text: String, box: CGRect, orientation: Orientation, confidence: Double = 1) {
        self.text = text
        self.box = box
        self.orientation = orientation
        self.confidence = confidence
    }
}

/// Корешок: строки одной книги в порядке чтения.
public struct ShelfSpine: Hashable, Identifiable, Sendable {
    /// Номер по порядку на снимке: полка сверху вниз, на полке слева направо.
    public let id: Int
    public var lines: [ShelfTextLine]
    /// Общая рамка в долях снимка.
    public var box: CGRect
    public var orientation: ShelfTextLine.Orientation
    /// Полка на снимке, сверху вниз.
    public var row: Int

    public var text: String { lines.map(\.text).joined(separator: " ") }
}

/// Строки → корешки. Геометрия, а не смысл: строки одного корешка лежат вдоль одной оси
/// (автор внизу, название выше) или параллельными столбцами (длинное название в две
/// строки); соседние книги — дальше, чем строки одной книги друг от друга.
public enum ShelfSpines {
    struct Item {
        var line: ShelfTextLine
        /// Рамка в точках снимка — чтобы толщина строки и зазоры сравнивались в одних единицах.
        var rect: CGRect
        /// Толщина строки поперёк текста — высота букв.
        var thickness: CGFloat { line.orientation.isVertical ? rect.width : rect.height }
        /// Длина строки вдоль текста.
        var length: CGFloat { line.orientation.isVertical ? rect.height : rect.width }
        var letters: Int { line.text.filter(\.isLetter).count }
    }

    public static func group(_ lines: [ShelfTextLine], imageSize: CGSize) -> [ShelfSpine] {
        let size = CGSize(width: max(imageSize.width, 1), height: max(imageSize.height, 1))
        let items = clean(lines.map { line in
            Item(line: line, rect: CGRect(x: line.box.minX * size.width, y: line.box.minY * size.height,
                                          width: line.box.width * size.width, height: line.box.height * size.height))
        })
        let vertical = items.filter { $0.line.orientation.isVertical }
        var groups = mergedAlongAxis(clusters(vertical, size: size, linked: verticalLinked), size: size)
        var loose: [Item] = []
        for item in items where !item.line.orientation.isVertical {
            if let index = host(for: item, in: groups) { groups[index].append(item) } else { loose.append(item) }
        }
        groups += clusters(loose, size: size, linked: horizontalLinked)
        return arrange(groups, size: size)
    }

    // MARK: Чистка

    /// Мусор и повторы: строка короче двух букв, неуверенная, не той формы (вертикальная
    /// строка шире своей высоты — это распознавание поперёк текста); одна и та же надпись,
    /// найденная в двух положениях снимка, — остаётся уверенная и длинная.
    static func clean(_ items: [Item]) -> [Item] {
        let plausible = items.compactMap { item -> Item? in
            var item = item
            item.line.text = item.line.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard item.letters >= 2, item.line.confidence >= 0.3, item.rect.width > 0, item.rect.height > 0 else { return nil }
            if item.line.text.count >= 4, item.length < item.thickness * 0.9 { return nil }
            return item
        }
        let ranked = plausible.sorted { quality($0) > quality($1) }
        var kept: [Item] = []
        for item in ranked {
            let duplicate = kept.contains { other in
                let overlap = other.rect.intersection(item.rect)
                guard !overlap.isNull else { return false }
                let smaller = min(other.rect.width * other.rect.height, item.rect.width * item.rect.height)
                return overlap.width * overlap.height >= 0.5 * smaller
            }
            if !duplicate { kept.append(item) }
        }
        return kept
    }

    static func quality(_ item: Item) -> Double {
        item.line.confidence * Double(min(item.letters, 24))
    }

    // MARK: Связи

    /// Две вертикальные строки одного корешка: одного направления и либо на одной оси
    /// (центры рядом поперёк, зазор вдоль не больше трети снимка), либо соседними
    /// столбцами (зазор поперёк меньше половины высоты букв, перекрываются вдоль).
    static func verticalLinked(_ a: Item, _ b: Item, size: CGSize) -> Bool {
        guard a.line.orientation == b.line.orientation else { return false }
        let t = max(a.thickness, b.thickness)
        let alongGap = gap(a.rect.minY, a.rect.maxY, b.rect.minY, b.rect.maxY)
        if abs(a.rect.midX - b.rect.midX) <= 0.6 * t, alongGap <= min(10 * t, 0.3 * size.height) { return true }
        let acrossGap = gap(a.rect.minX, a.rect.maxX, b.rect.minX, b.rect.maxX)
        let alongOverlap = overlap(a.rect.minY, a.rect.maxY, b.rect.minY, b.rect.maxY)
        let similar = max(a.thickness, b.thickness) <= 2.2 * min(a.thickness, b.thickness)
        return similar && acrossGap <= 0.4 * t && alongOverlap >= 0.3 * min(a.length, b.length)
    }

    /// Две горизонтальные строки одной книги: на одной линии рядом (автор и название
    /// на корешке лежащей книги) или одна под другой вплотную.
    static func horizontalLinked(_ a: Item, _ b: Item, size: CGSize) -> Bool {
        let t = max(a.thickness, b.thickness)
        let rowOverlap = overlap(a.rect.minY, a.rect.maxY, b.rect.minY, b.rect.maxY)
        if rowOverlap >= 0.5 * min(a.thickness, b.thickness), gap(a.rect.minX, a.rect.maxX, b.rect.minX, b.rect.maxX) <= 3 * t {
            return true
        }
        let columnOverlap = overlap(a.rect.minX, a.rect.maxX, b.rect.minX, b.rect.maxX)
        return columnOverlap >= 0.3 * min(a.length, b.length) && gap(a.rect.minY, a.rect.maxY, b.rect.minY, b.rect.maxY) <= 0.35 * t
    }

    /// Блоки одного корешка на одной оси: название в два столбца и автор одной строкой
    /// посередине под ним. Пара строк этого не видит (центр автора — между столбцами),
    /// а блоки целиком — видят: их полосы поперёк перекрываются, центры рядом.
    static func mergedAlongAxis(_ groups: [[Item]], size: CGSize) -> [[Item]] {
        var groups = groups
        var merged = true
        while merged {
            merged = false
            outer: for i in groups.indices {
                for j in groups.indices where j > i {
                    guard groups[i].first?.line.orientation == groups[j].first?.line.orientation else { continue }
                    let a = union(groups[i].map(\.rect)), b = union(groups[j].map(\.rect))
                    let t = (groups[i] + groups[j]).map(\.thickness).max() ?? 0
                    let across = overlap(a.minX, a.maxX, b.minX, b.maxX)
                    guard across >= 0.5 * min(a.width, b.width), abs(a.midX - b.midX) <= 0.5 * max(a.width, b.width),
                          gap(a.minY, a.maxY, b.minY, b.maxY) <= min(10 * t, 0.3 * size.height) else { continue }
                    groups[i] += groups[j]
                    groups.remove(at: j)
                    merged = true
                    break outer
                }
            }
        }
        return groups
    }

    /// Горизонтальная надпись на стоящем корешке — издательство внизу, номер тома:
    /// центр над корешком, ширина не больше нескольких толщин его строк, рядом по высоте.
    static func host(for item: Item, in groups: [[Item]]) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for (index, group) in groups.enumerated() {
            let box = union(group.map(\.rect))
            let t = group.map(\.thickness).max() ?? 0
            guard item.rect.midX >= box.minX - 0.3 * t, item.rect.midX <= box.maxX + 0.3 * t,
                  item.rect.width <= max(box.width, t) * 3,
                  item.rect.midY >= box.minY - 4 * t, item.rect.midY <= box.maxY + 4 * t else { continue }
            let distance = abs(item.rect.midX - box.midX)
            if best.map({ distance < $0.distance }) ?? true { best = (index, distance) }
        }
        return best?.index
    }

    static func clusters(_ items: [Item], size: CGSize, linked: (Item, Item, CGSize) -> Bool) -> [[Item]] {
        var parent = Array(items.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        for i in items.indices {
            for j in items.indices where j > i && linked(items[i], items[j], size) {
                let (a, b) = (root(i), root(j))
                if a != b { parent[max(a, b)] = min(a, b) }
            }
        }
        var groups: [Int: [Item]] = [:]
        for i in items.indices { groups[root(i), default: []].append(items[i]) }
        return groups.keys.sorted().compactMap { groups[$0] }
    }

    // MARK: Порядок

    /// Корешки по полкам сверху вниз, на полке слева направо; строки корешка — в порядке чтения.
    static func arrange(_ groups: [[Item]], size: CGSize) -> [ShelfSpine] {
        struct Draft {
            var items: [Item]
            var rect: CGRect
            var orientation: ShelfTextLine.Orientation
        }
        let drafts = groups.filter { !$0.isEmpty }.map { items -> Draft in
            let vertical = items.filter { $0.line.orientation.isVertical }
            let up = vertical.filter { $0.line.orientation == .up }.count
            let orientation: ShelfTextLine.Orientation = vertical.isEmpty ? .horizontal : (up * 2 >= vertical.count ? .up : .down)
            return Draft(items: readingOrder(items, orientation: orientation, size: size), rect: union(items.map(\.rect)), orientation: orientation)
        }
        // Полки: корешки, перекрывающиеся по высоте, стоят на одной.
        var rows: [(minY: CGFloat, maxY: CGFloat, members: [Int])] = []
        for index in drafts.indices.sorted(by: { drafts[$0].rect.minY < drafts[$1].rect.minY }) {
            let rect = drafts[index].rect
            if let last = rows.indices.last,
               overlap(rows[last].minY, rows[last].maxY, rect.minY, rect.maxY) >= 0.3 * min(rect.height, rows[last].maxY - rows[last].minY) {
                rows[last].minY = min(rows[last].minY, rect.minY)
                rows[last].maxY = max(rows[last].maxY, rect.maxY)
                rows[last].members.append(index)
            } else {
                rows.append((rect.minY, rect.maxY, [index]))
            }
        }
        var result: [ShelfSpine] = []
        let column = max(size.width * 0.02, 1)
        for (row, entry) in rows.enumerated() {
            let ordered = entry.members.sorted { a, b in
                let (x, y) = ((drafts[a].rect.minX / column).rounded(.down), (drafts[b].rect.minX / column).rounded(.down))
                return x == y ? drafts[a].rect.minY < drafts[b].rect.minY : x < y
            }
            for index in ordered {
                let draft = drafts[index]
                let box = CGRect(x: draft.rect.minX / size.width, y: draft.rect.minY / size.height,
                                 width: draft.rect.width / size.width, height: draft.rect.height / size.height)
                result.append(ShelfSpine(id: result.count, lines: draft.items.map(\.line), box: box,
                                         orientation: draft.orientation, row: row))
            }
        }
        return result
    }

    /// Порядок чтения в корешке. Снизу вверх: первая строка — левый столбец, в столбце —
    /// от низа. Сверху вниз: первая — правый столбец, в столбце — от верха. Горизонтальные
    /// надписи на стоящем корешке — после его строк, сверху вниз.
    static func readingOrder(_ items: [Item], orientation: ShelfTextLine.Orientation, size: CGSize) -> [Item] {
        let main = items.filter { orientation.isVertical ? $0.line.orientation == orientation : true }
        let rest = items.filter { orientation.isVertical && $0.line.orientation != orientation }.sorted { $0.rect.minY < $1.rect.minY }
        func frame(_ item: Item) -> (rowStart: CGFloat, rowEnd: CGFloat, along: CGFloat) {
            switch orientation {
            case .up: (item.rect.minX, item.rect.maxX, size.height - item.rect.maxY)
            case .down: (size.width - item.rect.maxX, size.width - item.rect.minX, item.rect.minY)
            case .horizontal: (item.rect.minY, item.rect.maxY, item.rect.minX)
            }
        }
        var rows: [(start: CGFloat, end: CGFloat, items: [Item])] = []
        for item in main.sorted(by: { frame($0).rowStart < frame($1).rowStart }) {
            let f = frame(item)
            if let last = rows.indices.last, overlap(rows[last].start, rows[last].end, f.rowStart, f.rowEnd) >= 0.5 * item.thickness {
                rows[last].end = max(rows[last].end, f.rowEnd)
                rows[last].items.append(item)
            } else {
                rows.append((f.rowStart, f.rowEnd, [item]))
            }
        }
        return rows.flatMap { $0.items.sorted { frame($0).along < frame($1).along } } + rest
    }

    // MARK: Отрезки

    static func overlap(_ a0: CGFloat, _ a1: CGFloat, _ b0: CGFloat, _ b1: CGFloat) -> CGFloat {
        max(0, min(a1, b1) - max(a0, b0))
    }

    static func gap(_ a0: CGFloat, _ a1: CGFloat, _ b0: CGFloat, _ b1: CGFloat) -> CGFloat {
        max(0, max(a0, b0) - min(a1, b1))
    }

    static func union(_ rects: [CGRect]) -> CGRect {
        rects.dropFirst().reduce(rects.first ?? .zero) { $0.union($1) }
    }
}

// MARK: - Запрос по корешку

/// Что искать по корешку: название и автор, без издательства и серии.
public struct SpineQuery: Hashable, Sendable {
    /// Осмысленные строки в порядке чтения.
    public var lines: [String]
    public var title: String
    public var author: String?

    /// Строка для поиска в каталоге: название и имя автора без инициалов — как
    /// `MetadataLookup.query` для книги полки.
    public var searchText: String {
        let title = self.title.split(separator: " ").prefix(8).joined(separator: " ")
        return [title, author.map(MetadataLookup.authorName) ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Всё, что прочитано на корешке, одной строкой — для сверки с найденным.
    public var text: String { lines.joined(separator: " ") }

    /// Издательства и серии, которые печатают на корешке, — не название и не автор.
    static let noise: Set<String> = [
        "аст", "эксмо", "азбука", "азбука аттикус", "азбука классика", "махаон", "росмэн", "иностранка", "corpus",
        "миф", "манн иванов и фербер", "альпина", "альпина паблишер", "питер", "дрофа", "просвещение", "амфора", "вече",
        "эксмо пресс", "fanzon", "лениздат", "астрель", "neoclassic", "аст neoclassic", "азбука premium", "колибри", "фантом пресс",
        "эксклюзивная классика", "мировая классика", "классика", "русская классика", "зарубежная классика", "лучшее",
        "бестселлер", "роман", "повесть", "рассказы", "собрание сочинений", "избранное", "серия", "the big book",
        "penguin", "penguin books", "penguin classics", "modern classics", "vintage", "vintage classics", "vintage books",
        "harper", "harpercollins", "harper perennial", "bantam", "ace", "tor", "del rey", "picador", "faber", "faber faber",
        "bloomsbury", "random house", "scholastic", "pocket books", "signet", "signet classics", "ballantine", "anchor",
        "anchor books", "oxford", "oxford world s classics", "everyman s library", "wordsworth classics", "orbit", "gollancz",
        "simon schuster", "knopf", "hachette", "puffin", "macmillan", "pan books", "little brown", "a novel", "novel", "fiction",
    ]

    /// Частые имена — по ним строка узнаётся как автор.
    static let givenNames: Set<String> = [
        "александр", "алексей", "андрей", "антон", "аркадий", "борис", "валентин", "василий", "виктор",
        "владимир", "всеволод", "вячеслав", "геннадий", "георгий", "григорий", "даниил", "дмитрий", "евгений", "иван",
        "игорь", "илья", "кир", "константин", "лев", "леонид", "максим", "михаил", "николай", "олег", "павел", "пётр",
        "петр", "роман", "сергей", "станислав", "татьяна", "людмила", "анна", "мария", "марина", "елена", "ольга",
        "наталья", "ирина", "светлана", "дина", "гузель", "фёдор", "федор", "юрий", "ярослав", "рэй", "стивен", "джордж",
        "джоан", "джон", "агата", "харуки", "эрих", "фрэнк", "урсула", "терри", "нил", "умберто", "габриэль", "франц",
        "эрнест", "оскар", "артур", "чарльз", "марк", "уильям", "айн", "дуглас", "курт", "джейн", "шарлотта", "эмили",
        "john", "george", "stephen", "ray", "agatha", "haruki", "ursula", "frank", "terry", "neil", "umberto", "franz",
        "ernest", "oscar", "arthur", "charles", "mark", "william", "jane", "charlotte", "emily", "douglas", "kurt",
        "virginia", "james", "joan", "j", "isaac", "philip", "margaret", "toni", "kazuo", "cormac", "donna", "sally",
    ]

    public static func make(_ spine: ShelfSpine) -> SpineQuery? {
        let thickness = spine.lines.map { $0.orientation.isVertical ? $0.box.width : $0.box.height }
        let maxThickness = thickness.max() ?? 0
        var kept: [(text: String, thin: Bool)] = []
        for (index, line) in spine.lines.enumerated() {
            let text = clean(line.text)
            guard !text.isEmpty, !isNoise(text) else { continue }
            // Буквы заметно мельче остальных: на корешке так пишут автора.
            kept.append((text, maxThickness > 0 && thickness[index] <= 0.8 * maxThickness))
        }
        guard !kept.isEmpty else { return nil }
        var authorIndex: Int?
        if kept.count >= 2 {
            let scored = kept.enumerated().map { ($0.offset, nameScore($0.element.text) + ($0.element.thin ? 0.15 : 0)) }
            if let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 0.5 { authorIndex = best.0 }
        }
        let titleLines = kept.enumerated().filter { $0.offset != authorIndex }.map(\.element.text)
        return SpineQuery(lines: kept.map(\.text), title: titleLines.joined(separator: " "),
                          author: authorIndex.map { kept[$0].text })
    }

    /// Пробелы, кавычки-ёлочки, точки по краям, разрывы, «|» и «•» от распознавания.
    static func clean(_ text: String) -> String {
        let stripped = text.replacingOccurrences(of: #"[|•·«»"“”„_*~]+"#, with: " ", options: .regularExpression)
        return stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,;:-–—/\\"))
    }

    static func isNoise(_ text: String) -> Bool {
        let words = BookMatching.words(BookMatching.fold(text))
        if words.isEmpty || text.filter(\.isLetter).count < 2 { return true }
        let joined = words.joined(separator: " ")
        if noise.contains(joined) { return true }
        if joined.contains("isbn") { return true }
        // «Том 2», «Книга первая», «т. 3», «Vol. 1».
        if let first = words.first, ["том", "т", "книга", "часть", "vol", "volume", "book", "part"].contains(first), words.count <= 2 { return true }
        return false
    }

    /// Насколько строка похожа на имя: инициалы, частые имена, фамильные окончания,
    /// два-три слова с большой буквы и без цифр.
    static func nameScore(_ text: String) -> Double {
        guard !text.contains(where: \.isNumber) else { return 0 }
        let all = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        // «Аркадий и Борис Стругацкие», «Ilf & Petrov».
        let tokens = all.filter { !["и", "and", "&"].contains($0) }
        guard (1...4).contains(tokens.count) else { return 0 }
        guard tokens.allSatisfy({ $0.first.map { $0.isUppercase } ?? false }) else { return 0 }
        var score = 0.0
        if tokens.contains(where: { $0.range(of: #"^\p{Lu}\.(\p{Lu}\.)*$"#, options: .regularExpression) != nil }) { score += 0.6 }
        let words = tokens.map { BookMatching.fold($0).trimmingCharacters(in: .punctuationCharacters) }
        if words.contains(where: givenNames.contains) { score += 0.4 }
        let suffixes = ["ов", "ев", "ёв", "ин", "ын", "ский", "цкий", "ова", "ева", "ина", "ская", "енко", "ук", "юк", "ич", "ян", "швили", "дзе"]
        if words.contains(where: { word in word.count >= 4 && suffixes.contains { word.hasSuffix($0) } }) { score += 0.2 }
        if (2...4).contains(tokens.count) { score += 0.2 }
        return min(score, 1)
    }
}

// MARK: - Сверка с найденным

/// Насколько найденная в каталоге книга — та, что на корешке, и есть ли она уже на полке.
public enum ShelfMatch {
    /// С такой уверенностью книга в списке отмечена сразу.
    public static let checkThreshold = 0.6
    /// Ниже — «не нашлось»: показываем корешок с поиском вручную.
    public static let showThreshold = 0.3

    /// Есть ли книга на полке — бумажная, электронная или обе.
    public struct Presence: Hashable, Sendable {
        public var paper: UUID?
        public var ebook: UUID?
        public var isEmpty: Bool { paper == nil && ebook == nil }
        public init(paper: UUID? = nil, ebook: UUID? = nil) {
            self.paper = paper
            self.ebook = ebook
        }
    }

    public static func presence(_ key: BookMatching.Key, books: [BookRecord], paper: [PaperBook]) -> Presence {
        Presence(
            paper: PaperBooks.firstMatch(key, in: paper)?.id,
            ebook: books.first { !$0.contentHash.hasPrefix(PaperBook.hashPrefix) && BookMatching.matches(key, BookMatching.key($0)) }?.id
        )
    }

    /// Уверенность 0…1: сколько слов названия есть на корешке (главное), сколько корешка
    /// объяснено названием и автором, есть ли на корешке фамилия автора. Слова сравниваются
    /// с одной опечаткой распознавания на длинных словах. Если на корешке прочитан автор
    /// (`spineHasAuthor`), а фамилии найденного там нет, — это, скорее всего, другая книга
    /// с тем же названием: уверенность ниже порога отметки.
    public static func score(title: String, authors: [String], spine: String, spineHasAuthor: Bool = false) -> Double {
        let spineWords = words(spine)
        let titleWords = words(BookMatching.withoutSubtitle(title))
        guard !spineWords.isEmpty, !titleWords.isEmpty else { return 0 }
        let recall = Double(titleWords.filter { word in spineWords.contains { similar($0, word) } }.count) / Double(titleWords.count)
        let surnames = authors.compactMap(BookMatching.surname)
        let nameWords = authors.flatMap(BookMatching.nameWords)
        let explained = spineWords.filter { word in
            titleWords.contains { similar($0, word) } || nameWords.contains { similar($0, word) }
        }
        let precision = Double(explained.count) / Double(spineWords.count)
        let author: Double = surnames.isEmpty ? 0.5 : (surnames.contains { surname in spineWords.contains { similar($0, surname) } } ? 1 : 0)
        let value = 0.55 * recall + 0.15 * precision + 0.3 * author
        return min(spineHasAuthor && author == 0 ? value * 0.8 : value, 1)
    }

    public static func score(_ candidate: MetadataCandidate, query: SpineQuery) -> Double {
        score(title: candidate.title, authors: candidate.authors, spine: query.text, spineHasAuthor: query.author != nil)
    }

    /// Лучшая строка выдачи: по уверенности, при равной — более известная.
    public static func best(_ candidates: [MetadataCandidate], query: SpineQuery) -> (candidate: MetadataCandidate, score: Double)? {
        var best: (candidate: MetadataCandidate, score: Double)?
        for candidate in candidates.prefix(10) {
            let value = score(candidate, query: query)
            guard let current = best else { best = (candidate, value); continue }
            if value > current.score || (value == current.score && candidate.popularity > current.candidate.popularity) {
                best = (candidate, value)
            }
        }
        return best
    }

    /// Одна книга, распавшаяся на два корешка (строки далеко друг от друга), находится
    /// дважды: остаётся корешок с большей уверенностью. Возвращает номера лишних.
    public static func duplicates(_ picks: [(spine: Int, work: String?, score: Double)]) -> Set<Int> {
        var best: [String: (spine: Int, score: Double)] = [:]
        var drop: Set<Int> = []
        for pick in picks {
            guard let work = pick.work else { continue }
            if let current = best[work] {
                if pick.score > current.score {
                    drop.insert(current.spine)
                    best[work] = (pick.spine, pick.score)
                } else {
                    drop.insert(pick.spine)
                }
            } else {
                best[work] = (pick.spine, pick.score)
            }
        }
        return drop
    }

    static func words(_ text: String) -> [String] {
        BookMatching.words(BookMatching.fold(text)).filter { $0.count >= 2 }
    }

    /// То же слово с поправкой на распознавание: одна ошибка в слове от пяти букв, две — от девяти.
    static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let length = min(a.count, b.count)
        guard length >= 5, abs(a.count - b.count) <= 2 else { return false }
        return distance(a, b) <= (length >= 9 ? 2 : 1)
    }

    /// Расстояние Левенштейна.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

// MARK: - Поиск по корешку

/// Поиск книги по корешку в FantLab и Open Library: кириллица — сначала FantLab.
/// Если первый источник не нашёл ничего похожего, спрашивается второй.
public struct ShelfScanSearch: Sendable {
    public let lookup: MetadataLookup

    public init(lookup: MetadataLookup = MetadataLookup()) {
        self.lookup = lookup
    }

    public func candidates(for query: SpineQuery) async throws -> [MetadataCandidate] {
        let primary = MetadataSource.preferred(language: nil, title: query.text)
        var found: [MetadataCandidate] = []
        var failure: (any Error)?
        for (index, source) in [primary, primary.other].enumerated() {
            do {
                var list = try await lookup.search(query.searchText, in: source)
                // С автором, прочитанным с ошибкой, поиск может не найти ничего — тогда по одному названию.
                if list.isEmpty, query.author != nil, !query.title.isEmpty {
                    list = try await lookup.search(query.title, in: source)
                }
                found += list
                if let best = ShelfMatch.best(found, query: query), best.score >= ShelfMatch.checkThreshold { break }
            } catch {
                failure = error
                if index == 0 { continue }
            }
        }
        if found.isEmpty, let failure { throw failure }
        return found
    }
}
