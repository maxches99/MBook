import CoreGraphics
import Foundation

/// Пункт страницы «Содержание»: название, печатный номер страницы и уровень.
public struct ContentsEntry: Equatable, Sendable {
    public var title: String
    /// nil — заголовок раздела без номера («ЧАСТЬ ПЕРВАЯ»): страница — у следующего пункта.
    public var label: PrintedLabel?
    public var level: Int
    /// Страница файла, на которой стоит пункт.
    public var sourcePage: Int

    public init(title: String, label: PrintedLabel?, level: Int, sourcePage: Int) {
        self.title = title
        self.label = label
        self.level = level
        self.sourcePage = sourcePage
    }
}

/// Страница «Содержание» / «Оглавление» / «Contents» (ADR-113): найти и разобрать
/// «название … номер страницы». Чистая функция над строками страниц — без PDFKit и Vision.
public enum ContentsPageParser {
    public struct Found: Equatable, Sendable {
        /// Страницы файла, на которых стоит содержание (оно бывает на нескольких).
        public var pages: [Int]
        public var entries: [ContentsEntry]
    }

    static let titlePattern = try! NSRegularExpression(
        pattern: #"^(содержание|оглавление|зміст|contents|table of contents|inhalt|inhaltsverzeichnis|sommaire|table des matières|índice|indice|spis treści)$"#,
        options: [.caseInsensitive]
    )

    /// «Название … 15», «Предисловие ..... v», «Глава 1. Начало 15».
    static let entryPattern = try! NSRegularExpression(
        pattern: #"^(.*?\p{L}.*?)[\s.·…_\-–—]*[\s.·…_](\d{1,4}|[ivxlcdmIVXLCDMХхСсМмІі]{1,8})\s*$"#
    )

    /// Последнее слово названия — «Глава», «Chapter», «Часть»: число за ним — номер главы, а не страница.
    static let numberedWord = try! NSRegularExpression(
        pattern: #"(?:^|\s)(глава|гл|часть|ч|книга|кн|том|т|раздел|разд|chapter|ch|part|book|volume|vol|section|sect|§|№|no)\.?$"#,
        options: [.caseInsensitive]
    )

    static let partPattern = try! NSRegularExpression(
        pattern: #"^(часть|книга|том|раздел|part|book|volume)\b"#, options: [.caseInsensitive]
    )

    static func matches(_ regex: NSRegularExpression, _ text: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    public static func isContentsTitle(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: TOCText.spaceAndPunctuation)
        return matches(titlePattern, trimmed) != nil
    }

    static func isPart(_ title: String) -> Bool { matches(partPattern, title) != nil }

    /// Строка содержания → название и номер; nil — не пункт.
    public static func parseLine(_ text: String) -> (title: String, label: PrintedLabel)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        // Последнее слово — номер? Без этой проверки регулярное выражение с ленивым названием
        // перебирало бы каждую строку прозы.
        guard let last = trimmed.split(whereSeparator: { $0.isWhitespace || ".·…_".contains($0) }).last,
              PrintedLabel.parse(String(last)) != nil,
              let match = matches(entryPattern, trimmed) else { return nil }
        let string = trimmed as NSString
        let rawTitle = string.substring(with: match.range(at: 1))
        let number = string.substring(with: match.range(at: 2))
        guard let label = PrintedLabel.parse(number) else { return nil }
        let title = TOCText.cleanTitle(rawTitle)
        // Указатель («Пушкин 12, 45, 112»), а не содержание.
        if rawTitle.range(of: #"\d\s*,\s*$"#, options: .regularExpression) != nil { return nil }
        guard title.filter(\.isLetter).count >= 2 else { return nil }
        // «Глава 12» без заполнителя — номер главы. С точками («Глава 12 ....... 5») сюда не попадёт:
        // номер страницы — после точек.
        let leaders = string.substring(with: NSRange(location: match.range(at: 1).upperBound,
                                                     length: match.range(at: 2).location - match.range(at: 1).upperBound))
        if leaders.trimmingCharacters(in: .whitespaces).isEmpty, matches(numberedWord, rawTitle) != nil { return nil }
        // Римский «номер» из одной буквы сразу после слова, без заполнителя, — обычно часть
        // названия («Пётр I», «Разговор с»).
        if label.isRoman, leaders.trimmingCharacters(in: .whitespaces).isEmpty, number.count == 1 {
            return nil
        }
        return (title, label)
    }

    struct PageParse {
        var page: Int
        var hasTitle: Bool
        var entries: [(row: TOCRow, title: String, label: PrintedLabel?)]
        /// Строки, которые должны быть пунктами (не номер страницы и не колонтитул).
        var meaningful: Int
        var numbered: Int { entries.filter { $0.label != nil }.count }
        var ratio: Double { meaningful == 0 ? 0 : Double(numbered) / Double(meaningful) }
    }

    static func parse(_ page: ReflowPage) -> PageParse {
        let rows = TOCText.rows(page.lines, width: page.size.width)
        var hasTitle = false
        var start = 0
        // Заголовок «Содержание» — в верхней половине; всё, что выше него, — колонтитул.
        if let index = rows.firstIndex(where: { isContentsTitle($0.text) && $0.rect.minY < page.size.height * 0.5 }) {
            hasTitle = true
            start = index + 1
        }
        var entries: [(row: TOCRow, title: String, label: PrintedLabel?)] = []
        var pending: [TOCRow] = []
        var meaningful = 0
        let widest = rows.map(\.rect.maxX).max() ?? page.size.width
        for row in rows[start...] {
            let text = row.text.trimmingCharacters(in: .whitespaces)
            if FolioDetector.wholeLabel(text) != nil { continue }
            let inBand = row.rect.minY < page.size.height * FolioDetector.band || row.rect.maxY > page.size.height * (1 - FolioDetector.band)
            if let parsed = parseLine(text) {
                meaningful += 1
                var title = parsed.title
                // Длинная строка без номера, которая дошла до края, — начало этого же названия.
                var headers: [TOCRow] = []
                for line in pending {
                    if line.rect.maxX >= widest * 0.75, !isPart(line.text) {
                        title = TOCText.cleanTitle(line.text) + " " + title
                    } else {
                        headers.append(line)
                    }
                }
                for header in headers { entries.append((header, TOCText.cleanTitle(header.text), nil)) }
                pending = []
                entries.append((row, title, parsed.label))
            } else if !inBand, text.contains(where: \.isLetter), text.count <= 160 {
                meaningful += 1
                pending.append(row)
                if pending.count > 3 { pending.removeFirst() }
            }
        }
        return PageParse(page: page.index, hasTitle: hasTitle, entries: entries, meaningful: meaningful)
    }

    static func isContentsPage(_ parse: PageParse) -> Bool {
        (parse.hasTitle && parse.numbered >= 3) || (parse.numbered >= 6 && parse.ratio >= 0.6)
    }

    /// Найти содержание среди страниц с текстом. Страница без заголовка «Содержание» —
    /// только в первых и последних 30 страницах книги: в середине так выглядят таблицы.
    public static func find(pages: [ReflowPage], pageCount: Int) -> Found? {
        let sorted = pages.sorted { $0.index < $1.index }
        let byIndex = Dictionary(sorted.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        var best: Found?
        var used: Set<Int> = []
        for page in sorted where !used.contains(page.index) {
            let parse = parse(page)
            let edge = page.index < 30 || page.index >= pageCount - 30
            guard isContentsPage(parse), parse.hasTitle || edge else { continue }
            var group = [parse]
            var next = page.index + 1
            // Продолжение — на следующих страницах подряд.
            while let following = byIndex[next] {
                let more = Self.parse(following)
                guard more.numbered >= 3, more.ratio >= 0.5, !more.hasTitle else { break }
                group.append(more)
                next += 1
            }
            used.formUnion(group.map(\.page))
            let entries = assemble(group, pages: byIndex)
            guard entries.filter({ $0.label != nil }).count >= 3 else { continue }
            if best == nil || entries.count > best!.entries.count {
                best = Found(pages: group.map(\.page), entries: entries)
            }
        }
        return best
    }

    /// Пункты с уровнями: отступ слева (по странице — у чётных и нечётных поля разные),
    /// «Часть», «Книга» и заголовки без номера — верхний уровень. Номера по порядку не убывают:
    /// пункт, нарушающий порядок, — ошибка разбора.
    static func assemble(_ group: [PageParse], pages: [Int: ReflowPage]) -> [ContentsEntry] {
        var result: [ContentsEntry] = []
        var hasParts = false
        var indented = false
        for parse in group {
            let width = pages[parse.page]?.size.width ?? 400
            let unit = max(width * 0.015, 4)
            // Отступы — ступенями: левые края строк, разнесённые больше чем на полтора процента
            // ширины, — разные уровни.
            var steps: [CGFloat] = []
            for x in parse.entries.map(\.row.rect.minX).sorted() where steps.last.map({ x - $0 > unit }) ?? true {
                steps.append(x)
            }
            for item in parse.entries {
                let indent = steps.lastIndex { $0 <= item.row.rect.minX + 0.5 } ?? 0
                let part = item.label == nil || isPart(item.title)
                if part { hasParts = true } else if indent > 0 { indented = true }
                result.append(ContentsEntry(title: item.title, label: item.label, level: part ? -1 : min(indent, 2), sourcePage: parse.page))
            }
        }
        // Заголовки без номера — страница следующего пункта; висящий в конце — отбросить.
        for index in result.indices.reversed() where result[index].label == nil {
            if let next = result[(index + 1)...].first(where: { $0.label != nil }) {
                result[index].label = next.label
            } else {
                result.remove(at: index)
            }
        }
        // Уровни: у частей — 0; если главы под частями набраны без отступа — на один глубже.
        for index in result.indices {
            if result[index].level == -1 {
                result[index].level = 0
            } else if hasParts, !indented {
                result[index].level = min(result[index].level + 1, 2)
            }
        }
        if !hasParts {
            let minimum = result.map(\.level).min() ?? 0
            for index in result.indices { result[index].level -= minimum }
        }
        return monotonic(result)
    }

    /// Самая длинная неубывающая цепочка арабских номеров; римские (вступление) — до первого арабского.
    static func monotonic(_ entries: [ContentsEntry]) -> [ContentsEntry] {
        let arabic = entries.indices.filter { entries[$0].label?.isRoman == false }
        guard arabic.count > 1 else { return entries }
        let values = arabic.map { entries[$0].label!.value }
        var length = [Int](repeating: 1, count: values.count)
        var previous = [Int](repeating: -1, count: values.count)
        for i in values.indices {
            for j in 0..<i where values[j] <= values[i] && length[j] + 1 > length[i] {
                length[i] = length[j] + 1
                previous[i] = j
            }
        }
        var keep: Set<Int> = []
        var cursor = length.indices.max { length[$0] != length[$1] ? length[$0] < length[$1] : $0 > $1 }!
        while cursor >= 0 {
            keep.insert(arabic[cursor])
            cursor = previous[cursor]
        }
        let firstArabic = keep.min() ?? entries.count
        return entries.indices.compactMap { index in
            guard let label = entries[index].label else { return nil }
            if label.isRoman { return index < firstArabic || entries.count < 4 ? entries[index] : nil }
            return keep.contains(index) ? entries[index] : nil
        }
    }
}
