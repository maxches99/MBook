import Foundation

/// Ссылка на источник в тексте (ADR-118): «[12]», «[3–5, 9]», «[12, с. 45]», «(Иванов, 2019)»,
/// «(Smith et al., 2020a; Brown & Lee, 2019)», «Smith et al. (2020)».
public struct CitationMarker: Equatable, Sendable {
    public enum Ref: Equatable, Sendable {
        case number(Int)
        case author(surname: String, year: Int, suffix: String?)
    }

    /// Где маркер в тексте — в единицах UTF-16 того текста, что разбирали.
    public var range: NSRange
    public var refs: [Ref]
    /// Страница или другое уточнение: «с. 45», «p. 12».
    public var locator: String?

    public init(range: NSRange, refs: [Ref], locator: String? = nil) {
        self.range = range
        self.refs = refs
        self.locator = locator
    }
}

public enum CitationMarkers {
    /// Больше номеров в одном диапазоне «[1–400]» не раскрываем — это не ссылка.
    static let maxRange = 60

    /// Все маркеры в тексте по порядку. Мягкие переносы (U+00AD) строки вёрстки не мешают:
    /// разбор идёт по тексту без них, диапазоны возвращаются в исходных единицах.
    public static func markers(in text: String) -> [CitationMarker] {
        let (clean, map) = withoutSoftHyphens(text)
        let ns = clean as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var result: [CitationMarker] = []
        for match in bracket.matches(in: clean, range: whole) {
            let inner = ns.substring(with: match.range(at: 1))
            if let parsed = parseBracket(inner) { result.append(CitationMarker(range: match.range, refs: parsed.refs, locator: parsed.locator)) }
        }
        for match in paren.matches(in: clean, range: whole) {
            let inner = ns.substring(with: match.range(at: 1))
            if let parsed = parseAuthorYear(inner) { result.append(CitationMarker(range: match.range, refs: parsed.refs, locator: parsed.locator)) }
        }
        for match in narrative.matches(in: clean, range: whole) {
            let surname = ns.substring(with: match.range(at: 1))
            guard !stopWords.contains(BibliographyParser.fold(surname)) else { continue }
            let inner = ns.substring(with: match.range(at: 2))
            guard let years = yearsAndLocator(inner), !years.refs.isEmpty else { continue }
            // «(2020)» сразу за фамилией — тот же маркер, что и в скобках, но шире: с фамилией.
            let range = match.range
            result.removeAll { NSIntersectionRange($0.range, range).length > 0 }
            result.append(CitationMarker(range: range, refs: years.refs.map { .author(surname: surname, year: $0.year, suffix: $0.suffix) },
                                         locator: years.locator))
        }
        return result.sorted { $0.range.location < $1.range.location }.map { marker in
            var marker = marker
            marker.range = original(marker.range, map: map)
            return marker
        }
    }

    /// Маркер, внутри которого позиция `offset`: разбирается абзац вокруг неё.
    public static func marker(at offset: Int, in text: String) -> CitationMarker? {
        let ns = text as NSString
        guard offset >= 0, offset <= ns.length else { return nil }
        let paragraph = ns.paragraphRange(for: NSRange(location: min(offset, max(ns.length - 1, 0)), length: 0))
        // Абзацы-простыни: не больше пары тысяч знаков вокруг.
        let start = max(paragraph.location, offset - 1500)
        let end = min(paragraph.location + paragraph.length, offset + 1500)
        let window = NSRange(location: start, length: max(end - start, 0))
        let chunk = ns.substring(with: window)
        return markers(in: chunk).first { NSLocationInRange(offset - start, $0.range) || offset - start == NSMaxRange($0.range) - 1 }
            .map { marker in
                var marker = marker
                marker.range.location += start
                return marker
            }
    }

    // MARK: - Квадратные скобки

    private static let bracket = try! NSRegularExpression(pattern: #"\[([^\[\]\n]{1,120})\]"#)
    private static let locatorPattern = try! NSRegularExpression(
        pattern: #"^(?:с|c|p|pp|s|стр|ss|vol|т|гл|ch|fig|рис|табл|л)\.?\s*[0-9ivxlcIVXLC][0-9ivxlcIVXLC\s,–\-—.]*$"#, options: .caseInsensitive
    )

    /// «12», «3–5, 9», «1; 4», «12, с. 45», «Иванов, 2019, с. 5».
    static func parseBracket(_ inner: String) -> (refs: [CitationMarker.Ref], locator: String?)? {
        let text = inner.trimmingCharacters(in: .whitespaces)
        guard let first = text.first else { return nil }
        if first.isNumber {
            var refs: [CitationMarker.Ref] = []
            var locator: String?
            for group in text.components(separatedBy: ";") {
                for part in group.components(separatedBy: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
                    if locator != nil { locator! += ", " + part; continue }
                    if isLocator(part) {
                        locator = part
                        continue
                    }
                    guard let numbers = range(part) else { return nil }
                    refs += numbers.map(CitationMarker.Ref.number)
                }
                if locator != nil { locator = locator?.trimmingCharacters(in: .whitespaces) }
            }
            return refs.isEmpty ? nil : (refs, locator)
        }
        // ГОСТ: «[Иванов, 2019, с. 5]» — авторско-годовая ссылка в квадратных скобках.
        return parseAuthorYear(text)
    }

    static func isLocator(_ part: String) -> Bool {
        locatorPattern.firstMatch(in: part, range: NSRange(location: 0, length: (part as NSString).length)) != nil
    }

    /// «5», «3–5», «3-5», «3—5» → номера.
    static func range(_ part: String) -> [Int]? {
        let pieces = part.components(separatedBy: CharacterSet(charactersIn: "-–—")).map { $0.trimmingCharacters(in: .whitespaces) }
        guard pieces.allSatisfy({ !$0.isEmpty && $0.count <= 4 && $0.allSatisfy(\.isASCIIDigitCharacter) }) else { return nil }
        let numbers = pieces.compactMap(Int.init)
        guard numbers.allSatisfy({ $0 > 0 }) else { return nil }
        if numbers.count == 1 { return numbers }
        guard numbers.count == 2, numbers[1] > numbers[0], numbers[1] - numbers[0] <= maxRange else { return nil }
        return Array(numbers[0]...numbers[1])
    }

    // MARK: - Автор и год

    private static let paren = try! NSRegularExpression(pattern: #"\(([^()\n]{5,240})\)"#)
    private static let narrative = try! NSRegularExpression(
        pattern: #"(\p{Lu}[\p{L}'’\-]+)(?:\s+(?:et al\.?|и др\.|и соавт\.|(?:and|&|и)\s+\p{Lu}[\p{L}'’\-]+))?\s+\(((?:1[5-9]|20)\d\d[a-z]?(?:\s*[,;]\s*(?:(?:1[5-9]|20)\d\d[a-z]?|(?:p|pp|с|c|s)\.?\s*[0-9][0-9–\-]*))*)\)"#
    )
    private static let yearToken = try! NSRegularExpression(pattern: #"(?<![\d])((?:1[5-9]|20)\d\d)([a-z])?(?![\d])"#)
    /// Начала ссылок в скобках, которые к фамилии не относятся.
    private static let leads = ["see also ", "see ", "e.g., ", "e.g. ", "cf. ", "i.e. ", "см. также ", "см. ", "ср. ", "напр. ", "например, ", "например "]
    /// Слова с прописной перед «(2019)», которые не фамилии: начала предложений, месяцы.
    static let stopWords: Set<String> = [
        "in", "the", "see", "and", "since", "until", "from", "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december", "в", "с", "до", "после", "году", "год", "по", "на", "и",
    ]

    /// «Иванов, 2019», «Smith et al., 2020a; Brown & Lee 2019», «Smith, 2019, 2020», «Иванов, 2019, с. 5».
    static func parseAuthorYear(_ inner: String) -> (refs: [CitationMarker.Ref], locator: String?)? {
        var refs: [CitationMarker.Ref] = []
        var locator: String?
        for rawPart in inner.components(separatedBy: ";") {
            var part = rawPart.trimmingCharacters(in: .whitespaces)
            for lead in leads where part.lowercased().hasPrefix(lead) { part = String(part.dropFirst(lead.count)); break }
            let ns = part as NSString
            guard let firstYear = yearToken.firstMatch(in: part, range: NSRange(location: 0, length: ns.length)) else { return nil }
            let authors = ns.substring(to: firstYear.range.location).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            guard let surname = surname(of: authors) else { return nil }
            guard let years = yearsAndLocator(ns.substring(from: firstYear.range.location)) else { return nil }
            refs += years.refs.map { .author(surname: surname, year: $0.year, suffix: $0.suffix) }
            if let found = years.locator { locator = found }
        }
        return refs.isEmpty ? nil : (refs, locator)
    }

    /// «2019, 2020a, p. 5» → годы и уточнение. Что-то постороннее — не ссылка.
    static func yearsAndLocator(_ text: String) -> (refs: [(year: Int, suffix: String?)], locator: String?)? {
        var years: [(year: Int, suffix: String?)] = []
        var locator: String?
        for piece in text.components(separatedBy: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !piece.isEmpty {
            if locator != nil { locator! += ", " + piece; continue }
            let ns = piece as NSString
            if let match = yearToken.firstMatch(in: piece, range: NSRange(location: 0, length: ns.length)), match.range.length == ns.length {
                let year = Int(ns.substring(with: match.range(at: 1)))!
                let suffix = match.range(at: 2).location == NSNotFound ? nil : ns.substring(with: match.range(at: 2))
                years.append((year, suffix))
            } else if isLocator(piece) {
                locator = piece
            } else {
                return nil
            }
        }
        return years.isEmpty ? nil : (years, locator)
    }

    /// Фамилия первого автора: «Smith et al.» → Smith, «Иванов и Петров» → Иванов,
    /// «van der Waals» → Waals не берём — первое слово с прописной: «Waals»… поэтому частицы
    /// пропускаются, а фамилия — первое слово с прописной после них.
    static func surname(of authors: String) -> String? {
        let words = authors.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty, words.count <= 12 else { return nil }
        let particles: Set<String> = ["van", "von", "de", "der", "den", "da", "di", "du", "la", "le", "фон", "де"]
        for word in words {
            let letters = word.trimmingCharacters(in: CharacterSet.letters.inverted.subtracting(CharacterSet(charactersIn: "-'’")))
            if particles.contains(letters.lowercased()) { continue }
            guard let first = letters.first, first.isUppercase, letters.count >= 2 else { return nil }
            return letters
        }
        return nil
    }

    // MARK: - Мягкие переносы

    static func withoutSoftHyphens(_ text: String) -> (String, [Int]?) {
        guard text.contains("\u{00AD}") else { return (text, nil) }
        var map: [Int] = []
        var units: [UInt16] = []
        var offset = 0
        for unit in text.utf16 {
            if unit != 0x00AD {
                units.append(unit)
                map.append(offset)
            }
            offset += 1
        }
        map.append(offset)
        return (String(decoding: units, as: UTF16.self), map)
    }

    static func original(_ range: NSRange, map: [Int]?) -> NSRange {
        guard let map, range.location < map.count else { return range }
        let start = map[range.location]
        let endIndex = min(NSMaxRange(range), map.count - 1)
        let end = endIndex > 0 ? map[endIndex - 1] + 1 : start
        return NSRange(location: start, length: max(end - start, 0))
    }
}

private extension Character {
    var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}
