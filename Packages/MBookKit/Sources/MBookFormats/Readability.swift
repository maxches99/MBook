import Foundation
import MBookFormatEPUB
import MBookXML

/// Статья, вынутая из веб-страницы: текст без меню, комментариев и рекламы.
public struct WebArticle: Sendable {
    public var url: URL
    public var title: String
    public var author: String?
    /// Дата публикации как на странице: `2026-09-27` или ISO 8601.
    public var published: String?
    public var siteName: String?
    public var language: String?
    public var excerpt: String?
    /// Очищенное содержимое: только разрешённые теги, у картинок — абсолютные адреса.
    public var content: MarkupElement
    /// Картинки статьи по порядку, без повторов.
    public var images: [URL]

    public var textLength: Int { content.collapsedText.count }

    /// День публикации для подписи: `2026-09-27`.
    public var day: String? {
        guard let published, published.count >= 10,
              published.prefix(10).range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return published }
        return String(published.prefix(10))
    }

    /// XHTML содержимого. `images` — где лежат скачанные картинки внутри книги;
    /// картинки, которых там нет, выпадают (подпись к ним остаётся).
    public func xhtml(images: [URL: String]) -> String {
        var output = ""
        for child in content.children { Readability.serialize(child, images: images, into: &output) }
        return output
    }
}

/// Своя «читалка» веб-страниц по мотивам Readability: абзацы набирают очки
/// своим предкам (длина, запятые), ссылки их отнимают, классы вроде `comment`,
/// `sidebar`, `share` — тоже. Побеждает блок с самым плотным текстом, к нему
/// добавляются соседние абзацы. Меню, шапки, подвалы, формы и комментарии
/// вырезаются до подсчёта.
public enum Readability {
    /// Меньше — это не статья, а страница-указатель или ошибка.
    static let minimumLength = 200

    // MARK: - Кодировка

    /// Текст страницы: кодировка из `<meta charset>`, иначе UTF-8 или догадка.
    public static func decode(_ data: Data) -> String {
        HTMLDocument.decode(data)
    }

    // MARK: - Разбор

    public static func extract(html: String, url: URL) -> WebArticle? {
        let root = WebPage.parse(html)
        let head = root.firstDescendant(named: "head") ?? root
        let meta = metadata(root)
        let base = root.firstDescendant(named: "base")?["href"].flatMap { URL(string: $0, relativeTo: url)?.absoluteURL } ?? url
        let body = root.firstDescendant(named: "body") ?? root

        let cleaned = clean(body) ?? MarkupElement(name: "body")
        guard var content = mainContent(cleaned) else { return nil }
        // Сам блок статьи не выбрасываем, только то, что внутри.
        content = MarkupElement(name: "div", children: content.children.compactMap { child in
            switch child {
            case .text: child
            case .element(let inner): finalize(inner, base: base).map(MarkupContent.element)
            }
        })

        let title = title(root: root, head: head, meta: meta, content: content)
        // Заголовок статьи уже будет над текстом — второй раз не нужен.
        content = dropLeadingTitle(content, title: title)
        var images: [URL] = []
        for image in content.descendants(named: "img") {
            if let source = image["src"].flatMap(URL.init(string:)), !images.contains(source) { images.append(source) }
        }
        let article = WebArticle(
            url: url,
            title: title,
            author: author(root: root, meta: meta),
            published: meta["article:published_time"] ?? meta["datepublished"] ?? meta["og:published_time"]
                ?? root.firstDescendant { $0.name == "time" && $0["datetime"] != nil }?["datetime"]
                ?? meta["date"] ?? meta["dc.date"] ?? meta["pubdate"],
            siteName: meta["og:site_name"] ?? url.host()?.replacingOccurrences(of: #"^www\."#, with: "", options: .regularExpression),
            language: (root.firstDescendant(named: "html")?["lang"] ?? meta["og:locale"])
                .map { String($0.prefix(while: { $0 != "-" && $0 != "_" })).lowercased() }.flatMap { $0.isEmpty ? nil : $0 },
            excerpt: meta["og:description"] ?? meta["description"],
            content: content,
            images: images
        )
        return article.textLength >= minimumLength || !images.isEmpty && article.textLength >= 40 ? article : nil
    }

    /// `<meta property|name|itemprop="…" content="…">` → ключ в нижнем регистре.
    static func metadata(_ root: MarkupElement) -> [String: String] {
        var result: [String: String] = [:]
        for element in root.descendants(named: "meta") {
            guard let content = element["content"]?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty else { continue }
            for key in [element["property"], element["name"], element["itemprop"]].compactMap({ $0?.lowercased() }) where result[key] == nil {
                result[key] = content
            }
        }
        return result
    }

    static func title(root: MarkupElement, head: MarkupElement, meta: [String: String], content: MarkupElement) -> String {
        let headings = root.descendants(named: "h1").map(\.collapsedText).filter { !$0.isEmpty }
        if let og = meta["og:title"] ?? meta["twitter:title"], !og.isEmpty {
            // «Хлеб — Википедия»: если заголовок на странице — начало og:title,
            // хвост — название сайта.
            if let heading = headings.first(where: { og.count > $0.count + 2 && og.hasPrefix($0) }),
               og.dropFirst(heading.count).trimmingCharacters(in: .whitespaces).first.map({ "|—–-:·»".contains($0) }) == true {
                return heading
            }
            return og
        }
        if headings.count == 1 { return headings[0] }
        let page = head.firstDescendant(named: "title")?.collapsedText ?? ""
        // «Статья | Сайт», «Статья — Сайт»: название сайта отрезаем, если остаётся
        // хотя бы три слова.
        for separator in [" | ", " — ", " – ", " - ", " :: ", " » "] {
            if let range = page.range(of: separator) {
                let first = String(page[..<range.lowerBound])
                if first.split(separator: " ").count >= 3 { return first }
            }
        }
        if !page.isEmpty { return page }
        return headings.first ?? content.firstDescendant { ["h2", "h3"].contains($0.name) }?.collapsedText ?? ""
    }

    static func author(root: MarkupElement, meta: [String: String]) -> String? {
        let candidates = [meta["author"], meta["article:author"], meta["parsely-author"], meta["sailthru.author"], meta["dc.creator"]]
        if let name = candidates.compactMap({ $0 }).first(where: { !$0.hasPrefix("http") }) { return cleanAuthor(name) }
        let element = root.firstDescendant { $0["rel"] == "author" }
            ?? root.firstDescendant { $0["itemprop"] == "author" }
            ?? root.firstDescendant { element in element.classes.contains { $0 == "author" || $0 == "byline" || $0.hasSuffix("-author") || $0.hasSuffix("__author") } }
        // В блоке автора бывает и дата: имя — это ссылка на профиль, если она есть.
        let link = element?.firstDescendant { $0.name == "a" && !$0.collapsedText.isEmpty }?.collapsedText
        guard let text = link ?? element?.collapsedText, !text.isEmpty, text.count < 100 else { return nil }
        return cleanAuthor(text)
    }

    static func cleanAuthor(_ text: String) -> String? {
        let cleaned = text.replacingOccurrences(of: #"^(by|автор|author|текст)\s*:?\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    // MARK: - Уборка

    /// Не текст статьи — по тегу.
    static let junkTags: Set<String> = [
        "nav", "header", "footer", "aside", "form", "button", "input", "select", "textarea", "label", "menu",
        "dialog", "canvas", "video", "audio", "embed", "link", "meta", "head", "title", "base", "fieldset",
    ]
    static let junkRoles: Set<String> = [
        "navigation", "banner", "contentinfo", "complementary", "search", "dialog", "menu", "menubar", "alert",
    ]
    /// Служебное: комментарии, «поделиться», реклама, колонки, меню.
    static let negative = try! NSRegularExpression(pattern:
        #"comment|disqus|share|sharing|social|related|recommend|sidebar|sponsor|advert|cookie|gdpr|newsletter|subscribe|promo|outbrain|taboola|popup|modal|breadcrumb|pagination|pager|widget|banner|(^|[\s_-])ads?([\s_-]|$)|(^|[\s_-])ad-|signup|login|header|footer|masthead|menu|nav|toolbar|meta|extra|tags|author-bio|byline|tools|rss|shoutbox|combx|popular|remark|replies"#,
        options: .caseInsensitive)
    static let positive = try! NSRegularExpression(pattern:
        #"article|body|content|entry|main|page|post|text|blog|story|hentry"#, options: .caseInsensitive)

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func signature(_ element: MarkupElement) -> String {
        [element["class"], element["id"]].compactMap { $0 }.joined(separator: " ")
    }

    /// Вес класса и id: +25 за «статью», −25 за «комментарии» и прочее служебное.
    static func classWeight(_ element: MarkupElement) -> Double {
        let text = signature(element)
        guard !text.isEmpty else { return 0 }
        var weight = 0.0
        if matches(negative, text) { weight -= 25 }
        if matches(positive, text) { weight += 25 }
        return weight
    }

    static func isHidden(_ element: MarkupElement) -> Bool {
        if element["hidden"] != nil || element["aria-hidden"] == "true" { return true }
        let style = (element["style"] ?? "").lowercased().replacingOccurrences(of: " ", with: "")
        return style.contains("display:none") || style.contains("visibility:hidden")
    }

    /// Выкинуть служебное; nil — элемент целиком не нужен. Класс «служебный»
    /// прощается, если он же говорит «статья» (`comment` — нет, `main_has-sidebar`
    /// — да) или внутри — главный заголовок: это обёртка всей страницы.
    static func clean(_ element: MarkupElement) -> MarkupElement? {
        let keep: Set<String> = ["body", "html", "article", "main", "#document"]
        if !keep.contains(element.name) {
            if junkTags.contains(element.name) || isHidden(element) { return nil }
            if let role = element["role"]?.lowercased(), junkRoles.contains(role) { return nil }
            let text = signature(element)
            if !text.isEmpty, matches(negative, text), !matches(positive, text),
               element.firstDescendant(where: { $0.name == "h1" || $0.name == "main" }) == nil {
                return nil
            }
        }
        var result = element
        result.children = element.children.compactMap { child in
            switch child {
            case .text: child
            case .element(let inner): clean(inner).map(MarkupContent.element)
            }
        }
        if ["div", "section", "article", "main", "td", "body"].contains(result.name) { result.children = paragraphs(result.children) }
        return result
    }

    /// Текст вперемешку с блоками (`<div>текст<br><br>текст<figure/>…</div>`) —
    /// в абзацы: строчные куски между блоками становятся `<p>`, двойной `<br>` —
    /// граница абзаца. Иначе такой текст не набирал бы очков.
    static func paragraphs(_ children: [MarkupContent]) -> [MarkupContent] {
        let hasBlocks = children.contains { if case .element(let e) = $0 { blockTags.contains(e.name) } else { false } }
        let hasText = children.contains { if case .text(let t) = $0 { !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } else { false } }
        let breaks = children.filter { if case .element(let e) = $0 { e.name == "br" } else { false } }.count
        guard hasText, hasBlocks || breaks >= 2 else { return children }
        var result: [MarkupContent] = []
        var run: [MarkupContent] = []
        var pendingBreaks = 0
        func flush() {
            let paragraph = MarkupElement(name: "p", children: run)
            if !paragraph.collapsedText.isEmpty || !paragraph.descendants(named: "img").isEmpty {
                result.append(.element(paragraph))
            } else {
                result += run
            }
            run = []
        }
        for child in children {
            switch child {
            case .element(let element) where blockTags.contains(element.name):
                flush()
                pendingBreaks = 0
                result.append(child)
            case .element(let element) where element.name == "br":
                pendingBreaks += 1
                if pendingBreaks >= 2 { flush() } else { run.append(child) }
            case .text(let text) where text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                run.append(child)
            default:
                if pendingBreaks >= 2 { flush() }
                // Одиночный <br> перед двойным — не нужен в конце абзаца.
                pendingBreaks = 0
                run.append(child)
            }
        }
        flush()
        return result
    }

    // MARK: - Очки

    static let blockTags: Set<String> = [
        "p", "div", "section", "article", "main", "blockquote", "pre", "ul", "ol", "dl", "table", "figure",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "footer", "aside", "form", "hr",
    ]

    typealias Path = [Int]

    static func node(at path: Path, in root: MarkupElement) -> MarkupElement {
        path.reduce(root) { $0.elements[$1] }
    }

    static func linkDensity(_ element: MarkupElement) -> Double {
        let total = element.collapsedText.count
        guard total > 0 else { return 0 }
        let links = element.descendants(named: "a").reduce(0) { $0 + $1.collapsedText.count }
        return min(1, Double(links) / Double(total))
    }

    static func initialScore(_ element: MarkupElement) -> Double {
        var score: Double
        switch element.name {
        case "article": score = 10
        case "div", "main", "section": score = 5
        case "pre", "td", "blockquote": score = 3
        case "address", "ol", "ul", "dl", "dd", "dt", "li", "form": score = -3
        case "h1", "h2", "h3", "h4", "h5", "h6", "th": score = -5
        default: score = 0
        }
        return score + classWeight(element)
    }

    /// Блок с текстом статьи: лучший по очкам, с соседними абзацами.
    static func mainContent(_ body: MarkupElement) -> MarkupElement? {
        var scores: [Path: Double] = [:]
        var candidates: [Path] = []

        func visit(_ element: MarkupElement, path: Path) {
            for (index, child) in element.elements.enumerated() {
                let childPath = path + [index]
                if isParagraph(child) {
                    let text = child.collapsedText
                    if text.count >= 25 {
                        let commas = text.filter { $0 == "," || $0 == "，" || $0 == "、" }.count
                        let points = 1 + Double(commas) + min(Double(text.count / 100), 3)
                        // Родитель — всё, дед — половину, прадед — треть и дальше меньше.
                        for level in 1...3 where childPath.count >= level {
                            let ancestor = Path(childPath.dropLast(level))
                            if scores[ancestor] == nil {
                                scores[ancestor] = initialScore(node(at: ancestor, in: body))
                                candidates.append(ancestor)
                            }
                            let divider = level == 1 ? 1 : level == 2 ? 2 : Double(level * 3)
                            scores[ancestor, default: 0] += points / divider
                        }
                    }
                }
                visit(child, path: childPath)
            }
        }
        visit(body, path: [])
        guard !candidates.isEmpty else {
            return body.collapsedText.count >= minimumLength ? body : nil
        }
        // Ссылки съедают очки: список «читайте также» — это почти одни ссылки.
        for path in candidates { scores[path]! *= 1 - linkDensity(node(at: path, in: body)) }
        let ranked = candidates.sorted { scores[$0]! > scores[$1]! }
        var top = ranked[0]
        let topScore = scores[top]!

        // Несколько сильных кандидатов с общим предком — статья разбита на
        // блоки (текст, картинка, текст): берём их общий блок.
        let strong = ranked.dropFirst().prefix(4).filter { scores[$0]! / max(topScore, 0.001) >= 0.75 }
        if strong.count >= 2 {
            var ancestor = Path(top.dropLast())
            while !ancestor.isEmpty {
                let covered = strong.filter { $0.starts(with: ancestor) }.count
                if covered >= 2 { top = ancestor; break }
                ancestor.removeLast()
            }
        }
        // Родитель набрал больше — значит, текст шире выбранного блока.
        var last = scores[top] ?? topScore
        var parent = Path(top.dropLast())
        while !parent.isEmpty, let parentScore = scores[parent], parentScore >= last / 3 {
            if parentScore > last { top = parent; break }
            last = parentScore
            parent.removeLast()
        }
        // Единственный ребёнок своего родителя — поднимаемся: у обёрток нет смысла.
        while top.count > 1, node(at: Path(top.dropLast()), in: body).elements.count == 1 { top.removeLast() }

        let chosen = node(at: top, in: body)
        guard !top.isEmpty else { return chosen }
        // Соседи: сильные по очкам и содержательные абзацы рядом.
        let parentElement = node(at: Path(top.dropLast()), in: body)
        let threshold = max(10, (scores[top] ?? topScore) * 0.2)
        var merged = MarkupElement(name: "div")
        for (index, sibling) in parentElement.elements.enumerated() {
            let path = Path(top.dropLast()) + [index]
            if path == top {
                merged.children.append(.element(chosen))
                continue
            }
            var include = (scores[path] ?? -.infinity) >= threshold
            if !include, sibling.name == "p" {
                let text = sibling.collapsedText
                let density = linkDensity(sibling)
                include = (text.count > 80 && density < 0.25)
                    || (text.count > 0 && text.count <= 80 && density == 0 && text.range(of: #"\.( |$)"#, options: .regularExpression) != nil)
            }
            if include { merged.children.append(.element(sibling)) }
        }
        return merged.elements.count == 1 ? chosen : merged
    }

    /// Абзац: `<p>`, `<pre>` или блок без вложенных блоков, но с текстом.
    static func isParagraph(_ element: MarkupElement) -> Bool {
        switch element.name {
        case "p", "pre": return true
        case "div", "section", "td":
            return !element.elements.contains { blockTags.contains($0.name) }
                && element.children.contains { if case .text(let text) = $0 { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } else { false } }
        default: return false
        }
    }

    // MARK: - Итоговая уборка

    /// Условная уборка внутри статьи (блоки со ссылками, пустые, «списки из
    /// ссылок»), абсолютные адреса картинок и ссылок.
    static func finalize(_ element: MarkupElement, base: URL) -> MarkupElement? {
        var result = element
        if element.name == "img" || element.name == "picture" {
            return image(element, base: base)
        }
        result.children = element.children.compactMap { child in
            switch child {
            case .text: child
            case .element(let inner): finalize(inner, base: base).map(MarkupContent.element)
            }
        }
        if element.name == "a", let href = element["href"] {
            result.attributes = [:]
            if let url = URL(string: href, relativeTo: base)?.absoluteURL, ["http", "https", "mailto"].contains(url.scheme ?? "") {
                result.attributes["href"] = url.absoluteString
            }
        }
        if ["div", "section", "ul", "ol", "table", "dl", "figure", "blockquote"].contains(element.name), shouldDrop(result) { return nil }
        return result
    }

    static func shouldDrop(_ element: MarkupElement) -> Bool {
        let text = element.collapsedText
        let images = element.descendants(named: "img").count
        if text.isEmpty && images == 0 { return true }
        let paragraphs = element.descendants(named: "p").count
        let items = element.descendants(named: "li").count
        let density = linkDensity(element)
        let weight = classWeight(element)
        let isList = element.name == "ul" || element.name == "ol"
        if weight < 0 { return true }
        // Галерея: картинки почти без текста — оставляем, если это не блок ссылок.
        if !isList, images > 1, Double(paragraphs) / Double(images) < 0.5, text.count < 200 { return density > 0.5 }
        if !isList, items > paragraphs * 2 + 2, density > 0.3 { return true }
        if text.count < 25, images == 0, element.name != "blockquote" { return true }
        if density > (weight >= 25 ? 0.5 : 0.35), text.count < 1000 { return true }
        if isList, items > 0, density > 0.6 { return true }
        return false
    }

    /// `<img>` с ленивой загрузкой и `<picture>`: берём настоящий адрес,
    /// трекеры 1×1 и data:-адреса выбрасываем.
    static func image(_ element: MarkupElement, base: URL) -> MarkupElement? {
        let img = element.name == "img" ? element : element.firstDescendant(named: "img")
        let sources = element.name == "picture" ? element.children(named: "source") : []
        guard let img else { return nil }
        if img["width"] == "1" || img["height"] == "1" { return nil }
        var candidates: [String?] = [img["data-src"], img["data-lazy-src"], img["data-original"], img["data-url"]]
        candidates.append(largest(img["srcset"] ?? img["data-srcset"]))
        candidates += sources.map { largest($0["srcset"]) }
        candidates.append(img["src"])
        for raw in candidates.compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) }) where !raw.isEmpty {
            guard !raw.hasPrefix("data:"), let url = URL(string: raw, relativeTo: base)?.absoluteURL,
                  ["http", "https"].contains(url.scheme ?? "") else { continue }
            var attributes = ["src": url.absoluteString]
            if let alt = img["alt"], !alt.isEmpty { attributes["alt"] = alt }
            return MarkupElement(name: "img", attributes: attributes)
        }
        return nil
    }

    /// Самый широкий вариант из `srcset`, но не больше 1280 px: экрану читалки
    /// хватит, а статья не распухает до десятков мегабайт.
    static func largest(_ srcset: String?) -> String? {
        guard let srcset, !srcset.isEmpty else { return nil }
        let variants = srcset.components(separatedBy: ",").compactMap { part -> (String, Double)? in
            let pieces = part.trimmingCharacters(in: .whitespaces).split(separator: " ")
            guard let url = pieces.first else { return nil }
            let descriptor = pieces.dropFirst().first.map(String.init) ?? "1x"
            let value = Double(descriptor.dropLast()) ?? 1
            return (String(url), descriptor.hasSuffix("w") ? value : value * 1000)
        }
        let fitting = variants.filter { $0.1 <= 1280 }
        return (fitting.max { $0.1 < $1.1 } ?? variants.min { $0.1 < $1.1 })?.0
    }

    static func dropLeadingTitle(_ content: MarkupElement, title: String) -> MarkupElement {
        let normalized = title.lowercased()
        var result = content
        var removed = false
        func strip(_ element: MarkupElement) -> MarkupElement? {
            if !removed, ["h1", "h2"].contains(element.name), element.collapsedText.lowercased() == normalized {
                removed = true
                return nil
            }
            var copy = element
            copy.children = element.children.compactMap { child in
                if case .element(let inner) = child { return strip(inner).map(MarkupContent.element) }
                return child
            }
            return copy
        }
        result = strip(content) ?? content
        return result
    }

    // MARK: - XHTML

    static let keptTags: Set<String> = [
        "p", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "code", "ul", "ol", "li", "dl", "dt", "dd",
        "figure", "figcaption", "table", "thead", "tbody", "tfoot", "tr", "th", "td", "em", "i", "strong", "b",
        "u", "s", "sub", "sup", "kbd", "mark", "small", "abbr", "cite", "q", "a", "div",
    ]
    static let renamed: [String: String] = [
        "h1": "h2", "section": "div", "article": "div", "main": "div", "strike": "s", "del": "s", "ins": "u",
    ]

    static func serialize(_ content: MarkupContent, images: [URL: String], into output: inout String) {
        switch content {
        case .text(let text):
            output += EPUBWriter.escape(text)
        case .element(let element):
            switch element.name {
            case "img":
                if let source = element["src"].flatMap(URL.init(string:)), let local = images[source] {
                    output += "<img src=\"\(EPUBWriter.escape(local))\" alt=\"\(EPUBWriter.escape(element["alt"] ?? ""))\"/>"
                }
                return
            case "br": output += "<br/>"; return
            case "hr": output += "<hr/>"; return
            default: break
            }
            let name = renamed[element.name] ?? element.name
            guard keptTags.contains(name) else {
                // Незнакомая обёртка (span, font, time…) — только содержимое.
                for child in element.children { serialize(child, images: images, into: &output) }
                return
            }
            var attributes = ""
            if name == "a", let href = element["href"] { attributes = " href=\"\(EPUBWriter.escape(href))\"" }
            for key in ["colspan", "rowspan"] { if let value = element[key], Int(value) != nil { attributes += " \(key)=\"\(value)\"" } }
            output += "<\(name)\(attributes)>"
            for child in element.children { serialize(child, images: images, into: &output) }
            output += "</\(name)>"
        }
    }
}
