import Foundation
import MBookDomain

/// Ссылки на источник (ADR-118): ГОСТ Р 7.0.5–2008 (библиографическая ссылка), ГОСТ Р
/// 7.0.100–2018 (библиографическое описание), APA 7 и BibTeX — и «цитата с источником» для
/// буфера обмена. Чистые функции: всё, что нужно, — в `CitationSource`.
public enum CitationFormatter {
    // MARK: - Цитата с источником

    /// Цитата и ссылка на источник со страницей, если она известна (`page` — печатный номер).
    public static func quote(_ text: String, source: CitationSource, style: CitationStyle, page: String?,
                             accessed: Date = Date()) -> String {
        let body = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "«»“”\"„ "))
        switch style {
        case .gost2008, .gost2018:
            return "«\(body)»\n\n" + reference(source, style: style, page: page, accessed: accessed)
        case .apa7:
            let quoted = source.isCyrillic ? "«\(body)»" : "“\(body)”"
            return "\(quoted) \(apaInText(source, page: page))\n\n" + apa(source)
        case .bibtex:
            let key = bibtexKey(source)
            let locator = page.map { "[p.~\(escapeBibTeX($0))]" } ?? ""
            return "``\(escapeBibTeX(body))'' \\cite\(locator){\(key)}\n\n" + bibtex(source, key: key)
        }
    }

    /// Ссылка на работу в стиле — для «Скопировать ссылку на страницу» и списка литературы.
    public static func reference(_ source: CitationSource, style: CitationStyle, page: String? = nil,
                                 accessed: Date = Date()) -> String {
        switch style {
        case .gost2008: gost2008(source, page: page, accessed: accessed)
        case .gost2018: gost2018(source, page: page, accessed: accessed)
        case .apa7: apa(source)
        case .bibtex: bibtex(source, key: bibtexKey(source))
        }
    }

    // MARK: - ГОСТ: общее

    struct GOSTTerms {
        let volume, issue, pages, page, etAl, editedBy, thesis, electronic: String

        static let ru = GOSTTerms(volume: "Т.", issue: "№", pages: "С.", page: "С.", etAl: "[и др.]", editedBy: "под ред.",
                                  thesis: "дис.", electronic: "[Электронный ресурс]")
        static let latin = GOSTTerms(volume: "Vol.", issue: "no.", pages: "P.", page: "P.", etAl: "[et al.]", editedBy: "ed. by",
                                     thesis: "diss.", electronic: "[Электронный ресурс]")
    }

    /// «Иванов И. И.» — заголовок записи (ГОСТ 7.0.5), «Иванов, И. И.» — ГОСТ 7.0.100.
    static func gostHeading(_ name: PersonName, comma: Bool) -> String {
        let initials = name.initials
        guard !initials.isEmpty else { return name.family }
        return name.family + (comma ? ", " : " ") + initials
    }

    /// «И. И. Иванов» — сведения об ответственности.
    static func gostResponsibility(_ name: PersonName) -> String {
        let initials = name.initials
        return initials.isEmpty ? name.family : initials + " " + name.family
    }

    /// Области описания через «. » (или «. – »): после «?», «!» и точки — только пробел.
    static func areas(_ parts: [String], separator: String) -> String {
        var result = ""
        for part in parts.map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            if result.isEmpty {
                result = part
            } else if let last = result.last, ".?!".contains(last) {
                result += separator == ". " ? " " + part : " – " + part
            } else {
                result += separator + part
            }
        }
        if let last = result.last, !".?!".contains(last) { result += "." }
        return result
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "dd.MM.yyyy"
        return formatter.string(from: date)
    }

    /// Выходные данные: «М. : Наука, 2019», «Наука, 2019», «М., 2019», «2019».
    static func imprint(place: String?, publisher: String?, year: Int?) -> String {
        let yearText = year.map(String.init)
        switch (place, publisher) {
        case let (place?, publisher?): return "\(place) : \(publisher)" + (yearText.map { ", \($0)" } ?? "")
        case let (place?, nil): return place + (yearText.map { ", \($0)" } ?? "")
        case let (nil, publisher?): return publisher + (yearText.map { ", \($0)" } ?? "")
        case (nil, nil): return yearText ?? ""
        }
    }

    /// Том и выпуск: «Т. 5, № 2».
    static func volumeIssue(_ source: CitationSource, terms: GOSTTerms) -> String {
        [source.volume.map { "\(terms.volume) \($0)" }, source.issue.map { "\(terms.issue) \($0)" }]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// Страницы: цитируемая — «С. 45», иначе диапазон работы в журнале — «С. 10–20».
    static func pagesText(_ source: CitationSource, page: String?, terms: GOSTTerms) -> String? {
        if let page { return "\(terms.page) \(page)" }
        return source.pages.map { "\(terms.pages) \($0.replacingOccurrences(of: "-", with: "–"))" }
    }

    static func isAnalytic(_ source: CitationSource) -> Bool {
        source.container != nil && [.article, .chapter, .proceedings].contains(source.kind)
    }

    static func isElectronic(_ source: CitationSource) -> Bool {
        source.kind == .preprint || (source.doi == nil && source.url != nil)
    }

    // MARK: - ГОСТ Р 7.0.5–2008

    static func gost2008(_ source: CitationSource, page: String?, accessed: Date) -> String {
        let terms = source.isCyrillic ? GOSTTerms.ru : .latin
        let authors = source.authors
        var head = ""
        if (1...3).contains(authors.count) { head = gostHeading(authors[0], comma: false) + " " }
        var title = source.title
        if source.kind == .thesis { title += " : \(terms.thesis)" }
        if isElectronic(source) { title += " \(terms.electronic)" }
        if authors.count >= 2 {
            let names = authors.prefix(3).map(gostResponsibility).joined(separator: ", ")
            title += " / " + names + (authors.count > 3 ? " \(terms.etAl)" : "")
        }
        var parts: [String] = []
        if source.kind == .preprint {
            let id = source.arxiv.map { "arXiv:\($0.string)" }
            parts = [head + title + (source.container.map { " // \($0)" } ?? " // arXiv"), source.year.map(String.init) ?? "",
                     id ?? "", page.map { "\(terms.page) \($0)" } ?? ""]
        } else if isAnalytic(source), let container = source.container {
            var host = " // " + container
            if !source.editors.isEmpty {
                host += " / \(terms.editedBy) " + source.editors.prefix(3).map(gostResponsibility).joined(separator: ", ")
            }
            let imprintText = source.kind == .article
                ? (source.year.map(String.init) ?? "")
                : imprint(place: source.place, publisher: source.publisher, year: source.year)
            parts = [head + title + host, imprintText, volumeIssue(source, terms: terms), pagesText(source, page: page, terms: terms) ?? ""]
        } else {
            parts = [head + title, imprint(place: source.place, publisher: source.publisher, year: source.year),
                     page.map { "\(terms.page) \($0)" } ?? ""]
        }
        if let doi = source.doi, source.kind != .preprint { parts.append("DOI: \(doi)") }
        if isElectronic(source), let link = source.arxiv?.absURL ?? source.url {
            parts.append("URL: \(link.absoluteString) (дата обращения: \(dateText(accessed)))")
        }
        return areas(parts, separator: ". ")
    }

    // MARK: - ГОСТ Р 7.0.100–2018

    static func gost2018(_ source: CitationSource, page: String?, accessed: Date) -> String {
        let terms = source.isCyrillic ? GOSTTerms.ru : .latin
        let authors = source.authors
        // 1–3 автора — заголовок по первому; 4 — все в сведениях об ответственности; 5 и больше — три [и др.].
        var head = ""
        if (1...3).contains(authors.count) { head = gostHeading(authors[0], comma: true) + " " }
        var title = source.title
        if source.kind == .thesis { title += " : \(terms.thesis)" }
        if !authors.isEmpty {
            let listed = authors.count == 4 ? Array(authors) : Array(authors.prefix(3))
            title += " / " + listed.map(gostResponsibility).joined(separator: ", ") + (authors.count > 4 ? " \(terms.etAl)" : "")
        }
        let electronic = isElectronic(source)
        let content = electronic ? "Текст : электронный" : "Текст : непосредственный"
        var parts: [String]
        if source.kind == .preprint || (isAnalytic(source) && source.container != nil) {
            var host = " // " + (source.container ?? "arXiv")
            if !source.editors.isEmpty {
                host += " / \(terms.editedBy) " + source.editors.prefix(3).map(gostResponsibility).joined(separator: ", ")
            }
            let imprintText = source.kind == .article || source.kind == .preprint
                ? (source.year.map(String.init) ?? "")
                : imprint(place: source.place, publisher: source.publisher, year: source.year)
            parts = [head + title, content + host, imprintText, volumeIssue(source, terms: terms),
                     source.kind == .preprint ? (source.arxiv.map { "arXiv:\($0.string)" } ?? "") : "",
                     pagesText(source, page: page, terms: terms) ?? ""]
        } else {
            parts = [head + title, imprint(place: source.place, publisher: source.publisher, year: source.year),
                     page.map { "\(terms.page) \($0)" } ?? "", source.isbn.map { "ISBN \($0)" } ?? ""]
        }
        if let doi = source.doi, source.kind != .preprint { parts.append("DOI \(doi)") }
        if electronic, let link = source.arxiv?.absURL ?? source.url {
            parts.append("URL: \(link.absoluteString) (дата обращения: \(dateText(accessed)))")
        }
        if !(source.kind == .preprint || (isAnalytic(source) && source.container != nil)) { parts.append(content) }
        return areas(parts, separator: ". – ")
    }

    // MARK: - APA 7

    static func apaName(_ name: PersonName) -> String {
        let initials = name.initials
        return initials.isEmpty ? name.family : "\(name.family), \(initials)"
    }

    static func apaAuthors(_ authors: [PersonName]) -> String {
        let names = authors.map(apaName)
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]), & \(names[1])"
        case 3...20: return names.dropLast().joined(separator: ", ") + ", & " + names[names.count - 1]
        default: return names.prefix(19).joined(separator: ", ") + ", . . . " + names[names.count - 1]
        }
    }

    /// Библиографическая запись APA 7 — простым текстом, без курсива.
    public static func apa(_ source: CitationSource) -> String {
        func sentence(_ text: String) -> String {
            guard let last = text.last else { return text }
            return ".?!".contains(last) ? text : text + "."
        }
        let authors = apaAuthors(source.authors)
        let date = "(\(source.year.map(String.init) ?? "n.d."))."
        var title = source.title
        var rest: [String] = []
        switch source.kind {
        case .article where source.container != nil:
            var host = source.container ?? ""
            if let volume = source.volume { host += ", \(volume)" + (source.issue.map { "(\($0))" } ?? "") }
            if let pages = source.pages { host += ", \(pages.replacingOccurrences(of: "-", with: "–"))" }
            rest = [sentence(host)]
        case .chapter, .proceedings:
            var host = "In "
            if !source.editors.isEmpty {
                let editors = source.editors.map { name -> String in
                    let initials = name.initials
                    return initials.isEmpty ? name.family : "\(initials) \(name.family)"
                }
                let joined = editors.count == 1 ? editors[0]
                    : editors.count == 2 ? editors.joined(separator: " & ")
                    : editors.dropLast().joined(separator: ", ") + ", & " + editors[editors.count - 1]
                host += joined + (editors.count > 1 ? " (Eds.), " : " (Ed.), ")
            }
            host += source.container ?? ""
            if let pages = source.pages { host += " (pp. \(pages.replacingOccurrences(of: "-", with: "–")))" }
            rest = [sentence(host), source.publisher.map(sentence) ?? ""]
        case .preprint:
            if let arxiv = source.arxiv { title += " (arXiv:\(arxiv.string))" }
            rest = [sentence(source.container ?? "arXiv")]
        case .thesis:
            title += " [Doctoral dissertation" + (source.publisher.map { ", \($0)" } ?? "") + "]"
        default:
            rest = [source.publisher.map(sentence) ?? ""]
        }
        let head = authors.isEmpty ? [sentence(title), date] : [sentence(authors), date, sentence(title)]
        let link = source.doi.map { ScholarlyID.doiURL($0).absoluteString }
            ?? (source.kind == .preprint ? source.arxiv.map { "https://doi.org/\($0.doi)" } : nil)
            ?? source.url?.absoluteString
        return (head + rest + [link ?? ""]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Ссылка в тексте APA: «(Smith, 2020, p. 15)», «(Smith & Doe, 2020)», «(Smith et al., 2020)».
    public static func apaInText(_ source: CitationSource, page: String?) -> String {
        let ru = source.isCyrillic
        let names = source.authors.map(\.family)
        var who: String
        switch names.count {
        case 0: who = "“\(source.title)”"
        case 1: who = names[0]
        case 2: who = names[0] + (ru ? " и " : " & ") + names[1]
        default: who = names[0] + (ru ? " и др." : " et al.")
        }
        who += ", " + (source.year.map(String.init) ?? (ru ? "б. г." : "n.d."))
        if let page { who += ", " + (ru ? "с. " : "p. ") + page }
        return "(\(who))"
    }

    // MARK: - BibTeX

    static func bibtexType(_ source: CitationSource) -> String {
        switch source.kind {
        case .article: source.container == nil ? "misc" : "article"
        case .book: "book"
        case .chapter: source.container == nil ? "misc" : "incollection"
        case .proceedings: source.container == nil ? "misc" : "inproceedings"
        case .thesis: "phdthesis"
        case .report: "techreport"
        case .preprint, .other: "misc"
        }
    }

    /// Ключ: фамилия первого автора латиницей, год, первое значимое слово названия — «ivanov2019istoriya».
    public static func bibtexKey(_ source: CitationSource) -> String {
        let surname = ascii(source.authors.first?.family ?? "")
        let skip: Set<String> = ["the", "a", "an", "on", "of", "in", "and", "for", "to", "o", "ob", "k", "po", "na", "ot", "dlya"]
        let word = source.title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { ascii(String($0)) }
            .first { $0.count >= 3 && !skip.contains($0) } ?? ""
        let key = (surname.isEmpty ? "anon" : surname) + (source.year.map(String.init) ?? "") + word
        return key.isEmpty ? "ref" : key
    }

    /// Латиница без диакритики, только буквы и цифры, в нижнем регистре.
    static func ascii(_ text: String) -> String {
        let latin = text.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? text
        return String(latin.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) }.map(Character.init))
    }

    /// Спецсимволы TeX в значении поля: `{}` и `\` — командами, `% & $ # _` — с обратной чертой,
    /// `~ ^` — `\textasciitilde{}`, `\textasciicircum{}`.
    public static func escapeBibTeX(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "\\": result += "\\textbackslash{}"
            case "{": result += "\\{"
            case "}": result += "\\}"
            case "%", "&", "$", "#", "_": result += "\\" + String(character)
            case "~": result += "\\textasciitilde{}"
            case "^": result += "\\textasciicircum{}"
            case "\n", "\r", "\t": result += " "
            default: result.append(character)
            }
        }
        return result
    }

    /// Запись BibTeX. DOI и адрес — без экранирования (в biblatex это verbatim-поля), только без скобок.
    public static func bibtex(_ source: CitationSource, key: String) -> String {
        var fields: [(String, String)] = []
        func add(_ name: String, _ value: String?, raw: Bool = false) {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
            fields.append((name, raw ? value.filter { $0 != "{" && $0 != "}" } : escapeBibTeX(value)))
        }
        func names(_ people: [PersonName]) -> String? {
            guard !people.isEmpty else { return nil }
            return people.map { name in
                // Организация — в двойных скобках, чтобы BibTeX не делил её на имя и фамилию.
                if name.literal == true { return "{\(escapeBibTeX(name.family))}" }
                return escapeBibTeX(name.family) + (name.given.map { ", " + escapeBibTeX($0) } ?? "")
            }.joined(separator: " and ")
        }
        let type = bibtexType(source)
        if let authors = names(source.authors) { fields.append(("author", authors)) }
        if let editors = names(source.editors) { fields.append(("editor", editors)) }
        add("title", source.title)
        switch type {
        case "article": add("journal", source.container)
        case "incollection", "inproceedings": add("booktitle", source.container)
        default: if source.kind != .preprint { add("howpublished", source.container) }
        }
        switch type {
        case "phdthesis": add("school", source.publisher)
        case "techreport": add("institution", source.publisher)
        default: add("publisher", source.publisher)
        }
        add("address", source.place)
        add("year", source.year.map(String.init))
        add("volume", source.volume)
        add("number", source.issue)
        add("pages", source.pages?.replacingOccurrences(of: "–", with: "--").replacingOccurrences(of: "—", with: "--")
            .replacingOccurrences(of: #"(?<=\d)-(?=\d)"#, with: "--", options: .regularExpression))
        add("isbn", source.isbn)
        add("issn", source.issn)
        add("doi", source.doi, raw: true)
        if let arxiv = source.arxiv {
            add("eprint", arxiv.string, raw: true)
            add("archiveprefix", "arXiv")
            add("primaryclass", arxiv.archive)
        }
        if source.doi == nil { add("url", (source.arxiv?.absURL ?? source.url)?.absoluteString, raw: true) }
        if source.isCyrillic { add("language", "russian") }
        let body = fields.map { "  \($0.0) = {\($0.1)}," }.joined(separator: "\n")
        return "@\(type){\(key),\n\(body)\n}"
    }
}

// MARK: - RIS

/// RIS для Zotero, Mendeley и EndNote: строки «TAG  - значение», запись кончается «ER  - ».
public enum RISWriter {
    static func type(_ kind: ScholarlyMetadata.Kind) -> String {
        switch kind {
        case .article: "JOUR"
        case .book: "BOOK"
        case .chapter: "CHAP"
        case .proceedings: "CPAPER"
        case .thesis: "THES"
        case .report: "RPRT"
        case .preprint: "UNPB"
        case .other: "GEN"
        }
    }

    /// Значение в одну строку: переводы строк и табуляции — пробелами.
    static func clean(_ value: String) -> String {
        value.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    public static func entry(_ source: CitationSource) -> String {
        var lines: [String] = []
        func add(_ tag: String, _ value: String?) {
            guard let value = value.map(clean), !value.isEmpty else { return }
            lines.append("\(tag)  - \(value)")
        }
        add("TY", type(source.kind))
        for author in source.authors { add("AU", author.literal == true ? author.family : author.family + (author.given.map { ", " + $0 } ?? "")) }
        for editor in source.editors { add("ED", editor.family + (editor.given.map { ", " + $0 } ?? "")) }
        add("TI", source.title)
        add(source.kind == .article ? "JO" : "T2", source.container)
        if source.kind == .article { add("T2", source.container) }
        add("PY", source.year.map(String.init))
        add("VL", source.volume)
        add("IS", source.issue)
        let pages = source.pages?.components(separatedBy: CharacterSet(charactersIn: "-–—")).map { $0.trimmingCharacters(in: .whitespaces) }
        add("SP", pages?.first)
        if let pages, pages.count > 1 { add("EP", pages.last) }
        add("PB", source.publisher)
        add("CY", source.place)
        add("SN", source.isbn ?? source.issn)
        add("DO", source.doi)
        add("UR", source.link?.absoluteString)
        if let arxiv = source.arxiv { add("M1", "arXiv:\(arxiv.string)") }
        add("LA", source.language)
        add("AB", source.abstract)
        lines.append("ER  - ")
        return lines.joined(separator: "\r\n")
    }

    public static func file(_ sources: [CitationSource]) -> String {
        sources.map(entry).joined(separator: "\r\n\r\n") + "\r\n"
    }
}

// MARK: - Экспорт полки

/// Библиография полки, коллекции или выбранных книг файлом `.bib` или `.ris` (ADR-118).
public enum BibliographyExport {
    public enum Format: String, CaseIterable, Identifiable, Sendable {
        case bibtex, ris

        public var id: String { rawValue }
        public var fileExtension: String { self == .bibtex ? "bib" : "ris" }
        public var title: String { self == .bibtex ? "BibTeX (.bib)" : "RIS (.ris)" }
    }

    /// Аудиокниги и комиксы — тоже работы, но у них нет того, на что ссылаются; их не берём.
    public static func eligible(_ record: BookRecord) -> Bool {
        !record.format.isAudio && !record.isComic
    }

    public static func text(_ records: [BookRecord], format: Format) -> String {
        let sources = records.filter(eligible).map(CitationSource.init(record:))
        switch format {
        case .ris:
            return RISWriter.file(sources)
        case .bibtex:
            var used: Set<String> = []
            let entries = sources.map { source -> String in
                let base = CitationFormatter.bibtexKey(source)
                var key = base
                var suffix = UInt8(ascii: "a")
                while used.contains(key), suffix <= UInt8(ascii: "z") {
                    key = base + String(UnicodeScalar(suffix))
                    suffix += 1
                }
                used.insert(key)
                return CitationFormatter.bibtex(source, key: key)
            }
            return entries.joined(separator: "\n\n") + "\n"
        }
    }

    /// Файл во временной папке — для «Поделиться» и сохранения.
    public static func file(_ records: [BookRecord], format: Format, name: String) throws -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Bibliography-\(UUID().uuidString.prefix(8))",
                                                                                      isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent((safe.isEmpty ? "MBook" : safe) + "." + format.fileExtension)
        try Data(text(records, format: format).utf8).write(to: url, options: .atomic)
        return url
    }
}
