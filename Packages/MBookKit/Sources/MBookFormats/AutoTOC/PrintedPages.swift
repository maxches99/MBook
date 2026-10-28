import CoreGraphics
import Foundation

/// Печатный номер страницы бумажного издания (ADR-113): арабский или римский (предисловие,
/// вступительная статья). Номер файла — другое: у скана перед первой страницей обложка,
/// форзац и титул, а посередине — вклейки иллюстраций без номеров.
public enum PrintedLabel: Codable, Hashable, Sendable, CustomStringConvertible {
    case arabic(Int)
    case roman(Int)

    public var value: Int {
        switch self {
        case .arabic(let value), .roman(let value): value
        }
    }

    public var isRoman: Bool {
        if case .roman = self { return true }
        return false
    }

    public var description: String {
        switch self {
        case .arabic(let value): String(value)
        case .roman(let value): Self.romanText(value)
        }
    }

    /// «120», «xiv», «XIV»; у распознанного скана римские цифры бывают кириллицей
    /// («ХIV» с русской «Х») — их тоже понимаем.
    public static func parse(_ text: String) -> PrintedLabel? {
        let trimmed = text.trimmingCharacters(in: TOCText.spaceDotComma)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy(\.isASCIIDigit) {
            guard trimmed.count <= 4, let value = Int(trimmed), value > 0 else { return nil }
            return .arabic(value)
        }
        guard let value = romanValue(trimmed), value <= maxRoman else { return nil }
        return .roman(value)
    }

    /// Римская нумерация — только у вступлений: больше сотни не бывает, а «mix» и «dim» — слова.
    static let maxRoman = 100

    static let cyrillicLookalikes: [Character: Character] = [
        "Х": "X", "х": "x", "С": "C", "с": "c", "М": "M", "м": "m", "І": "I", "і": "i", "Ӏ": "I",
    ]

    static let romanPattern = try! NSRegularExpression(pattern: #"^m{0,3}(cm|cd|d?c{0,3})(xc|xl|l?x{0,3})(ix|iv|v?i{0,3})$"#)

    static func romanValue(_ text: String) -> Int? {
        let latin = String(text.map { cyrillicLookalikes[$0] ?? $0 })
        // Один регистр на всё число: «Xiv» — не номер.
        guard latin == latin.lowercased() || latin == latin.uppercased() else { return nil }
        let lower = latin.lowercased()
        guard !lower.isEmpty, lower.count <= 8, lower.allSatisfy({ "ivxlcdm".contains($0) }),
              romanPattern.firstMatch(in: lower, range: NSRange(location: 0, length: (lower as NSString).length)) != nil
        else { return nil }
        let values: [Character: Int] = ["i": 1, "v": 5, "x": 10, "l": 50, "c": 100, "d": 500, "m": 1000]
        var total = 0
        let digits = lower.compactMap { values[$0] }
        for (index, digit) in digits.enumerated() {
            if index + 1 < digits.count, digits[index + 1] > digit { total -= digit } else { total += digit }
        }
        return total > 0 ? total : nil
    }

    static func romanText(_ value: Int) -> String {
        let table: [(Int, String)] = [(1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"),
                                      (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")]
        var rest = value
        var result = ""
        for (amount, letters) in table {
            while rest >= amount {
                result += letters
                rest -= amount
            }
        }
        return result
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Печатные номера страниц → страницы файла (ADR-113). Наблюдения — номера в колонтитулах
/// («— 12 —» внизу, «12 Глава первая» вверху), метки страниц самого PDF (`/PageLabels`) и
/// заголовки глав, найденные там, куда указывает оглавление. Смещение «файл − печатный
/// номер» держится отрезками: вклейка иллюстраций без номеров его увеличивает, у римской
/// нумерации предисловия — свой отрезок.
public struct PrintedPageMap: Codable, Equatable, Sendable {
    public struct Observation: Equatable, Sendable {
        /// Страница файла, с нуля.
        public var page: Int
        public var label: PrintedLabel
        /// Колонтитул — 1, найденный заголовок главы — 2: случайная цифра в углу страницы
        /// не перевешивает заголовок.
        public var weight: Int

        public init(page: Int, label: PrintedLabel, weight: Int = 1) {
            self.page = page
            self.label = label
            self.weight = weight
        }
    }

    public struct Segment: Codable, Equatable, Sendable {
        public var roman: Bool
        public var firstPage: Int
        public var lastPage: Int
        /// Страница файла минус печатный номер.
        public var offset: Int
        /// Сколько наблюдений подтвердили отрезок (с весом).
        public var support: Int

        public init(roman: Bool, firstPage: Int, lastPage: Int, offset: Int, support: Int) {
            self.roman = roman
            self.firstPage = firstPage
            self.lastPage = lastPage
            self.offset = offset
            self.support = support
        }

        var firstPrinted: Int { firstPage - offset }
        var lastPrinted: Int { lastPage - offset }
    }

    public var segments: [Segment]
    public var pageCount: Int

    public init(segments: [Segment] = [], pageCount: Int = 0) {
        self.segments = segments
        self.pageCount = pageCount
    }

    public init(observations: [Observation], pageCount: Int) {
        self.pageCount = pageCount
        segments = (Self.segments(observations.filter { !$0.label.isRoman }, roman: false)
            + Self.segments(observations.filter(\.label.isRoman), roman: true))
            .sorted { $0.firstPage < $1.firstPage }
    }

    public var isEmpty: Bool { segments.isEmpty }

    /// Отрезки одной нумерации: подряд идущие наблюдения с тем же смещением. Отрезок,
    /// который подтверждён меньше чем двумя (номер сноски в углу, «1812» в колонтитуле), —
    /// шум; соседние отрезки с одним смещением после этого склеиваются.
    static func segments(_ observations: [Observation], roman: Bool) -> [Segment] {
        var byPage: [Int: Observation] = [:]
        for observation in observations where observation.page >= 0 {
            if let known = byPage[observation.page], known.weight >= observation.weight { continue }
            byPage[observation.page] = observation
        }
        let sorted = byPage.values.sorted { $0.page < $1.page }
        var runs: [Segment] = []
        for observation in sorted {
            let offset = observation.page - observation.label.value
            if var last = runs.last, last.offset == offset {
                last.lastPage = observation.page
                last.support += observation.weight
                runs[runs.count - 1] = last
            } else {
                runs.append(Segment(roman: roman, firstPage: observation.page, lastPage: observation.page,
                                    offset: offset, support: observation.weight))
            }
        }
        var kept = runs.filter { $0.support >= 2 }
        if kept.isEmpty, let best = runs.max(by: { $0.support < $1.support }) { kept = [best] }
        var merged: [Segment] = []
        for run in kept {
            if var last = merged.last, last.offset == run.offset {
                last.lastPage = run.lastPage
                last.support += run.support
                merged[merged.count - 1] = last
            } else {
                merged.append(run)
            }
        }
        return merged
    }

    func clamp(_ page: Int) -> Int {
        guard pageCount > 0 else { return max(page, 0) }
        return min(max(page, 0), pageCount - 1)
    }

    /// Страница файла по печатному номеру. Внутри отрезка — по его смещению; между отрезками —
    /// продолжение предыдущего, пока не упрётся в следующий; до первого и после последнего —
    /// продолжение крайнего.
    public func page(for label: PrintedLabel) -> Int? {
        let list = segments.filter { $0.roman == label.isRoman }
        guard !list.isEmpty else { return nil }
        let number = label.value
        for segment in list where (segment.firstPage...segment.lastPage).contains(number + segment.offset) {
            return clamp(number + segment.offset)
        }
        for index in list.indices.dropLast() {
            let left = list[index], right = list[index + 1]
            let fromLeft = number + left.offset, fromRight = number + right.offset
            let leftFits = fromLeft > left.lastPage && fromLeft < right.firstPage
            let rightFits = fromRight > left.lastPage && fromRight < right.firstPage
            // Обе нумерации дотягиваются: ближе к своему отрезку. Поровну — правая: у страницы,
            // где начинается глава, номера часто нет, а вклейка — обычно не одна страница.
            if leftFits, rightFits { return clamp(fromLeft - left.lastPage < right.firstPage - fromRight ? fromLeft : fromRight) }
            if leftFits { return clamp(fromLeft) }
            if rightFits { return clamp(fromRight) }
        }
        if let first = list.first, number + first.offset < first.firstPage { return clamp(number + first.offset) }
        if let last = list.last, number + last.offset > last.lastPage { return clamp(number + last.offset) }
        // Номер попал в «дыру» между отрезками, которую ни один не покрывает: ближайший по номеру.
        let nearest = list.min { abs($0.firstPrinted - number) < abs($1.firstPrinted - number) }!
        return clamp(number + nearest.offset)
    }

    /// Печатный номер страницы файла — для подписи в оглавлении. nil — номер не известен
    /// (обложка, титул до первого номера).
    public func label(forPage page: Int) -> PrintedLabel? {
        guard !segments.isEmpty else { return nil }
        func make(_ segment: Segment) -> PrintedLabel? {
            let value = page - segment.offset
            guard value > 0 else { return nil }
            return segment.roman ? .roman(value) : .arabic(value)
        }
        if let inside = segments.first(where: { ($0.firstPage...$0.lastPage).contains(page) }) { return make(inside) }
        if let previous = segments.last(where: { $0.lastPage < page }) { return make(previous) }
        if let next = segments.first, next.firstPage > page { return make(next) }
        return nil
    }
}

/// Номер страницы в колонтитуле (ADR-113): строка в верхней или нижней полосе страницы —
/// одиночный номер («12», «— 12 —», «xiv», «Стр. 5», «12 / 300») или номер в начале либо конце
/// колонтитула («12 Глава первая», «Война и мир 13»).
public enum FolioDetector {
    static let band = 0.1

    static let whole = try! NSRegularExpression(
        pattern: #"^[\s\-–—·.\[\(]*(?:(?:стр|с|page|p|s)\.?\s*)?(\d{1,4}|[ivxlcdmхсі]{1,8})(?:\s*(?:/|из|of)\s*\d{1,5})?[\s\-–—·.\]\)]*$"#,
        options: [.caseInsensitive]
    )

    /// Одиночный номер страницы (строка целиком).
    public static func wholeLabel(_ text: String) -> PrintedLabel? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return nil }
        let range = NSRange(location: 0, length: (trimmed as NSString).length)
        guard let match = whole.firstMatch(in: trimmed, range: range), match.range(at: 1).location != NSNotFound else { return nil }
        return PrintedLabel.parse((trimmed as NSString).substring(with: match.range(at: 1)))
    }

    /// Строка — номер страницы у края листа (в середине одиночное «IV» — номер главы).
    public static func isFolio(_ row: TOCRow, on page: ReflowPage) -> Bool {
        let height = page.size.height
        guard row.rect.minY < height * band || row.rect.maxY > height * (1 - band) else { return false }
        return wholeLabel(row.text) != nil
    }

    /// Номер страницы `page`: nil — в колонтитулах номера нет.
    public static func label(on page: ReflowPage, pageCount: Int) -> PrintedLabel? {
        guard page.size.height > 0 else { return nil }
        let rows = TOCText.rows(page.lines, width: page.size.width)
        guard !rows.isEmpty else { return nil }
        let limit = max(pageCount * 2, pageCount + 200)
        let height = page.size.height
        // Сначала самые крайние строки: номер стоит у края листа.
        let top = rows.filter { $0.rect.minY < height * band }
        let bottom = rows.filter { $0.rect.maxY > height * (1 - band) }.reversed()
        for row in Array(bottom) + top {
            if let label = wholeLabel(row.text), label.value <= limit { return label }
        }
        for row in Array(bottom) + top {
            let words = row.text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2, row.text.contains(where: \.isLetter) else { continue }
            for word in [words.first!, words.last!] where word.allSatisfy(\.isASCIIDigit) {
                if let label = PrintedLabel.parse(word), label.value <= limit { return label }
            }
        }
        return nil
    }
}
