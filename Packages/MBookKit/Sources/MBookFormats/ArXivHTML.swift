import Foundation
import MBookDomain
import MBookFormatEPUB
import MBookXML

/// HTML-версия статьи arXiv (ADR-123): arXiv переводит исходники TeX в HTML через LaTeXML,
/// формулы — MathML с исходным TeX в аннотации. Здесь эта страница становится EPUB:
/// разделы — главы, формулы — MathML (своя вёрстка, ADR-073), сноски — сносками EPUB 3,
/// рисунки — внутрь книги, список литературы — отдельной главой с «[12]» в начале записей
/// (так его находит `BibliographyParser`, и маркеры в тексте нажимаются, ADR-118).
/// Без сети: страница и картинки приходят готовыми.
public enum ArXivHTML {
    /// Страница HTML-версии: `arxiv.org/html/2401.01234v2`. Без версии — последняя.
    public static func url(_ id: ArXivID) -> URL { URL(string: "https://arxiv.org/html/\(id.string)")! }

    /// Больше картинок статье ни к чему: у обзоров их бывает за сотню.
    public static let maxImages = 60

    /// Статья, вынутая со страницы. Содержимое глав — разобранная разметка: в XHTML она
    /// превращается, когда известны пути скачанных картинок.
    public struct Paper: Sendable {
        public struct Chapter: Sendable {
            public var title: String
            public var content: [MarkupContent]
        }

        public var title: String
        public var authors: [String]
        public var abstract: String?
        public var language: String
        /// Разделы верхнего уровня, приложения и список литературы — по порядку. Текст до
        /// первого раздела — в `front`.
        public var front: [MarkupContent]
        public var chapters: [Chapter]
        /// Картинки статьи — абсолютные адреса, по порядку, без повторов.
        public var images: [URL]
        /// Формул в тексте.
        public var formulas: Int
        /// Куски, которые LaTeXML не перевёл (`ltx_ERROR`): неизвестные макросы.
        public var errors: Int
        public var hasBibliography: Bool
        /// Длина текста без разметки — отличить статью от страницы-заглушки.
        public var textLength: Int

        /// Годится ли страница вместо PDF: есть текст, и перевод не развалился. Иначе — PDF.
        public var isUsable: Bool {
            guard textLength >= ArXivHTML.minimumText, !chapters.isEmpty || !front.isEmpty else { return false }
            return errors <= max(ArXivHTML.toleratedErrors, formulas / 10)
        }
    }

    static let minimumText = 1500
    static let toleratedErrors = 25

    /// Сведения для EPUB: из arXiv API они точнее, чем со страницы.
    public struct Metadata: Sendable {
        public var id: ArXivID
        public var title: String?
        public var authors: [String]
        public var date: String?
        public var abstract: String?
        public var subjects: [String]

        public init(id: ArXivID, title: String? = nil, authors: [String] = [], date: String? = nil, abstract: String? = nil, subjects: [String] = []) {
            self.id = id
            self.title = title
            self.authors = authors
            self.date = date
            self.abstract = abstract
            self.subjects = subjects
        }
    }

    // MARK: - Разбор

    /// Страница LaTeXML → статья. Не статья (ошибка, «HTML недоступен», чужая страница) — nil.
    public static func parse(html: String, url: URL) -> Paper? {
        let root = WebPage.parse(html)
        guard let article = root.firstDescendant(where: { $0.name == "article" && $0.hasClass("ltx_document") }) else { return nil }
        let language = root.firstDescendant(named: "html")?["lang"].map { String($0.prefix(2)).lowercased() } ?? "en"
        var paper = Paper(
            title: "", authors: [], abstract: nil, language: language.isEmpty ? "en" : language, front: [], chapters: [], images: [],
            formulas: 0, errors: 0, hasBibliography: false, textLength: 0
        )
        var current: Int?
        for content in article.children {
            guard case .element(let element) = content else {
                if case .text(let text) = content, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { paper.front.append(content) }
                continue
            }
            if element.hasClass("ltx_title_document") {
                paper.title = cleanTitle(element)
                continue
            }
            if element.hasClass("ltx_authors") {
                paper.authors = authors(in: element)
                continue
            }
            if element.hasClass("ltx_abstract") {
                let paragraphs = element.descendants(where: { $0.hasClass("ltx_p") || $0.name == "p" }).map(\.collapsedText).filter { !$0.isEmpty }
                paper.abstract = paragraphs.isEmpty ? nil : paragraphs.joined(separator: "\n")
                continue
            }
            if isChrome(element) { continue }
            if isChapter(element) {
                let heading = element.elements.first { $0.hasClass("ltx_title") }
                let title = heading.map(cleanTitle) ?? ""
                if element.hasClass("ltx_bibliography") { paper.hasBibliography = true }
                paper.chapters.append(.init(title: title, content: element.children))
                current = paper.chapters.count - 1
                continue
            }
            // Благодарности и прочее между разделами — к предыдущему разделу.
            if let current { paper.chapters[current].content.append(content) } else { paper.front.append(content) }
        }
        var seen: Set<URL> = []
        for image in article.descendants(named: "img") {
            guard let source = imageURL(image, base: url), seen.insert(source).inserted else { continue }
            paper.images.append(source)
        }
        paper.formulas = article.descendants(named: "math").count
        paper.errors = article.descendants(where: { $0.hasClass("ltx_error") }).count
        paper.textLength = article.collapsedText.count
        return paper
    }

    /// Разделы верхнего уровня: `section.ltx_section`, приложения, главы (книги), список
    /// литературы, указатель.
    static func isChapter(_ element: MarkupElement) -> Bool {
        guard element.name == "section" || element.name == "div" else { return false }
        return ["ltx_section", "ltx_appendix", "ltx_chapter", "ltx_part", "ltx_bibliography", "ltx_index", "ltx_glossary"]
            .contains { element.hasClass($0) }
    }

    /// Обвязка страницы, не текст: оглавление, даты, навигация, кнопки.
    static func isChrome(_ element: MarkupElement) -> Bool {
        if ["nav", "header", "footer", "button", "form", "input", "script", "style"].contains(element.name) { return true }
        return ["ltx_toc", "ltx_dates", "ltx_page_navbar", "ltx_page_logo", "ltx_pagination", "ltx_listing_data"].contains { element.hasClass($0) }
    }

    /// Заголовок без лишних пробелов; номер раздела («2 ») остаётся.
    static func cleanTitle(_ element: MarkupElement) -> String {
        var copy = element
        copy.children = copy.children.filter {
            if case .element(let child) = $0 { return !child.hasClass("ltx_note") && !child.hasClass("ltx_error") }
            return true
        }
        return copy.collapsedText
    }

    /// Авторы: `ltx_personname` до первого переноса — дальше в том же блоке обычно
    /// организация и адрес.
    static func authors(in element: MarkupElement) -> [String] {
        element.descendants(where: { $0.hasClass("ltx_personname") }).compactMap { person in
            var parts: [String] = []
            for content in person.children {
                switch content {
                case .text(let text): parts.append(text)
                case .element(let child):
                    if child.name == "br" { return finish(parts) }
                    if child.name == "sup" || child.hasClass("ltx_note") || child.hasClass("ltx_contact") { continue }
                    parts.append(child.text)
                }
            }
            return finish(parts)
        }
    }

    private static func finish(_ parts: [String]) -> String? {
        let name = parts.joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;∗*†‡"))
        return name.isEmpty ? nil : name
    }

    static func imageURL(_ element: MarkupElement, base: URL) -> URL? {
        guard let source = element["src"], !source.isEmpty, !source.hasPrefix("data:") else { return nil }
        return URL(string: source, relativeTo: base)?.absoluteURL
    }

    // MARK: - EPUB

    /// EPUB статьи. `images` — скачанные картинки по адресам со страницы; не скачалась —
    /// в книге остаётся подпись.
    public static func epub(_ paper: Paper, metadata: Metadata, images: [URL: Data]) -> Data {
        let title = metadata.title.flatMap { $0.isEmpty ? nil : $0 } ?? (paper.title.isEmpty ? "arXiv:\(metadata.id.string)" : paper.title)
        // Идентификатор — DOI препринта: по нему импорт узнаёт номер arXiv (ADR-118).
        var writer = EPUBWriter(identifier: "doi:\(metadata.id.doi)", title: title)
        writer.authors = metadata.authors.isEmpty ? paper.authors : metadata.authors
        writer.language = paper.language
        writer.date = metadata.date
        writer.publisher = "arXiv"
        writer.source = metadata.id.absURL
        writer.description = metadata.abstract ?? paper.abstract
        writer.stylesheet = EPUBWriter.defaultStylesheet + stylesheet
        var local: [URL: String] = [:]
        for url in paper.images.prefix(maxImages) {
            guard let data = images[url], let type = ArticleBook.imageType(data) else { continue }
            let path = "images/\(writer.resources.count + 1).\(type.fileExtension)"
            writer.resources.append(.init(path: path, data: data, mediaType: type.mediaType))
            local[url] = "../" + path
        }
        let base = ArXivHTML.url(metadata.id)
        var front = Writer(images: local, base: base)
        var body = "<h1>\(EPUBWriter.escape(title))</h1>\n"
        if !writer.authors.isEmpty { body += "<p class=\"byline\">\(EPUBWriter.escape(writer.authors.joined(separator: ", ")))</p>\n" }
        let source = EPUBWriter.escape(metadata.id.absURL.absoluteString)
        body += "<p class=\"source\"><a href=\"\(source)\">arXiv:\(EPUBWriter.escape(metadata.id.string))</a></p>\n"
        if let abstract = paper.abstract ?? metadata.abstract {
            body += "<h2>Abstract</h2>\n"
            for line in abstract.split(separator: "\n") { body += "<p>\(EPUBWriter.escape(String(line)))</p>\n" }
        }
        body += front.render(paper.front)
        writer.chapters.append(.init(title: title, body: body))
        for chapter in paper.chapters {
            var chapterWriter = Writer(images: local, base: base)
            let xhtml = chapterWriter.render(chapter.content)
            guard !xhtml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            writer.chapters.append(.init(title: chapter.title.isEmpty ? title : chapter.title, body: xhtml))
        }
        return writer.data()
    }

    static let stylesheet = """
    p.equation { text-align: center; text-indent: 0; }
    p.bibitem { text-indent: 0; margin-left: 1.5em; }
    p.theorem-title { text-indent: 0; font-weight: bold; }
    aside p { text-indent: 0; }
    """

    // MARK: - LaTeXML → XHTML

    /// Перевод разметки LaTeXML в простой XHTML для читалки. Сноски главы собираются по
    /// ходу и ставятся в её конец `aside epub:type="footnote"` — читалка показывает их
    /// поповером.
    struct Writer {
        let images: [URL: String]
        let base: URL
        var notes: [String] = []
        var output = ""

        init(images: [URL: String], base: URL) {
            self.images = images
            self.base = base
        }

        mutating func render(_ contents: [MarkupContent]) -> String {
            output = ""
            notes = []
            for content in contents { write(content) }
            for (index, note) in notes.enumerated() {
                output += "\n<aside epub:type=\"footnote\" id=\"fn\(index + 1)\"><p>\(index + 1). \(note)</p></aside>"
            }
            return output
        }

        mutating func write(_ content: MarkupContent) {
            switch content {
            case .text(let text): output += EPUBWriter.escape(text)
            case .element(let element): write(element)
            }
        }

        mutating func children(_ element: MarkupElement) {
            for child in element.children { write(child) }
        }

        mutating func wrap(_ tag: String, _ element: MarkupElement, attributes: String = "") {
            output += "<\(tag)\(attributes)>"
            children(element)
            output += "</\(tag)>"
        }

        /// Жирный или курсивный кусок, внутри которого LaTeXML выключает начертание
        /// (`ltx_font_medium`, `ltx_font_upright`): подпись «\textbf{Заголовок}. Текст» он
        /// пишет жирным целиком, а хвост — вложенным «средним». Тег — только вокруг
        /// остального.
        mutating func styled(_ tag: String, _ element: MarkupElement, except off: String) {
            var open = false
            for child in element.children {
                if case .element(let inner) = child, inner.hasClass(off) {
                    if open { output += "</\(tag)>"; open = false }
                    children(inner)
                } else {
                    if !open { output += "<\(tag)>"; open = true }
                    write(child)
                }
            }
            if open { output += "</\(tag)>" }
        }

        mutating func write(_ element: MarkupElement) {
            if ArXivHTML.isChrome(element) || element.hasClass("ltx_error") { return }
            if element.name == "math" {
                output += MathWriter.math(element)
                return
            }
            if element.hasClass("ltx_note"), element.hasClass("ltx_role_footnote") || element.hasClass("ltx_role_endnote") {
                footnote(element)
                return
            }
            if element.hasClass("ltx_note_mark") || element.hasClass("ltx_tag_note") { return }
            if element.name == "table", element.hasClass("ltx_equation") || element.hasClass("ltx_equationgroup") || element.hasClass("ltx_eqn_table") {
                equation(element)
                return
            }
            if element.hasClass("ltx_listing") {
                listing(element)
                return
            }
            if element.hasClass("ltx_bibitem") {
                bibitem(element)
                return
            }
            if element.hasClass("ltx_biblist") {
                children(element)
                return
            }
            switch element.name {
            case "h1", "h2", "h3", "h4", "h5":
                wrap(element.name, element)
            case "h6":
                // Заголовки теорем, доказательств, абзацев (`\paragraph`) — строкой жирным.
                wrap("p", element, attributes: " class=\"theorem-title\"")
            case "p":
                wrap("p", element)
            case "br":
                output += "<br/>"
            case "img":
                guard let source = ArXivHTML.imageURL(element, base: base), let local = images[source] else { return }
                output += "<img src=\"\(EPUBWriter.escape(local))\" alt=\"\(EPUBWriter.escape(element["alt"] ?? ""))\"/>"
            case "a":
                let href = element["href"] ?? ""
                // Ссылки внутри статьи («Рис. 2», «[12]», «§3») — текстом: маркеры литературы
                // распознаёт и делает нажимаемыми сама читалка.
                if let url = URL(string: href), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    wrap("a", element, attributes: " href=\"\(EPUBWriter.escape(url.absoluteString))\"")
                } else {
                    children(element)
                }
            case "figure":
                wrap("figure", element)
            case "figcaption":
                wrap("figcaption", element)
            case "table":
                if element.hasClass("ltx_tabular") || element.descendants(named: "td").count > 0 {
                    wrap("table", element)
                } else {
                    children(element)
                }
            case "thead", "tbody", "tfoot", "tr":
                wrap(element.name, element)
            case "td", "th":
                var attributes = ""
                for key in ["colspan", "rowspan"] { if let value = element[key], Int(value) != nil { attributes += " \(key)=\"\(value)\"" } }
                wrap(element.name, element, attributes: attributes)
            case "ul":
                wrap("ul", element)
            case "ol":
                wrap("ol", element)
            case "li":
                output += "<li>"
                for child in element.children {
                    // Маркер пункта LaTeXML («•», «1.») — у списка читалки свой.
                    if case .element(let tag) = child, tag.hasClass("ltx_tag_item") { continue }
                    write(child)
                }
                output += "</li>"
            case "dl", "dt", "dd", "blockquote", "pre", "sub", "sup", "em", "strong", "b", "i", "code", "small", "u", "s":
                wrap(element.name, element)
            case "cite":
                // `cite` в читалке — курсив; ссылка на литературу должна остаться «[12]».
                children(element)
            case "div", "section", "article":
                if element.hasClass("ltx_theorem") || element.hasClass("ltx_proof") || element.hasClass("ltx_quote") {
                    wrap(element.hasClass("ltx_quote") ? "blockquote" : "div", element)
                } else if element.hasClass("ltx_para") || element.hasClass("ltx_flex_figure") || element.hasClass("ltx_flex_cell")
                            || element.name == "section" {
                    children(element)
                } else {
                    wrap("div", element)
                }
            case "span":
                if element.hasClass("ltx_font_bold") { styled("b", element, except: "ltx_font_medium") }
                else if element.hasClass("ltx_font_italic") || element.hasClass("ltx_font_slanted") { styled("i", element, except: "ltx_font_upright") }
                else if element.hasClass("ltx_font_typewriter") { wrap("code", element) }
                else if element.hasClass("ltx_td") { children(element); output += " " }
                else if element.hasClass("ltx_tr") || element.hasClass("ltx_p") && element.hasClass("ltx_align_center") { children(element); output += " " }
                else { children(element) }
            default:
                children(element)
            }
        }

        /// Сноска: в тексте — номер-ссылка, текст — в конец главы.
        mutating func footnote(_ element: MarkupElement) {
            let content = element.firstDescendant { $0.hasClass("ltx_note_content") } ?? element
            var inner = Writer(images: images, base: base)
            for child in content.children { inner.write(child) }
            let text = inner.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            notes.append(text)
            let number = notes.count
            output += "<a epub:type=\"noteref\" href=\"#fn\(number)\"><sup>\(number)</sup></a>"
        }

        /// Выключная формула: строка таблицы LaTeXML — абзац. Одна формула с номером —
        /// номер внутрь формулы справа (иначе выключная формула и «(1)» разъедутся по
        /// разным абзацам); несколько ячеек (`align`) — формулы в строку по центру.
        mutating func equation(_ table: MarkupElement) {
            for row in table.descendants(named: "tr") {
                let tag = row.firstDescendant { $0.hasClass("ltx_tag_equation") }?.collapsedText
                let cells = row.children(named: "td").filter { !$0.hasClass("ltx_eqn_eqno") && !$0.hasClass("ltx_eqn_center_padleft") && !$0.hasClass("ltx_eqn_center_padright") }
                let maths = cells.flatMap { $0.descendants(named: "math") }
                let text = cells.map { cell -> String in
                    var copy = cell
                    copy.children = copy.children.filter { if case .element(let child) = $0 { child.name != "math" } else { true } }
                    return copy.collapsedText
                }.joined()
                guard !maths.isEmpty || !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                if maths.count == 1, text.trimmingCharacters(in: .whitespaces).isEmpty, maths[0]["display"]?.lowercased() == "block" {
                    output += "<p class=\"equation\">" + MathWriter.math(maths[0], tag: tag) + "</p>\n"
                    continue
                }
                output += "<p class=\"equation\">"
                for cell in cells { children(cell) }
                if let tag, !tag.isEmpty { output += "\u{2003}" + EPUBWriter.escape(tag) }
                output += "</p>\n"
            }
        }

        /// Листинг кода — строки как есть, с отступами.
        mutating func listing(_ element: MarkupElement) {
            let lines = element.descendants(where: { $0.hasClass("ltx_listingline") }).map(\.text)
            let text = lines.isEmpty ? element.text : lines.joined(separator: "\n")
            output += "<pre>\(EPUBWriter.escape(text.replacingOccurrences(of: "\u{00A0}", with: " ")))</pre>\n"
        }

        /// Запись списка литературы: «[12] Авторы. Название. Журнал, год.» одним абзацем.
        /// Номерная метка — в начало (по ней `BibliographyParser` режет записи); метка
        /// «автор — год» не нужна: запись и так начинается с авторов.
        mutating func bibitem(_ element: MarkupElement) {
            output += "<p class=\"bibitem\">"
            if let tag = element.firstDescendant(where: { $0.hasClass("ltx_tag_bibitem") })?.collapsedText,
               let number = tag.trimmingCharacters(in: CharacterSet(charactersIn: "[]() ")).nilIfEmpty, Int(number) != nil {
                output += "[\(number)] "
            }
            var first = true
            for block in element.elements where block.hasClass("ltx_bibblock") {
                if !first { output += " " }
                children(block)
                first = false
            }
            output += "</p>\n"
        }
    }

    /// MathML как есть, без служебных атрибутов LaTeXML (`id`, `class`, `xref`, `intent`).
    enum MathWriter {
        static let namespace = "http://www.w3.org/1998/Math/MathML"
        static let skipped: Set<String> = ["id", "class", "xref", "intent", "arg", "style", "href", "xmlns"]

        static func math(_ element: MarkupElement, tag: String? = nil) -> String {
            var output = "<math xmlns=\"\(namespace)\""
            for (key, value) in element.attributes.sorted(by: { $0.key < $1.key }) where key == "display" || key == "alttext" {
                output += " \(key)=\"\(EPUBWriter.escape(value))\""
            }
            output += ">"
            if let tag, !tag.isEmpty {
                output += "<mrow>"
                for child in element.children { write(child, into: &output) }
                output += "<mspace width=\"2em\"/><mtext>\(EPUBWriter.escape(tag))</mtext></mrow>"
            } else {
                for child in element.children { write(child, into: &output) }
            }
            return output + "</math>"
        }

        static func write(_ content: MarkupContent, into output: inout String) {
            switch content {
            case .text(let text):
                output += EPUBWriter.escape(text)
            case .element(let element):
                output += "<\(element.name)"
                for (key, value) in element.attributes.sorted(by: { $0.key < $1.key }) where !skipped.contains(key) && !key.contains(":") {
                    output += " \(key)=\"\(EPUBWriter.escape(value))\""
                }
                if element.children.isEmpty {
                    output += "/>"
                    return
                }
                output += ">"
                for child in element.children { write(child, into: &output) }
                output += "</\(element.name)>"
            }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
