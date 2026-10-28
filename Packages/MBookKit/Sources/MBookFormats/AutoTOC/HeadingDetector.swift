import CoreGraphics
import Foundation

/// Кандидат в заголовки: страница, текст и уровень.
public struct HeadingCandidate: Equatable, Sendable {
    public var page: Int
    public var title: String
    public var level: Int
    public var score: Double
    public var size: Double
    /// Верх строки на странице, в пунктах.
    public var top: Double

    public init(page: Int, title: String, level: Int, score: Double, size: Double, top: Double) {
        self.page = page
        self.title = title
        self.level = level
        self.score = score
        self.size = size
        self.top = top
    }
}

/// Заголовки на страницах без оглавления (ADR-113): кегль и жирность относительно основного
/// текста страницы, отступ сверху, короткие строки, «Глава N», «Часть», «Chapter», римские
/// цифры, повторяемость. Чистая функция над строками — у скана кегль заменяет высота строки.
public enum HeadingDetector {
    static let keyword = try! NSRegularExpression(
        pattern: #"^(глава|часть|книга|том|раздел|пролог|эпилог|предисловие|введение|вступление|заключение|послесловие|приложение|примечания|от автора|от редакции|chapter|part|book|volume|section|prologue|epilogue|preface|foreword|introduction|afterword|conclusion|appendix|notes|kapitel|teil|chapitre|partie)(\b|$)"#,
        options: [.caseInsensitive]
    )
    static let partWord = try! NSRegularExpression(
        pattern: #"^(часть|книга|том|раздел|part|book|volume|teil|partie)(\b|$)"#, options: [.caseInsensitive]
    )
    static let chapterWord = try! NSRegularExpression(
        pattern: #"^(глава|chapter|kapitel|chapitre)(\b|$)"#, options: [.caseInsensitive]
    )

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// «IV», «XII.» — номер главы римскими цифрами отдельной строкой.
    static func isRomanAlone(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: TOCText.spaceAndDot)
        guard trimmed == trimmed.uppercased(), let value = PrintedLabel.romanValue(trimmed) else { return false }
        return value <= 60
    }

    static func isNumberAlone(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: TOCText.spaceAndDot)
        return !trimmed.isEmpty && trimmed.count <= 3 && trimmed.allSatisfy(\.isASCIIDigit)
    }

    /// Строка-«метка» главы: «Глава 3», «IV», «3» — за ней часто идёт название.
    static func isLabel(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
        return isRomanAlone(text) || isNumberAlone(text) || (matches(keyword, text) && words.count <= 3)
    }

    struct Row {
        var row: TOCRow
        var index: Int
        var gapAbove: Double
    }

    /// Основной кегль страницы — самый частый по числу знаков; у страницы с малым текстом —
    /// кегль всей книги.
    static func bodySize(of page: ReflowPage, fallback: Double) -> Double {
        var weights: [Double: Int] = [:]
        var total = 0
        for line in page.lines {
            weights[ReflowAssembler.rounded(line.size), default: 0] += line.text.count
            total += line.text.count
        }
        guard total >= 300 else { return fallback }
        return weights.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key ?? fallback
    }

    public static func candidates(pages: [ReflowPage], excluding: Set<Int> = []) -> [HeadingCandidate] {
        let sorted = pages.sorted { $0.index < $1.index }
        let running = ReflowAssembler.runningLines(sorted)
        let global = ReflowAssembler.bodySize(sorted)
        var found: [HeadingCandidate] = []
        var labels: [String: Int] = [:]

        for page in sorted where !excluding.contains(page.index) && page.size.height > 0 {
            let lines = page.lines.enumerated().filter { !running.contains(.init(page: page.index, line: $0.offset)) }.map(\.element)
            let rows = TOCText.rows(lines, width: page.size.width).filter { !FolioDetector.isFolio($0, on: page) }
            guard !rows.isEmpty else { continue }
            let body = bodySize(of: page, fallback: global)
            let lineHeight = max(body * 1.2, 1)
            let widths = rows.map(\.rect.width).sorted()
            let typical = widths[widths.count / 2]
            var previousBottom: Double?
            var items: [Row] = []
            for (index, row) in rows.enumerated() {
                let gap = previousBottom.map { row.rect.minY - $0 } ?? row.rect.minY
                items.append(Row(row: row, index: index, gapAbove: gap))
                previousBottom = row.rect.maxY
            }
            var index = 0
            while index < items.count {
                let item = items[index]
                guard var score = score(item, rows: items, page: page, body: body, lineHeight: lineHeight, typical: typical) else {
                    index += 1
                    continue
                }
                var title = item.row.text.trimmingCharacters(in: .whitespaces)
                var consumed = 1
                // «Глава 3» + «Название» на следующей строке → «Глава 3. Название».
                if isLabel(title), index + 1 < items.count {
                    let next = items[index + 1]
                    let text = next.row.text.trimmingCharacters(in: .whitespaces)
                    if next.gapAbove < lineHeight * 4, text.count <= 90, text.contains(where: \.isLetter), !isLabel(text),
                       next.row.size >= body * 1.05 || next.row.bold || isCaps(text) {
                        title = (title.hasSuffix(".") ? title : title + ".") + " " + text
                        consumed = 2
                        score += 0.5
                    }
                } else {
                    // Название в две строки тем же кеглем.
                    while index + consumed < items.count, consumed < 3 {
                        let next = items[index + consumed]
                        let text = next.row.text.trimmingCharacters(in: .whitespaces)
                        guard abs(next.row.size - item.row.size) < 0.6, next.row.size >= body * 1.15, next.gapAbove < lineHeight * 1.6,
                              text.count <= 90, !title.hasSuffix(".") else { break }
                        title += " " + text
                        consumed += 1
                    }
                }
                let cleaned = TOCText.cleanTitle(title)
                if !cleaned.isEmpty {
                    found.append(HeadingCandidate(page: page.index, title: cleaned, level: 0, score: score,
                                                  size: item.row.size, top: item.row.rect.minY))
                    if let word = cleaned.split(whereSeparator: \.isWhitespace).first, matches(keyword, cleaned) {
                        labels[word.lowercased(), default: 0] += 1
                    }
                }
                index += consumed
            }
        }
        // Титул и шмуцтитул до первой страницы с текстом — название книги, а не глава
        // (кроме «Часть первая» и подобного).
        if let firstBody = sorted.first(where: { $0.lines.count >= 10 })?.index {
            found.removeAll { $0.page < firstBody && !matches(keyword, $0.title) }
        }
        // Повторяемость: «Глава» встречается многократно — каждая из них увереннее.
        for index in found.indices {
            if let word = found[index].title.split(whereSeparator: \.isWhitespace).first, (labels[word.lowercased()] ?? 0) >= 2 {
                found[index].score += 1
            }
        }
        // Текст, который стоит наверху многих страниц, — колонтитул, не узнанный по полосе.
        var shapes: [String: Int] = [:]
        for candidate in found { shapes[ReflowAssembler.runningKey(candidate.title), default: 0] += 1 }
        let manyPages = max(3, sorted.count / 4)
        found.removeAll { (shapes[ReflowAssembler.runningKey($0.title)] ?? 0) > manyPages && !matches(keyword, $0.title) }

        var threshold = 3.0
        let limit = max(Double(sorted.count) * 0.6, 8)
        var result = found.filter { $0.score >= threshold }
        while Double(result.count) > limit, threshold < 6 {
            threshold += 1
            result = found.filter { $0.score >= threshold }
        }
        return levels(result)
    }

    static func isCaps(_ text: String) -> Bool {
        let letters = text.filter(\.isLetter)
        return letters.count >= 4 && letters == letters.uppercased()
    }

    /// Очки строки; nil — заголовком быть не может.
    static func score(_ item: Row, rows: [Row], page: ReflowPage, body: Double, lineHeight: Double, typical: CGFloat) -> Double? {
        let text = item.row.text.trimmingCharacters(in: .whitespaces)
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !text.isEmpty, text.count <= 90, words.count <= 14 else { return nil }
        let ratio = body > 0 ? item.row.size / body : 1
        let roman = isRomanAlone(text), number = isNumberAlone(text)
        guard text.contains(where: \.isLetter) || roman || (number && ratio >= 1.3) else { return nil }
        if roman, ratio < 1.05, !item.row.bold { return nil }
        // Наверху страницы (первые три строки) или после большого просвета.
        let atTop = item.index < 3
        guard atTop || item.gapAbove >= lineHeight * 2.2 else { return nil }

        var score = 0.0
        if ratio >= 1.6 { score += 3 } else if ratio >= 1.25 { score += 2 } else if ratio >= 1.12 { score += 1 }
        if item.row.bold, ratio >= 0.95 { score += 1 }
        let keyword = matches(Self.keyword, text)
        if keyword { score += 2 }
        if roman { score += 1.5 }
        if number { score += 1 }
        if isCaps(text) { score += 0.5 }
        // Глава начинается ниже обычного: спуск сверху.
        if item.index == 0, rows.count >= 5, item.row.rect.minY > page.size.height * 0.18 { score += 1 }
        if item.gapAbove >= lineHeight * 2.2, item.index > 0 { score += 0.5 }
        // Строка по центру: поля слева и справа почти равны, а строка заметно короче обычной.
        let left = item.row.rect.minX, right = page.size.width - item.row.rect.maxX
        if item.row.rect.width < typical * 0.7, abs(left - right) < page.size.width * 0.08 { score += 0.5 }
        // Похоже на прозу: полная строка основным кеглем, точка или запятая в конце, строчная в начале.
        if item.row.rect.width >= typical * 0.85, ratio < 1.12, !keyword { score -= 2 }
        if let last = text.last, ",;:".contains(last) { score -= 1.5 }
        if let last = text.last, last == ".", !keyword, !roman, !number, words.count > 3 { score -= 1 }
        if let first = text.first, first.isLetter, first.isLowercase { score -= 2 }
        if words.count > 10 { score -= 1 }
        return score
    }

    /// Уровни: «Часть», «Книга» — 0, «Глава» и номера — следующий, остальные — по кеглю.
    static func levels(_ candidates: [HeadingCandidate]) -> [HeadingCandidate] {
        guard !candidates.isEmpty else { return [] }
        var result = candidates
        let parts = candidates.contains { matches(partWord, $0.title) }
        let chapters = candidates.filter { matches(chapterWord, $0.title) || isLabel(String($0.title.split(separator: ".").first ?? "")) }
        let chapterSize = chapters.map(\.size).sorted().dropFirst(chapters.count / 2).first
        let sizes = Array(Set(candidates.map { ReflowAssembler.rounded($0.size) })).sorted(by: >)
        for index in result.indices {
            let title = result[index].title
            let level: Int
            if matches(partWord, title) {
                level = 0
            } else if matches(chapterWord, title) || chapters.contains(result[index]) {
                level = parts ? 1 : 0
            } else if let chapterSize {
                level = (parts ? 1 : 0) + (result[index].size >= chapterSize * 0.95 ? 0 : 1)
            } else {
                level = min(sizes.firstIndex(of: ReflowAssembler.rounded(result[index].size)) ?? 0, 2)
            }
            result[index].level = min(level, 2)
        }
        let minimum = result.map(\.level).min() ?? 0
        for index in result.indices { result[index].level -= minimum }
        return result
    }
}
