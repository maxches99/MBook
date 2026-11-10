import Foundation
import MBookDomain

/// Запись списка литературы (ADR-118): текст как в книге и то, по чему её находят маркеры
/// в тексте — номер, фамилии и год, — и чем открыть: DOI, arXiv, ссылка.
public struct BibEntry: Codable, Hashable, Sendable, Identifiable {
    /// Порядковый номер записи в списке, с нуля.
    public var id: Int
    /// Номер записи в книге: «[12]», «12.» — у нумерованного списка.
    public var number: Int?
    public var text: String
    /// Начало записи до года — авторы; в нижнем регистре, без диакритики: по нему ищется
    /// фамилия из маркера «(Иванов, 2019)».
    public var authorsKey: String
    /// Фамилия первого автора, как в записи.
    public var firstAuthor: String?
    public var year: Int?
    /// «2020a» — буква после года.
    public var yearSuffix: String?
    public var doi: String?
    public var arxiv: String?
    public var url: URL?

    public init(id: Int, number: Int?, text: String, authorsKey: String, firstAuthor: String?, year: Int?, yearSuffix: String?,
                doi: String?, arxiv: String?, url: URL?) {
        self.id = id
        self.number = number
        self.text = text
        self.authorsKey = authorsKey
        self.firstAuthor = firstAuthor
        self.year = year
        self.yearSuffix = yearSuffix
        self.doi = doi
        self.arxiv = arxiv
        self.url = url
    }

    /// Чем открыть запись в «Книге по ссылке»: DOI или arXiv.
    public var identifier: ScholarlyID? {
        if let doi, let id = ScholarlyID.parse(doi) { return id }
        return arxiv.flatMap(ArXivID.parse).map(ScholarlyID.arxiv)
    }

    /// Что вставить в «Книгу по ссылке»: DOI, arXiv или адрес.
    public var openTarget: String? { identifier.map { $0.description } ?? url?.absoluteString }

    /// Подпись записи в поповере: «[12]» или «Smith, 2020a».
    public var label: String {
        if let number { return "[\(number)]" }
        return [firstAuthor, year.map { "\($0)\(yearSuffix ?? "")" }].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Список литературы книги: где он и что в нём. Хранится рядом с книгой (`references.json`),
/// чтобы не искать его при каждом открытии.
public struct Bibliography: Codable, Equatable, Sendable {
    public enum Style: String, Codable, Sendable {
        /// «[12]», «12.» — маркеры в тексте номерами.
        case numbered
        /// «Иванов И. И. 2019», «Smith, J. (2020a)» — маркеры «(Иванов, 2019)».
        case authorYear
    }

    public static let formatVersion = 1
    public var version = Bibliography.formatVersion
    public var style: Style
    /// Заголовок раздела, как в книге.
    public var heading: String
    public var entries: [BibEntry]
    /// В каком тексте (главе или странице) начинается раздел.
    public var startText: Int

    public init(style: Style, heading: String, entries: [BibEntry], startText: Int) {
        self.style = style
        self.heading = heading
        self.entries = entries
        self.startText = startText
    }

    /// Записи, на которые указывает маркер: по номерам или по фамилии с годом.
    public func entries(for marker: CitationMarker) -> [BibEntry] {
        var result: [BibEntry] = []
        for ref in marker.refs {
            switch ref {
            case .number(let number):
                if let entry = entries.first(where: { $0.number == number }), !result.contains(entry) { result.append(entry) }
            case .author(let surname, let year, let suffix):
                for entry in resolve(surname: surname, year: year, suffix: suffix) where !result.contains(entry) { result.append(entry) }
            }
        }
        return result
    }

    /// «Smith, 2020a»: записи с этим годом, где среди авторов есть фамилия. Буква — по ней,
    /// а если в записях букв нет — по порядку записей одного автора за год (a — первая).
    func resolve(surname: String, year: Int, suffix: String?) -> [BibEntry] {
        let key = BibliographyParser.fold(surname)
        guard !key.isEmpty else { return [] }
        let candidates = entries.filter { $0.year == year && BibliographyParser.containsWord(key, in: $0.authorsKey) }
        guard !candidates.isEmpty else { return [] }
        // Первым автором — точнее, чем «где-то среди авторов».
        let first = candidates.filter { BibliographyParser.fold($0.firstAuthor ?? "") == key }
        let pool = first.isEmpty ? candidates : first
        guard let suffix else { return pool.count == 1 ? pool : [pool[0]] }
        if let exact = pool.first(where: { $0.yearSuffix == suffix }) { return [exact] }
        let index = Int((suffix.unicodeScalars.first?.value ?? 97) - 97)
        return pool.indices.contains(index) && pool.allSatisfy({ $0.yearSuffix == nil }) ? [pool[index]] : []
    }
}

/// Поиск раздела «Список литературы» в тексте книги и разрезка его на записи (ADR-118).
public enum BibliographyParser {
    /// Заголовки раздела — строкой целиком, без номера и двоеточия.
    static let headings: Set<String> = [
        "references", "bibliography", "literature", "literature cited", "works cited", "references and notes",
        "notes and references", "selected bibliography", "reference list", "cited literature", "bibliographie",
        "literaturverzeichnis", "литература", "список литературы", "библиографический список", "библиография",
        "список использованной литературы", "список использованных источников", "использованная литература",
        "список источников", "источники и литература", "список цитированной литературы", "цитированная литература",
        "список источников и литературы", "литература и источники", "рекомендуемая литература", "список рекомендуемой литературы",
    ]

    /// Заголовки, на которых раздел кончается (если идёт дальше одной главы или страницы).
    static let stops: [String] = [
        "appendix", "appendices", "index", "subject index", "name index", "acknowledgements", "acknowledgments",
        "about the author", "supplementary", "приложение", "приложения", "предметный указатель", "именной указатель",
        "указатель", "об авторе", "об авторах", "сведения об авторах", "содержание", "оглавление",
    ]

    /// Строка — заголовок раздела литературы.
    public static func isHeading(_ line: String) -> Bool {
        headingKey(line).map(headings.contains) ?? false
    }

    static func isStop(_ line: String) -> Bool {
        guard let key = headingKey(line) else { return false }
        return stops.contains { key == $0 || key.hasPrefix($0 + " ") }
    }

    /// Строка без номера раздела («7.», «VII.», «§ 3»), двоеточия и лишних пробелов, в нижнем регистре.
    static func headingKey(_ line: String) -> String? {
        var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 70 else { return nil }
        text = text.replacingOccurrences(of: #"^(§\s*)?([0-9]{1,2}(\.[0-9]{1,2})*\.?|[IVXLC]{1,6}\.)\s+"#, with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " :.\t"))
        let words = text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return words.isEmpty ? nil : words
    }

    /// Список литературы в книге: последний раздел, после которого действительно записи.
    /// `texts` — главы или страницы по порядку; `continues` — раздел может идти через
    /// несколько текстов подряд (страницы PDF), иначе он кончается вместе с главой.
    public static func find(in texts: [String], continues: Bool = false) -> Bibliography? {
        var headingsFound: [(text: Int, line: Int, title: String)] = []
        let split = texts.map { $0.components(separatedBy: "\n") }
        for (index, lines) in split.enumerated() {
            for (number, line) in lines.enumerated() where isHeading(line) {
                headingsFound.append((index, number, line.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        for heading in headingsFound.reversed() {
            var body = Array(split[heading.text].dropFirst(heading.line + 1))
            if continues {
                var next = heading.text + 1
                while next < split.count, !body.contains(where: isStop) {
                    body += split[next]
                    next += 1
                }
            }
            if let stop = body.firstIndex(where: { isStop($0) || isHeading($0) }) { body = Array(body[..<stop]) }
            let (style, entries) = self.split(body)
            if entries.count >= 2 {
                return Bibliography(style: style, heading: heading.title, entries: entries, startText: heading.text)
            }
        }
        return nil
    }

    // MARK: - Разрезка на записи

    static let bracketNumber = try! NSRegularExpression(pattern: #"^\[(\d{1,4})\]\s*"#)
    static let dotNumber = try! NSRegularExpression(pattern: #"^(\d{1,4})[.)]\s+"#)
    static let yearPattern = try! NSRegularExpression(pattern: #"(?<![\d/.])(1[5-9]\d\d|20\d\d)([a-z])?(?![\d])"#)
    static let authorStart = try! NSRegularExpression(
        pattern: #"^(\p{Lu}[\p{L}'’\-]+(?:\s+(?:van|von|de|der|den|da|di|du|la|le)\s+\p{Lu}[\p{L}'’\-]+)?,?\s+(?:\p{Lu}\.|\p{Lu}[\p{Ll}'’\-]+)|[—–_-]{2,}|\p{Lu}[\p{L}'’\-]+,\s)"#
    )

    /// Строки раздела → записи. Нумерованный список — по «[n]» или «n.» в начале строки,
    /// когда номера идут подряд; иначе авторско-годовой: каждая строка — запись, если строки
    /// длинные (абзацы EPUB), или склейка переносов строк страницы PDF.
    public static func split(_ lines: [String]) -> (Bibliography.Style, [BibEntry]) {
        let cleaned = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isPageNumber($0) }
        guard !cleaned.isEmpty else { return (.numbered, []) }

        func numbered(_ pattern: NSRegularExpression) -> [(number: Int, text: String)] {
            var result: [(number: Int, text: String)] = []
            for line in cleaned {
                let ns = line as NSString
                if let match = pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                   let number = Int(ns.substring(with: match.range(at: 1))) {
                    let expected = (result.last?.number ?? 0) + 1
                    // Номер не по порядку («2019. Vol. 5» в продолжении) — это не начало записи.
                    if result.isEmpty ? number <= 5 : number == expected {
                        result.append((number, ns.substring(from: match.range.length)))
                        continue
                    }
                }
                guard !result.isEmpty else { continue }
                result[result.count - 1].text = join(result[result.count - 1].text, line)
            }
            return result
        }
        let bracket = numbered(bracketNumber)
        let dot = numbered(dotNumber)
        let best = bracket.count >= dot.count ? bracket : dot
        if best.count >= 2, Double(best.count) >= Double(cleaned.count) * 0.15 {
            var entries: [BibEntry] = []
            for item in best { entries.append(entry(from: item.text, id: entries.count, number: item.number, previous: entries.last)) }
            return (.numbered, entries)
        }

        // Авторско-годовой.
        let withYear = cleaned.filter { hasYear($0) }.count
        let average = cleaned.reduce(0) { $0 + $1.count } / cleaned.count
        var texts: [String] = []
        if Double(withYear) >= Double(cleaned.count) * 0.75 || average > 110 {
            texts = cleaned
        } else {
            for line in cleaned {
                // Новая запись: строка начинается с автора, а прошлая запись кончилась. Строка
                // с журналом («Physical Review D, 76») тоже с прописных — отличает её то, что у
                // автора рядом год или инициалы.
                if let last = texts.last, !(startsEntry(line) && (hasYear(withoutLinks(line)) || startsWithInitials(line)) && hasYear(last) && endsEntry(last)) {
                    texts[texts.count - 1] = join(last, line)
                } else {
                    texts.append(line)
                }
            }
        }
        var entries: [BibEntry] = []
        for text in texts where hasYear(text) || ScholarlyID.find(in: text).first != nil {
            entries.append(entry(from: text, id: entries.count, number: nil, previous: entries.last))
        }
        return (.authorYear, entries)
    }

    static func isPageNumber(_ line: String) -> Bool {
        line.count <= 4 && line.allSatisfy(\.isNumber)
    }

    static func hasYear(_ text: String) -> Bool {
        yearPattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    static func startsEntry(_ line: String) -> Bool {
        authorStart.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    /// Строка без адресов и DOI: год в «example.org/smith-2020» — не год записи.
    static func withoutLinks(_ line: String) -> String {
        line.replacingOccurrences(of: #"(https?://|10\.\d{4,9}/)\S+"#, with: "", options: .regularExpression)
    }

    static func startsWithInitials(_ line: String) -> Bool {
        surnameInitials.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    static let surnameInitials = try! NSRegularExpression(pattern: #"^\p{Lu}[\p{L}'’\-]+,?\s+\p{Lu}\."#)

    static func endsEntry(_ line: String) -> Bool {
        guard let last = line.last else { return false }
        return ".)]".contains(last) || last.isNumber || line.hasSuffix(".”") || line.hasSuffix(".»")
    }

    /// Склейка строки с продолжением: перенос внутри слова снимается, внутри DOI и адреса —
    /// нет (дефис там свой, и пробела быть не должно).
    static func join(_ head: String, _ tail: String) -> String {
        guard !head.isEmpty else { return tail }
        let lastToken = head.split(separator: " ").last.map(String.init) ?? ""
        let inIdentifier = lastToken.contains("http") || lastToken.range(of: #"10\.\d{4,9}/"#, options: .regularExpression) != nil
        if inIdentifier, head.hasSuffix("-") || head.hasSuffix("/") || head.hasSuffix(".") || head.hasSuffix("_") {
            return head + tail
        }
        if head.hasSuffix("-"), head.dropLast().last?.isLowercase == true, tail.first?.isLowercase == true {
            return String(head.dropLast()) + tail
        }
        return head + " " + tail
    }

    /// Запись из текста: год, авторы до года, DOI, arXiv, адрес. «——», «—» в начале — те же
    /// авторы, что у предыдущей записи.
    static func entry(from text: String, id: Int, number: Int?, previous: BibEntry?) -> BibEntry {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = value as NSString
        var year: Int?
        var suffix: String?
        var authorsEnd = min(ns.length, 160)
        if let match = yearPattern.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) {
            year = Int(ns.substring(with: match.range(at: 1)))
            if match.range(at: 2).location != NSNotFound { suffix = ns.substring(with: match.range(at: 2)) }
            authorsEnd = min(match.range.location, authorsEnd)
        }
        // ГОСТ: авторы — до заглавия; «Иванов И. И. Название // Журнал. 2019» — год далеко.
        if let slash = value.range(of: "//") { authorsEnd = min(authorsEnd, NSRange(slash, in: value).location) }
        var authors = ns.substring(to: authorsEnd)
        var first = firstSurname(authors)
        if authors.hasPrefix("——") || authors.hasPrefix("—") || authors.hasPrefix("––") || authors.hasPrefix("__"), let previous {
            authors = previous.authorsKey
            first = previous.firstAuthor
        }
        let ids = ScholarlyID.find(in: value)
        var doi: String?
        var arxiv: String?
        for id in ids {
            switch id {
            case .doi(let value): if doi == nil { doi = value }
            case .arxiv(let value): if arxiv == nil { arxiv = value.string }
            }
        }
        let url = ScholarlyID.urls(in: value).first { !$0.absoluteString.lowercased().contains("doi.org") }
        return BibEntry(id: id, number: number, text: value, authorsKey: fold(authors), firstAuthor: first, year: year,
                        yearSuffix: suffix, doi: doi, arxiv: arxiv, url: url)
    }

    /// Первая фамилия: первое слово с прописной, не инициал.
    static func firstSurname(_ authors: String) -> String? {
        for word in authors.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "(" }) {
            let letters = word.trimmingCharacters(in: CharacterSet.letters.inverted.subtracting(CharacterSet(charactersIn: "-'’")))
            guard let first = letters.first, first.isUppercase, letters.count >= 2, !letters.hasSuffix(".") else { continue }
            if word.hasSuffix("."), letters.count <= 3 { continue }
            return letters
        }
        return nil
    }

    /// Нижний регистр без диакритики и «ё».
    public static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "ё", with: "е")
    }

    /// Слово целиком в строке (не часть другого слова): «li» не находится в «Williams».
    static func containsWord(_ word: String, in text: String) -> Bool {
        var search = text.startIndex..<text.endIndex
        while let range = text.range(of: word, range: search) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            if !(before?.isLetter ?? false), !(after?.isLetter ?? false) { return true }
            search = range.upperBound..<text.endIndex
        }
        return false
    }
}
