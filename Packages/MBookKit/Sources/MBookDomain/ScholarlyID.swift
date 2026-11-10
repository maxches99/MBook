import Foundation

/// Идентификатор научной работы (ADR-118): DOI или номер препринта arXiv. Узнаётся в том,
/// что вставили в «Книгу по ссылке» (`10.1000/xyz`, `doi.org/…`, `arXiv:2401.01234`,
/// `arxiv.org/abs/…`, старые `hep-th/9901001`), в метаданных файла, на первой странице
/// статьи и в записях списка литературы. Здесь — только распознавание: без сети и без
/// разбора ответов (это `MBookLibrary/Scholarly`).
public enum ScholarlyID: Hashable, Sendable, Codable, CustomStringConvertible {
    case doi(String)
    case arxiv(ArXivID)

    public var description: String {
        switch self {
        case .doi(let doi): "doi:\(doi)"
        case .arxiv(let id): "arXiv:\(id.string)"
        }
    }

    /// Страница работы: doi.org или arxiv.org/abs.
    public var url: URL {
        switch self {
        case .doi(let doi): ScholarlyID.doiURL(doi)
        case .arxiv(let id): id.absURL
        }
    }

    /// DOI: у препринта arXiv — DOI DataCite (`10.48550/arXiv.…`).
    public var doi: String {
        switch self {
        case .doi(let doi): doi
        case .arxiv(let id): id.doi
        }
    }

    // MARK: - Разбор того, что вставили

    /// Всё поле целиком — один идентификатор: DOI, ссылка на DOI, номер или ссылка arXiv.
    /// Обычный адрес страницы (не doi.org и не arxiv.org) — не идентификатор: им займётся
    /// «Книга по ссылке», как раньше.
    public static func parse(_ text: String) -> ScholarlyID? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"'«»“”")))
        guard !raw.isEmpty, raw.count < 400 else { return nil }
        if let decoded = raw.removingPercentEncoding, decoded.contains("10.") || decoded.lowercased().contains("arxiv") { raw = decoded }
        raw = trimTrailing(raw)
        let lower = raw.lowercased()

        // Ссылки: doi.org, dx.doi.org, arxiv.org/abs, arxiv.org/pdf, export.arxiv.org. Разбираются
        // строкой, не URL: в старых DOI бывают «<>», с которыми адрес не собрать.
        var address = Substring(raw)
        for scheme in ["https://", "http://"] where address.lowercased().hasPrefix(scheme) { address = address.dropFirst(scheme.count) }
        let hostEnd = address.firstIndex(of: "/") ?? address.endIndex
        let host = address[..<hostEnd].lowercased()
        let path = address[hostEnd...].drop { $0 == "/" }
        if host == "doi.org" || host.hasSuffix(".doi.org") {
            return normalizedDOI(String(path)).map(fromDOI)
        }
        if host == "arxiv.org" || host.hasSuffix(".arxiv.org") {
            var rest = String(path.split(separator: "?").first ?? path)
            for prefix in ["abs/", "pdf/", "format/", "html/"] where rest.lowercased().hasPrefix(prefix) {
                rest = String(rest.dropFirst(prefix.count))
                break
            }
            if rest.lowercased().hasSuffix(".pdf") { rest = String(rest.dropLast(4)) }
            return ArXivID.parse(rest).map(ScholarlyID.arxiv)
        }
        // Другой сайт — не идентификатор.
        if lower.contains("://") { return nil }
        // Приставки: «doi:», «DOI 10.…», «arXiv:», «arxiv 2401.…».
        for prefix in ["doi:", "doi ", "doi.", "info:doi/", "urn:doi:"] where lower.hasPrefix(prefix) {
            return normalizedDOI(String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)).map(fromDOI)
        }
        for prefix in ["arxiv:", "arxiv "] where lower.hasPrefix(prefix) {
            return ArXivID.parse(String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)).map(ScholarlyID.arxiv)
        }
        if lower.hasPrefix("10.") { return normalizedDOI(raw).map(fromDOI) }
        return ArXivID.parse(raw).map(ScholarlyID.arxiv)
    }

    /// DOI препринта arXiv (DataCite) — это arXiv: PDF и сведения берутся у него.
    static func fromDOI(_ doi: String) -> ScholarlyID {
        let lower = doi.lowercased()
        if lower.hasPrefix("10.48550/arxiv."), let id = ArXivID.parse(String(doi.dropFirst("10.48550/arxiv.".count))) {
            return .arxiv(id)
        }
        return .doi(doi)
    }

    /// DOI как он есть: «10.» + префикс регистратора + «/» + суффикс без пробелов.
    /// Регистр сохраняется (DOI к нему нечувствительны, сравнивать — `doiKey`).
    public static func normalizedDOI(_ text: String) -> String? {
        let value = trimTrailing(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let match = doiExact.firstMatch(in: value, range: NSRange(location: 0, length: (value as NSString).length)),
              match.range.length == (value as NSString).length else { return nil }
        return value
    }

    /// Ключ для сравнения DOI: без регистра.
    public static func doiKey(_ doi: String) -> String { doi.lowercased() }

    public static func doiURL(_ doi: String) -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/():;"))
        let path = doi.addingPercentEncoding(withAllowedCharacters: allowed) ?? doi
        return URL(string: "https://doi.org/" + path) ?? URL(string: "https://doi.org")!
    }

    // MARK: - Поиск в тексте

    /// Идентификаторы в произвольном тексте (первая страница статьи, запись списка
    /// литературы, метаданные PDF) — по порядку, без повторов. Голые номера вида
    /// «1234.5678» в тексте не берутся: это могут быть просто числа; arXiv — только
    /// с приставкой «arXiv:» или ссылкой на arxiv.org.
    public static func find(in text: String) -> [ScholarlyID] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var found: [(location: Int, id: ScholarlyID)] = []
        for match in doiInText.matches(in: text, range: whole) {
            let candidate = trimTrailing(ns.substring(with: match.range))
            if let doi = normalizedDOI(candidate) { found.append((match.range.location, fromDOI(doi))) }
        }
        for match in arxivInText.matches(in: text, range: whole) where match.numberOfRanges > 1 {
            let range = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard range.location != NSNotFound else { continue }
            if let id = ArXivID.parse(trimTrailing(ns.substring(with: range))) { found.append((match.range.location, .arxiv(id))) }
        }
        var seen: Set<String> = []
        return found.sorted { $0.location < $1.location }.compactMap { item in
            let key = item.id.description.lowercased()
            return seen.insert(key).inserted ? item.id : nil
        }
    }

    /// Ссылки http(s) в тексте — для записей списка литературы без DOI.
    public static func urls(in text: String) -> [URL] {
        let ns = text as NSString
        return urlInText.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            URL(string: trimTrailing(ns.substring(with: match.range)))
        }
    }

    /// Хвостовая пунктуация — не часть идентификатора: точка в конце предложения,
    /// запятая, незакрытая скобка «(см. 10.1000/xyz)».
    static func trimTrailing(_ text: String) -> String {
        var value = Substring(text)
        while let last = value.last {
            if ".,;:".contains(last) {
                value = value.dropLast()
            } else if let open = [")": "(", "]": "[", "}": "{", ">": "<"][String(last)] {
                let opens = value.filter { String($0) == open }.count
                let closes = value.filter { $0 == last }.count
                guard closes > opens else { break }
                value = value.dropLast()
            } else {
                break
            }
        }
        return String(value)
    }

    /// Рекомендованное Crossref выражение, чуть шире: SICI-идентификаторы старых
    /// журналов Wiley бывают с «<>» и «#».
    private static let doiExact = try! NSRegularExpression(pattern: #"10\.\d{4,9}/[^\s"«»]+"#)
    private static let doiInText = try! NSRegularExpression(pattern: #"(?<![\w.])10\.\d{4,9}/[^\s"«»<>]+"#)
    private static let arxivInText = try! NSRegularExpression(
        pattern: #"(?i)(?:arxiv\s*:\s*|arxiv\.org/(?:abs|pdf)/)(?:(\d{4}\.\d{4,5}(?:v\d+)?)|([a-z]+(?:-[a-z]+)?(?:\.[a-z]{2})?/\d{7}(?:v\d+)?))"#
    )
    private static let urlInText = try! NSRegularExpression(pattern: #"https?://[^\s"<>«»]+"#)
}

/// Номер arXiv: новый вид «ГГММ.NNNNN» (с 2007 года; пять цифр — с 2015-го) и старый
/// «архив/ГГММNNN» («hep-th/9901001», «math.GT/0309136»). Версия «v2» — отдельно.
public struct ArXivID: Hashable, Sendable, Codable, CustomStringConvertible {
    /// Без версии.
    public var id: String
    public var version: Int?

    public init(id: String, version: Int? = nil) {
        self.id = id
        self.version = version
    }

    public var string: String { version.map { "\(id)v\($0)" } ?? id }
    public var description: String { string }
    public var isOldStyle: Bool { id.contains("/") }

    public var absURL: URL { URL(string: "https://arxiv.org/abs/\(string)")! }
    public var pdfURL: URL { URL(string: "https://arxiv.org/pdf/\(string)")! }
    /// DOI DataCite, который arXiv присваивает каждому препринту.
    public var doi: String { "10.48550/arXiv.\(id)" }

    /// Год по номеру: «2401.01234» — 2024, «hep-th/9901001» — 1999.
    public var year: Int? {
        let digits = isOldStyle ? String(id.split(separator: "/").last ?? "") : id
        guard let yy = Int(digits.prefix(2)) else { return nil }
        return yy >= 91 ? 1900 + yy : 2000 + yy
    }

    /// Основной раздел старого номера («hep-th»); у нового номера его не видно.
    public var archive: String? {
        isOldStyle ? id.split(separator: "/").first.map { String($0.split(separator: ".").first ?? $0) } : nil
    }

    public static func parse(_ text: String) -> ArXivID? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = value as NSString
        let whole = NSRange(location: 0, length: ns.length)
        if let match = newStyle.firstMatch(in: value, range: whole), match.range == whole {
            let yymm = ns.substring(with: match.range(at: 1))
            let number = ns.substring(with: match.range(at: 2))
            guard validMonth(yymm), let year = Int(yymm.prefix(2)) else { return nil }
            // До 2015 года — четыре цифры номера, потом пять.
            guard year >= 15 ? number.count == 5 : number.count == 4 else { return nil }
            // Новые номера начались в апреле 2007-го.
            guard year > 7 || (year == 7 && (Int(yymm.suffix(2)) ?? 0) >= 4) else { return nil }
            return ArXivID(id: "\(yymm).\(number)", version: version(ns, match.range(at: 3)))
        }
        if let match = oldStyle.firstMatch(in: value, range: whole), match.range == whole {
            let archive = ns.substring(with: match.range(at: 1))
            let digits = ns.substring(with: match.range(at: 2))
            guard knownArchives.contains(String(archive.lowercased().split(separator: ".").first ?? "")),
                  validMonth(String(digits.prefix(4))) else { return nil }
            // Подраздел пишется прописными: «math.GT».
            let parts = archive.split(separator: ".", maxSplits: 1)
            let name = parts.count == 2 ? "\(parts[0].lowercased()).\(parts[1].uppercased())" : archive.lowercased()
            return ArXivID(id: "\(name)/\(digits)", version: version(ns, match.range(at: 3)))
        }
        return nil
    }

    private static func validMonth(_ yymm: String) -> Bool {
        guard yymm.count == 4, let month = Int(yymm.suffix(2)) else { return false }
        return (1...12).contains(month)
    }

    private static func version(_ text: NSString, _ range: NSRange) -> Int? {
        guard range.location != NSNotFound else { return nil }
        return Int(text.substring(with: range).dropFirst())
    }

    private static let newStyle = try! NSRegularExpression(pattern: #"^(\d{4})\.(\d{4,5})(v\d+)?$"#, options: .caseInsensitive)
    private static let oldStyle = try! NSRegularExpression(pattern: #"^([a-z]+(?:-[a-z]+)?(?:\.[a-z]{2})?)/(\d{7})(v\d+)?$"#,
                                                           options: .caseInsensitive)
    /// Архивы старых номеров (до апреля 2007-го).
    static let knownArchives: Set<String> = [
        "acc-phys", "adap-org", "alg-geom", "ao-sci", "astro-ph", "atom-ph", "bayes-an", "chao-dyn", "chem-ph", "cmp-lg",
        "comp-gas", "cond-mat", "cs", "dg-ga", "funct-an", "gr-qc", "hep-ex", "hep-lat", "hep-ph", "hep-th", "math",
        "math-ph", "mtrl-th", "nlin", "nucl-ex", "nucl-th", "patt-sol", "physics", "plasm-ph", "q-alg", "q-bio", "q-fin",
        "quant-ph", "solv-int", "stat", "supr-con",
    ]
}
