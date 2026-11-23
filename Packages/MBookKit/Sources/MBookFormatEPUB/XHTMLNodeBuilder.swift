import Foundation
import MBookDomain
import MBookXML

/// XHTML → `DocumentNode`. Поддерживается подмножество из FORMATS: всё остальное
/// молча игнорируется, но текст внутри сохраняется — терять содержимое нельзя.
enum XHTMLNodeBuilder {
    static let blockTags: Set<String> = [
        "p", "div", "section", "article", "aside", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "pre", "table", "tr", "figure", "figcaption", "hr", "header", "footer", "main", "nav",
        "dl", "dt", "dd",
    ]

    /// Теги, содержимое которых читателю не предназначено: код, стили и запасной текст
    /// для браузера без видео («Ваш браузер не поддерживает…»). Остальные незнакомые теги
    /// разбираются как контейнеры — текст внутри них терять нельзя.
    static let ignoredTags: Set<String> = [
        "script", "style", "template", "video", "audio", "canvas", "iframe", "noembed", "noframes",
    ]

    /// CSS главы на время разбора. Task-local, а не параметр: иначе его пришлось бы
    /// протаскивать через каждую функцию разбора ради одного вызова в каждой.
    @TaskLocal static var styles: StyleSheet = .empty
    /// Встроенные шрифты книги — для `font-family`; nil — разбор вне книги.
    @TaskLocal static var fonts: BookFonts?
    /// Сноски остаются в потоке: глава — это сам файл примечаний (см. `isNotesOnly`).
    @TaskLocal static var keepsNotes = false
    /// Предки разбираемого элемента — для селекторов потомка и ребёнка (`div.poem p`,
    /// `blockquote > p`). Своя на каждый разбор главы: главы разбираются параллельно.
    @TaskLocal static var ancestry: Ancestry?

    /// Цепочку ведём, только если в CSS главы есть правила с предками.
    final class Ancestry: @unchecked Sendable {
        var lineage: CSSSelector.Lineage
        init(_ elements: [MarkupElement]) { lineage = CSSSelector.Lineage(elements) }
    }

    /// Разбор содержимого `element`: на это время он — ближайший предок.
    static func within<T>(_ element: MarkupElement, _ body: () -> T) -> T {
        guard let ancestry else { return body() }
        ancestry.lineage.push(element)
        defer { ancestry.lineage.pop() }
        return body()
    }

    /// Стиль элемента по CSS книги с учётом его предков.
    static func resolve(_ element: MarkupElement) -> (style: ComputedStyle?, hidden: Bool, fontFamilies: [String]?) {
        let sheet = styles
        guard sheet.needsAncestors, let ancestry else { return sheet.resolve(element) }
        return sheet.resolve(element, lineage: ancestry.lineage)
    }

    /// Регистр из `text-transform`: меняется сам текст, формулы не трогаются.
    static func transformed(_ nodes: [DocumentNode], _ transform: TextTransform) -> [DocumentNode] {
        guard transform != .none else { return nodes }
        var atWordStart = true
        func walk(_ node: DocumentNode) -> DocumentNode {
            switch node {
            case .text(let string): return .text(transform.apply(string, atWordStart: &atWordStart))
            case .inline(let kind, let children): return .inline(kind, children: children.map(walk))
            case .block(let kind, let attrs, let children):
                atWordStart = true
                return .block(kind, attrs: attrs, children: children.map(walk))
            case .image, .rule, .math: return node
            }
        }
        return nodes.map(walk)
    }

    /// `filePath` — путь главы внутри архива: от него разрешаются ссылки,
    /// в том числе на сноски в этом же файле (`#n1`).
    static func build(_ body: MarkupElement, filePath: String, styles: StyleSheet = .empty, fonts: BookFonts? = nil) -> DocumentNode {
        let baseDirectory = (filePath as NSString).deletingLastPathComponent
        return $styles.withValue(styles) {
            $fonts.withValue(fonts) {
                $keepsNotes.withValue(isNotesOnly(body)) {
                    $ancestry.withValue(styles.needsAncestors ? Ancestry([MarkupElement(name: "html")]) : nil) {
                        // От `body` берём только гарнитуру: его поля и выключка у конвертеров
                        // рассчитаны на браузер, а основной шрифт книги часто задан именно тут.
                        var attrs = NodeAttributes(id: body["id"])
                        attrs.style.fontFamily = fontFamily(of: body, sheetFamilies: resolve(body).fontFamilies)
                        let children = within(body) { blocks(in: body, baseDirectory: baseDirectory, filePath: filePath, depth: 0) }
                        return .block(.section(id: body["id"]), attrs: attrs, children: children)
                    }
                }
            }
        }
    }

    /// Глава из одних сносок: кроме заголовков, весь текст — в `epub:type="footnote"`,
    /// `endnotes` и подобных. Это файл примечаний в конце книги, на него ведёт оглавление;
    /// убрать сноски из потока здесь — значит показать пустую главу. Обход останавливается
    /// на первом тексте вне сносок, так что обычная глава проверяется мгновенно.
    static func isNotesOnly(_ body: MarkupElement) -> Bool {
        var hasNotes = false
        func containsMainText(_ element: MarkupElement) -> Bool {
            for content in element.children {
                switch content {
                case .text(let string):
                    if !TextNormalizer.isBlank(string) { return true }
                case .element(let child):
                    if isNoteBody(child) {
                        if !hasNotes, !TextNormalizer.isBlank(child.text) { hasNotes = true }
                        continue
                    }
                    if ignoredTags.contains(child.name) || ["h1", "h2", "h3", "h4", "h5", "h6"].contains(child.name) { continue }
                    if containsMainText(child) { return true }
                }
            }
            return false
        }
        return !containsMainText(body) && hasNotes
    }

    /// Скрыто самой разметкой: атрибут `hidden` или `display: none` в инлайновом `style`.
    /// Скрытое таблицей стилей видно по `StyleSheet.resolve`.
    static func isHidden(_ element: MarkupElement) -> Bool {
        if element["hidden"] != nil { return true }
        guard let style = element["style"], style.lowercased().contains("display") else { return false }
        return Styles.declarations(style).contains { name, value in
            name == "display" && value.lowercased().replacingOccurrences(of: "!important", with: "").trimmed == "none"
        }
    }

    /// Текст сноски по якорю. Якорь бывает на самом блоке (`<aside id>`, `<p id>`)
    /// или на пустом `<a id>` внутри абзаца — тогда берём ближайший блок-предок.
    static func footnote(in document: MarkupElement, id: String, filePath: String, styles: StyleSheet = .empty,
                         fonts: BookFonts? = nil) -> DocumentNode? {
        $styles.withValue(styles) {
            $fonts.withValue(fonts) { footnoteContent(in: document, id: id, filePath: filePath) }
        }
    }

    /// Гарнитура элемента: инлайновый `style` важнее таблицы. nil — не задана, наследуется.
    static func fontFamily(of element: MarkupElement, sheetFamilies: [String]?) -> BookFontFamily? {
        guard let names = Styles.fontFamilies(element["style"]) ?? sheetFamilies else { return nil }
        return BookFonts.family(for: names, faces: styles.fontFaces, fonts: fonts)
    }

    private static func footnoteContent(in document: MarkupElement, id: String, filePath: String) -> DocumentNode? {
        guard let path = document.path(toElementWithID: id), !path.isEmpty else { return nil }
        let containers: Set<String> = blockTags.union(["aside", "dd", "li", "td", "body"])
        let targetIndex = path.indices.reversed().first { index in
            containers.contains(path[index].name) && !TextNormalizer.isBlank(path[index].text)
        } ?? path.count - 1
        let target = path[targetIndex]

        let baseDirectory = (filePath as NSString).deletingLastPathComponent
        // Разбираем содержимое, а не сам элемент: иначе `<aside epub:type="footnote">`
        // отбросится тем же правилом, что убирает сноски из потока текста.
        // Путь от корня документа идёт с `html`: предки для селекторов — весь он до цели.
        let ancestors = path[0].name == "html" ? Array(path[...targetIndex]) : [MarkupElement(name: "html")] + path[...targetIndex]
        let children = $ancestry.withValue(styles.needsAncestors ? Ancestry(ancestors) : nil) {
            blocks(in: target, baseDirectory: baseDirectory, filePath: filePath, depth: 0)
        }
        guard !children.isEmpty else { return nil }
        return .block(.section(id: id), attrs: NodeAttributes(id: id), children: children)
    }

    /// Сноски EPUB 3 (`epub:type="footnote"`) — не часть потока текста:
    /// их показывают поповером, а не печатают в конце главы.
    static func isNoteBody(_ element: MarkupElement) -> Bool {
        let type = (element["type"] ?? "").lowercased()
        return ["footnote", "endnote", "rearnote"].contains { type.contains($0) }
    }

    /// Ссылка на сноску: явный `epub:type="noteref"` или короткий маркер вида
    /// «1», «[2]», «*» с якорем — так размечают конвертеры из FB2 и Calibre.
    static func isNoteReference(_ element: MarkupElement, href: String) -> Bool {
        guard href.contains("#") else { return false }
        if (element["type"] ?? "").lowercased().contains("noteref") { return true }
        let classes = (element["class"] ?? "").lowercased()
        if classes.contains("footnote") || classes.contains("noteref") { return true }
        // Маркер сноски: «1», «[2]», «(3)», «*», «†» — до трёх цифр, год «1812» и «гл. 2» не он.
        let label = element.text.trimmed
        guard label.wholeMatch(of: noteMarker) != nil else { return false }
        // Звёздочка, скобки, верхний индекс — признаки сноски сами по себе.
        if !label.allSatisfy(\.isNumber) || element.firstDescendant(named: "sup") != nil { return true }
        // Голая цифра — сноска, если ведёт не на страницу и не на главу: «стр. <a>12</a>»
        // с якорем `page_12` — переход, а не поповер.
        let fragment = href.split(separator: "#", maxSplits: 1).last.map { $0.lowercased() } ?? ""
        return fragment.firstMatch(of: placeAnchor) == nil
    }

    nonisolated(unsafe) private static let noteMarker = /[\[(]?(\d{1,3}|\*{1,3}|[†‡])[\])]?/
    nonisolated(unsafe) private static let placeAnchor = /^(page|pg\d|pagebreak|chapter|chap|ch[\d_-]|toc|sec(tion)?[\d_-]|part[\d_-]|glava)/

    /// Разбор смешанного содержимого: голый текст между блоками не теряется,
    /// а заворачивается в абзац.
    private static func blocks(in element: MarkupElement, baseDirectory: String, filePath: String, depth: Int) -> [DocumentNode] {
        var result: [DocumentNode] = []
        var paragraphs = InlineAccumulator()

        func flush() {
            for group in paragraphs.finish() {
                result.append(.block(.paragraph, attrs: NodeAttributes(style: Styles.paragraph()), children: group))
            }
        }

        for content in element.children {
            switch content {
            case .text(let string):
                paragraphs.addText(string)
            case .element(let child) where child.name == "br":
                paragraphs.lineBreak()
            case .element(let child) where blockTags.contains(child.name) || containsBlocks(child):
                // Инлайн с блоками внутри (`<span id><div>…</div></span>`) — так
                // конвертеры заворачивают целые главы. Разбираем его как контейнер:
                // иначе заголовок и эпиграф слипаются в один абзац, а `id` —
                // цель оглавления — теряется.
                flush()
                result.append(contentsOf: block(child, baseDirectory: baseDirectory, filePath: filePath, depth: depth))
            case .element(let child):
                paragraphs.add(inline(child, baseDirectory: baseDirectory, filePath: filePath))
            }
        }
        flush()
        return result
    }

    /// Есть ли внутри блочные элементы (кроме ссылок-сносок — их тело разбирается отдельно).
    private static func containsBlocks(_ element: MarkupElement) -> Bool {
        // Формула — всегда инлайн, что бы ни лежало в её `annotation-xml`.
        guard element.name != "math" else { return false }
        return element.elements.contains { blockTags.contains($0.name) || containsBlocks($0) }
    }

    /// Содержимое абзаца, разрезанное по `<br><br>`: так размечают абзацы
    /// самодельные экспортёры (ficbook и компания) — вся глава одним `<div>`.
    private static func paragraphGroups(in element: MarkupElement, baseDirectory: String, filePath: String) -> [[DocumentNode]] {
        var paragraphs = InlineAccumulator()
        for content in element.children {
            switch content {
            case .text(let string): paragraphs.addText(string)
            case .element(let child) where child.name == "br": paragraphs.lineBreak()
            case .element(let child): paragraphs.add(inline(child, baseDirectory: baseDirectory, filePath: filePath))
            }
        }
        return paragraphs.finish()
    }

    private static func block(_ element: MarkupElement, baseDirectory: String, filePath: String, depth: Int) -> [DocumentNode] {
        if ignoredTags.contains(element.name) { return [] }
        let inlineStyle = Styles.parse(element["style"], align: element["align"])
        let sheet = resolve(element)
        // `display: none` — служебное (скрытые оглавления, заглушки); якорь оставляем.
        if sheet.hidden || isHidden(element) { return element["id"].map { [.inline(.anchor(id: $0), children: [])] } ?? [] }
        let nodes = within(element) {
            blockContent(element, sheet: sheet, inlineStyle: inlineStyle, baseDirectory: baseDirectory, filePath: filePath, depth: depth)
        }
        return transformed(nodes, Styles.merge(sheet.style ?? ComputedStyle(), inlineStyle).textTransform)
    }

    private static func blockContent(
        _ element: MarkupElement, sheet: (style: ComputedStyle?, hidden: Bool, fontFamilies: [String]?), inlineStyle: ComputedStyle?,
        baseDirectory: String, filePath: String, depth: Int
    ) -> [DocumentNode] {
        let id = element["id"]
        let classes = (element["class"] ?? "").lowercased()
        let lang = element["lang"]

        let family = fontFamily(of: element, sheetFamilies: sheet.fontFamilies)
        // По тегу → по CSS книги → инлайновый `style`: каждый следующий уточняет.
        func attributes(_ base: ComputedStyle) -> NodeAttributes {
            var style = Styles.merge(Styles.merge(base, sheet.style), inlineStyle)
            if let family { style.fontFamily = family }
            return NodeAttributes(id: id, style: style, lang: lang)
        }

        if isNoteBody(element), !keepsNotes { return [] }

        switch element.name {
        case "hr":
            return [.rule]

        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(String(element.name.dropFirst())) ?? 1
            return [.block(.heading(level: level), attrs: attributes(Styles.heading(level: level)),
                           children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]

        case "p":
            if classes.contains("verse") || classes.contains("stanza") {
                return [.block(.verse, attrs: attributes(Styles.verse()), children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
            }
            // Якорь достаётся первому абзацу, остальные — продолжение того же <p>.
            // Буквица книги (`<span class="dropcap">`) — тоже только первому.
            let initial = startsWithInitial(element)
            return paragraphGroups(in: element, baseDirectory: baseDirectory, filePath: filePath).enumerated().map { index, group in
                var attrs = attributes(Styles.paragraph())
                if index > 0 {
                    attrs.id = nil
                    attrs.style.initialLetter = false
                } else if initial {
                    attrs.style.initialLetter = true
                }
                return .block(.paragraph, attrs: attrs, children: group)
            }

        case "blockquote":
            let kind: BlockKind = classes.contains("epigraph") ? .epigraph : .blockquote
            return [.block(kind, attrs: attributes(Styles.quote(isEpigraph: kind == .epigraph)),
                           children: blocks(in: element, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1))]

        case "pre":
            var style = ComputedStyle()
            style.monospaced = true
            style.spaceBefore = 0.6
            style.spaceAfter = 0.6
            return [.block(.codeBlock, attrs: attributes(style), children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]

        case "ul", "ol":
            let ordered = element.name == "ol"
            var itemStyle = ComputedStyle()
            itemStyle.marginLeading = 1.5
            // Пункты — `<li>`; вложенный список без своего `<li>` (`<ul><li>…</li><ul>…</ul>`,
            // частая ошибка конвертеров) достаётся предыдущему пункту; прочее содержимое
            // прямо в списке — отдельным пунктом. Терять его нельзя.
            var items: [(id: String?, children: [DocumentNode])] = []
            for content in element.children {
                switch content {
                case .element(let item) where item.name == "li":
                    if isHidden(item) || resolve(item).hidden { continue }
                    let children = within(item) { blocks(in: item, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1) }
                    items.append((item["id"], children))
                case .element(let nested) where nested.name == "ul" || nested.name == "ol":
                    let list = block(nested, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1)
                    if items.isEmpty { items.append((nil, list)) } else { items[items.count - 1].children += list }
                case .text(let string) where TextNormalizer.isBlank(string):
                    continue
                default:
                    let wrapper = MarkupElement(name: "li", children: [content])
                    let children = blocks(in: wrapper, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1)
                    if !children.isEmpty { items.append((nil, children)) }
                }
            }
            let nodes = items.map { DocumentNode.block(.listItem, attrs: NodeAttributes(id: $0.id, style: itemStyle), children: $0.children) }
            return [.block(.list(ordered: ordered), attrs: attributes(ComputedStyle()), children: nodes)]

        case "dl":
            // Термины и определения: контейнер, оформление — у `dt` и `dd`.
            let children = blocks(in: element, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1)
            return children.isEmpty ? [] : [.block(.section(id: id), attrs: attributes(ComputedStyle()), children: children)]

        case "dt", "dd":
            var style = ComputedStyle()
            style.firstLineIndent = 0
            if element.name == "dt" {
                style.weight = .bold
                style.keepWithNext = true
                style.spaceBefore = 0.4
            } else {
                style.marginLeading = 1.5
            }
            if containsBlocks(element) {
                let children = blocks(in: element, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1)
                return children.isEmpty ? [] : [.block(.section(id: id), attrs: attributes(style), children: children)]
            }
            let children = inlines(in: element, baseDirectory: baseDirectory, filePath: filePath)
            guard !TextNormalizer.isBlank(children.map(\.plainText).joined()) || children.contains(where: InlineAccumulator.isContent)
            else { return [] }
            return [.block(.paragraph, attrs: attributes(style), children: children)]

        case "li":
            return blocks(in: element, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1)

        case "table":
            // Строки из thead, tbody, tfoot и прямо из table — в порядке документа.
            // Ячейки из thead и <th> — заголовки.
            func rows(in element: MarkupElement, header: Bool) -> [DocumentNode] {
                element.elements.flatMap { child -> [DocumentNode] in
                    switch child.name {
                    case "tr":
                        let cells = within(child) {
                            child.elements.filter { $0.name == "td" || $0.name == "th" }.map { cell in
                                DocumentNode.block(.tableCell(header: header || cell.name == "th"), attrs: NodeAttributes(id: cell["id"]),
                                                   children: within(cell) { flowInlines(in: cell, baseDirectory: baseDirectory, filePath: filePath) })
                            }
                        }
                        return cells.isEmpty ? [] : [.block(.tableRow, attrs: NodeAttributes(id: child["id"]), children: cells)]
                    case "thead": return within(child) { rows(in: child, header: true) }
                    case "tbody", "tfoot": return within(child) { rows(in: child, header: false) }
                    default: return []
                    }
                }
            }
            let tableRows = rows(in: element, header: false)
            // Подпись `<caption>` — абзацем над таблицей, как `figcaption`.
            var caption: [DocumentNode] = []
            if let captionElement = element.firstChild(named: "caption"), !isHidden(captionElement) {
                let children = within(captionElement) { flowInlines(in: captionElement, baseDirectory: baseDirectory, filePath: filePath) }
                if !TextNormalizer.isBlank(children.map(\.plainText).joined()) {
                    var style = ComputedStyle()
                    style.italic = true
                    style.alignment = .center
                    style.fontScale = 0.9
                    style.firstLineIndent = 0
                    style.keepWithNext = true
                    caption = [.block(.paragraph, attrs: NodeAttributes(id: captionElement["id"], style: style), children: children)]
                }
            }
            guard !tableRows.isEmpty else { return caption }
            return caption + [.block(.table, attrs: attributes(ComputedStyle()), children: tableRows)]

        case "figure":
            return [.block(.figure, attrs: attributes(ComputedStyle()),
                           children: blocks(in: element, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1))]

        case "figcaption":
            var style = ComputedStyle()
            style.italic = true
            style.alignment = .center
            style.fontScale = 0.9
            return [.block(.paragraph, attrs: attributes(style), children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]

        default:
            var base = ComputedStyle()
            if classes.contains("poem") || classes.contains("stanza") { base.marginLeading = 1.5 }
            let children = blocks(in: element, baseDirectory: baseDirectory, filePath: filePath, depth: depth + 1)
            guard !children.isEmpty else { return [] }
            // Контейнер со своим оформлением (`div.epigraph`, `div.title4`) — секция:
            // курсив, выключка и кегль наследуются вложенными абзацами.
            if id != nil || base.marginLeading != 0 || sheet.style != nil || inlineStyle != nil {
                return [.block(.section(id: id), attrs: attributes(base), children: children)]
            }
            return children
        }
    }

    /// Абзац начинается буквицей книги (ADR-090): первый непустой потомок — инлайн
    /// с классом вроде `dropcap`/`initial` или со стилем буквицы (`float: left` и
    /// крупный кегль). Сам текст буквы остаётся текстом абзаца.
    static func startsWithInitial(_ element: MarkupElement, depth: Int = 0) -> Bool {
        guard depth < 3 else { return false }
        for content in element.children {
            switch content {
            case .text(let string):
                if !TextNormalizer.isBlank(string) { return false }
            case .element(let child):
                guard !["img", "image", "svg", "br", "math"].contains(child.name) else { return false }
                if isInitialMarkup(child) { return true }
                // Обёртка без текста до буквицы: `<span class="first"><span class="dropcap">`.
                return startsWithInitial(child, depth: depth + 1)
            }
        }
        return false
    }

    private static func isInitialMarkup(_ element: MarkupElement) -> Bool {
        let classes = (element["class"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let named = classes.contains { name in
            let compact = name.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
            return compact.hasPrefix("dropcap") || compact.hasPrefix("initial") || compact == "firstletter"
                || compact == "lettrine" || compact == "bukvica" || compact == "drop"
        }
        if named { return true }
        if Styles.parse(element["style"])?.initialLetter == true { return true }
        return resolve(element).style?.initialLetter == true
    }

    /// Инлайны места, где блоков быть не может (ячейка таблицы, подпись), но в книге они
    /// есть: `<td><p>а</p><p>б</p></td>`. Блоки идут через перевод строки — иначе их текст
    /// слипается в «аб».
    private static func flowInlines(in element: MarkupElement, baseDirectory: String, filePath: String) -> [DocumentNode] {
        guard containsBlocks(element) else { return inlines(in: element, baseDirectory: baseDirectory, filePath: filePath) }
        var result: [DocumentNode] = []
        var afterBlock = false
        func hasText(_ nodes: [DocumentNode]) -> Bool {
            !TextNormalizer.isBlank(nodes.map(\.plainText).joined()) || nodes.contains(where: InlineAccumulator.isContent)
        }
        for content in element.children {
            switch content {
            case .text(let string):
                if afterBlock, TextNormalizer.isBlank(string) { continue }
                if afterBlock { result.append(.text("\u{2028}")) }
                afterBlock = false
                result.append(.text(string))
            case .element(let child) where blockTags.contains(child.name) || containsBlocks(child):
                if ignoredTags.contains(child.name) || isHidden(child) || resolve(child).hidden { continue }
                let inner = within(child) { flowInlines(in: child, baseDirectory: baseDirectory, filePath: filePath) }
                guard hasText(inner) else { continue }
                if hasText(result) { result.append(.text("\u{2028}")) }
                if let id = child["id"], !id.isEmpty { result.append(.inline(.anchor(id: id), children: [])) }
                result += inner
                afterBlock = true
            case .element(let child):
                let nodes = inline(child, baseDirectory: baseDirectory, filePath: filePath)
                if afterBlock, hasText(nodes) {
                    result.append(.text("\u{2028}"))
                    afterBlock = false
                }
                result += nodes
            }
        }
        return result
    }

    private static func inlines(in element: MarkupElement, baseDirectory: String, filePath: String) -> [DocumentNode] {
        element.children.flatMap { content -> [DocumentNode] in
            switch content {
            case .text(let string): return string.isEmpty ? [] : [.text(string)]
            case .element(let child): return inline(child, baseDirectory: baseDirectory, filePath: filePath)
            }
        }
    }

    private static func inline(_ element: MarkupElement, baseDirectory: String, filePath: String) -> [DocumentNode] {
        if ignoredTags.contains(element.name) { return [] }
        let sheet = resolve(element)
        if sheet.hidden || isHidden(element) { return element["id"].map { [.inline(.anchor(id: $0), children: [])] } ?? [] }
        // Якорь на инлайне (`<a id>`, `<span id>`) — частая цель ссылок и оглавления.
        var nodes = within(element) { inlineContent(element, baseDirectory: baseDirectory, filePath: filePath) }
        // Calibre и конвертеры размечают курсив и жирный классами: `<span class="calibre3">`,
        // самодельные экспортёры — инлайновым `style`. Таблица книги, потом `style`.
        let inlineStyle = Styles.parse(element["style"])
        if sheet.style != nil || inlineStyle != nil {
            let style = Styles.merge(sheet.style ?? ComputedStyle(), inlineStyle)
            nodes = transformed(nodes, style.textTransform)
            // Кегль фрагмента. У индексов и сносок он уже уменьшен вёрсткой, у буквицы — свой:
            // второй раз не уменьшаем.
            if abs(style.fontScale - 1) > 0.01, style.verticalAlign == .baseline, !style.initialLetter,
               !Styles.isScaledInline(nodes) {
                nodes = [.inline(.fontScale(style.fontScale), children: nodes)]
            }
            if style.italic { nodes = [.inline(.emphasis, children: nodes)] }
            if style.weight == .bold { nodes = [.inline(.strong, children: nodes)] }
            if style.caps != .normal { nodes = [.inline(.smallCaps(all: style.caps == .allSmall), children: nodes)] }
            if style.underline { nodes = [.inline(.underline, children: nodes)] }
            if style.strikethrough { nodes = [.inline(.strikethrough, children: nodes)] }
            switch style.verticalAlign {
            case .superscript: nodes = [.inline(.superscriptText, children: nodes)]
            case .subscriptText: nodes = [.inline(.subscriptText, children: nodes)]
            case .baseline: break
            }
        }
        guard let id = element["id"], !id.isEmpty else { return nodes }
        return [.inline(.anchor(id: id), children: [])] + nodes
    }

    private static func inlineContent(_ element: MarkupElement, baseDirectory: String, filePath: String) -> [DocumentNode] {
        switch element.name {
        case "em", "i", "cite", "dfn": return [.inline(.emphasis, children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
        case "strong", "b": return [.inline(.strong, children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
        case "s", "del", "strike": return [.inline(.strikethrough, children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
        case "u", "ins": return [.inline(.underline, children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
        case "code", "kbd", "samp", "tt": return [.inline(.code, children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
        case "sub": return [.inline(.subscriptText, children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
        case "sup": return [.inline(.superscriptText, children: inlines(in: element, baseDirectory: baseDirectory, filePath: filePath))]
        case "br": return [.text("\u{2028}")]
        case "img", "image":
            let href = element["src"] ?? element["href"] ?? ""
            guard !href.isEmpty else { return [] }
            return [.image(ResourceRef(EPUBPath.resolve(href, relativeTo: baseDirectory)), alt: element["alt"], intrinsicSize: nil)]
        case "math":
            // MathML (ADR-073): `display="block"` вёрстка ставит отдельным абзацем.
            return MathMLBuilder.formula(element).map { [.math($0)] } ?? []
        case "svg":
            guard let image = element.firstDescendant(named: "image"), let href = image["href"] else {
                // Рисунок без картинки внутри — показать его нечем, но надписи `<text>` (часто
                // это название на титуле) остаются текстом.
                let text = element.descendants(named: "text").map { TextNormalizer.normalize($0.text).trimmed }.filter { !$0.isEmpty }
                return text.isEmpty ? [] : [.text(text.joined(separator: " "))]
            }
            return [.image(ResourceRef(EPUBPath.resolve(href, relativeTo: baseDirectory)), alt: nil, intrinsicSize: nil)]
        case "ruby":
            // Чтение над знаком: `<rp>` — скобки для читалок без ruby, их и показываем.
            // Без `<rp>` скобки ставим сами, иначе «漢кан» слипается.
            let hasParentheses = element.descendants(named: "rp").contains { !$0.text.isEmpty }
            return element.children.flatMap { content -> [DocumentNode] in
                guard !hasParentheses, case .element(let child) = content, child.name == "rt" else {
                    switch content {
                    case .text(let string): return string.isEmpty ? [] : [.text(string)]
                    case .element(let child): return inline(child, baseDirectory: baseDirectory, filePath: filePath)
                    }
                }
                let reading = inlines(in: child, baseDirectory: baseDirectory, filePath: filePath)
                return reading.isEmpty ? [] : [.text("(")] + reading + [.text(")")]
            }
        case "a":
            let children = inlines(in: element, baseDirectory: baseDirectory, filePath: filePath)
            guard let href = element["href"], !href.isEmpty else { return children }
            if let url = URL(string: href), let scheme = url.scheme, scheme != "file" {
                return [.inline(.link(target: .external(url)), children: children)]
            }
            let target = targetID(for: href, baseDirectory: baseDirectory, filePath: filePath)
            if isNoteReference(element, href: href) {
                return [.inline(.footnote(id: target), children: children)]
            }
            return [.inline(.link(target: .internalAnchor(target)), children: children)]
        default:
            return inlines(in: element, baseDirectory: baseDirectory, filePath: filePath)
        }
    }
}

extension XHTMLNodeBuilder {
    /// Цель ссылки в книге — «путь#якорь» или просто «путь», чтобы одинаковые якоря
    /// в разных главах не путались. `#x` — якорь в этом же файле.
    static func targetID(for href: String, baseDirectory: String, filePath: String) -> String {
        let parts = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let fragment = parts.count > 1 ? String(parts[1]) : ""
        let path = parts[0].isEmpty ? filePath : EPUBPath.resolve(String(parts[0]), relativeTo: baseDirectory)
        guard !fragment.isEmpty else { return path }
        return "\(path)#\(fragment.removingPercentEncoding ?? fragment)"
    }
}

/// Подмножество CSS ограничено инлайновым `style` и таблицей по тегам.
/// Полный каскад из внешних таблиц — задача M1, здесь он сознательно не делается.
enum Styles {
    static func paragraph() -> ComputedStyle {
        var style = ComputedStyle()
        style.firstLineIndent = 1.2
        return style
    }

    static func heading(level: Int) -> ComputedStyle {
        var style = ComputedStyle()
        style.weight = .bold
        style.alignment = .center
        style.keepWithNext = true
        style.spaceBefore = level <= 2 ? 1.4 : 1.0
        style.spaceAfter = 0.7
        style.fontScale = [1.6, 1.45, 1.3, 1.2, 1.1, 1.05][max(0, min(5, level - 1))]
        return style
    }

    static func quote(isEpigraph: Bool) -> ComputedStyle {
        var style = ComputedStyle()
        style.italic = true
        style.marginLeading = isEpigraph ? 2.0 : 1.5
        style.marginTrailing = isEpigraph ? 0 : 1.5
        style.alignment = isEpigraph ? .trailing : .inherited
        style.spaceBefore = 0.7
        style.spaceAfter = 0.7
        return style
    }

    static func verse() -> ComputedStyle {
        var style = ComputedStyle()
        style.alignment = .leading
        style.marginLeading = 1.5
        return style
    }

    static func parse(_ declaration: String?, align: String? = nil) -> ComputedStyle? {
        var style = ComputedStyle()
        var touched = false
        if let alignment = align.flatMap(Self.alignment) {
            style.alignment = alignment
            touched = true
        }
        guard let declaration, !declaration.isEmpty else { return touched ? style : nil }
        var floatsLeft = false
        for chunk in declaration.split(separator: ";") {
            var parts = chunk.split(separator: ":", maxSplits: 1).map { $0.trimmed.lowercased() }
            guard parts.count == 2 else { continue }
            // `!important` значения не меняет: каскад у нас и так проще браузерного.
            parts[1] = parts[1].replacingOccurrences(of: "!important", with: "").trimmed
            touched = true
            switch parts[0] {
            case "text-align":
                if let alignment = Self.alignment(parts[1]) { style.alignment = alignment }
            case "font-style" where parts[1] == "italic" || parts[1] == "oblique":
                style.italic = true
            case "font-weight":
                if parts[1] == "bold" || (Int(parts[1]) ?? 0) >= 600 { style.weight = .bold }
            case "text-indent":
                style.firstLineIndent = length(parts[1])
            case "margin-left":
                style.marginLeading = sideMargin(parts[1])
            case "margin-right":
                style.marginTrailing = sideMargin(parts[1])
            case "margin-top":
                style.spaceBefore = verticalMargin(parts[1])
            case "margin-bottom":
                style.spaceAfter = verticalMargin(parts[1])
            case "margin":
                // 1–4 значения: верх, право, низ, лево — как в CSS.
                let values = parts[1].split(whereSeparator: \.isWhitespace).map(String.init)
                guard !values.isEmpty else { break }
                let top = values[0]
                let right = values.count > 1 ? values[1] : top
                let bottom = values.count > 2 ? values[2] : top
                let left = values.count > 3 ? values[3] : right
                style.spaceBefore = verticalMargin(top)
                style.marginTrailing = sideMargin(right)
                style.spaceAfter = verticalMargin(bottom)
                style.marginLeading = sideMargin(left)
            case "font-size":
                if let scale = fontScale(parts[1]) { style.fontScale = scale }
            case "page-break-after", "break-after":
                if parts[1] == "avoid" { style.keepWithNext = true }
            case "float":
                floatsLeft = parts[1].hasPrefix("left") || parts[1].hasPrefix("start")
            case "font-variant", "font-variant-caps":
                if parts[1].contains("all-small-caps") {
                    style.caps = .allSmall
                } else if parts[1].contains("small-caps") {
                    style.caps = .small
                }
            case "initial-letter", "-webkit-initial-letter":
                if parts[1] != "normal" { style.initialLetter = true }
            case "text-decoration", "text-decoration-line":
                if parts[1].contains("underline") { style.underline = true }
                if parts[1].contains("line-through") { style.strikethrough = true }
            case "vertical-align":
                if parts[1] == "super" {
                    style.verticalAlign = .superscript
                } else if parts[1] == "sub" {
                    style.verticalAlign = .subscriptText
                }
            case "text-transform":
                switch parts[1] {
                case "uppercase": style.textTransform = .uppercase
                case "lowercase": style.textTransform = .lowercase
                case "capitalize": style.textTransform = .capitalize
                default: break
                }
            default:
                touched = touched || false
            }
        }
        // Буквица книги (ADR-090): крупная буква, обтекаемая текстом.
        if floatsLeft, style.fontScale >= 1.5 { style.initialLetter = true }
        return touched ? style : nil
    }

    static func alignment(_ value: String) -> TextAlignment? {
        switch value.trimmed.lowercased() {
        case "center": .center
        case "right", "end": .trailing
        case "left", "start": .leading
        case "justify": .justified
        default: nil
        }
    }

    /// Инлайновый стиль перекрывает табличный только по тем полям, что реально заданы.
    static func merge(_ base: ComputedStyle, _ override: ComputedStyle?) -> ComputedStyle {
        guard let override else { return base }
        var result = base
        if override.alignment != .inherited { result.alignment = override.alignment }
        if override.italic { result.italic = true }
        if override.weight == .bold { result.weight = .bold }
        if let indent = override.firstLineIndent { result.firstLineIndent = indent }
        if override.marginLeading != 0 { result.marginLeading = override.marginLeading }
        if override.marginTrailing != 0 { result.marginTrailing = override.marginTrailing }
        if override.spaceBefore != 0 { result.spaceBefore = override.spaceBefore }
        if override.spaceAfter != 0 { result.spaceAfter = override.spaceAfter }
        if override.fontScale != 1 { result.fontScale = override.fontScale }
        if override.keepWithNext { result.keepWithNext = true }
        if override.monospaced { result.monospaced = true }
        if override.caps != .normal { result.caps = override.caps }
        if let family = override.fontFamily { result.fontFamily = family }
        if override.initialLetter { result.initialLetter = true }
        if override.underline { result.underline = true }
        if override.strikethrough { result.strikethrough = true }
        if override.verticalAlign != .baseline { result.verticalAlign = override.verticalAlign }
        if override.textTransform != .none { result.textTransform = override.textTransform }
        return result
    }

    /// Список семейств из объявлений (`font-family` или сокращённого `font`), в нижнем
    /// регистре и без кавычек; побеждает последнее объявление. nil — гарнитура не задана.
    static func fontFamilies(_ declaration: String?) -> [String]? {
        guard let declaration, !declaration.isEmpty else { return nil }
        var result: [String]?
        for (name, value) in declarations(declaration) {
            switch name {
            case "font-family":
                let families = familyList(value)
                if !families.isEmpty { result = families }
            case "font":
                if let families = shorthandFamilies(value) { result = families }
            default:
                continue
            }
        }
        return result
    }

    /// `"Literata", 'PT Serif', serif !important` → ["literata", "pt serif", "serif"].
    /// `inherit` и прочие служебные слова — не семейства.
    static func familyList(_ value: String) -> [String] {
        let cleaned = value.replacingOccurrences(of: "!important", with: "", options: .caseInsensitive)
        return cleaned.split(separator: ",").compactMap { part in
            let name = part.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).trimmed.lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return name.isEmpty || ["inherit", "initial", "unset", "revert", "default"].contains(name) ? nil : name
        }
    }

    /// `font: italic bold 1.2em/1.4 "Literata", serif` — семейства идут за кеглем.
    private static func shorthandFamilies(_ value: String) -> [String]? {
        let tokens = value.split(whereSeparator: \.isWhitespace)
        let sizeKeywords: Set<String> = ["xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "smaller", "larger"]
        guard let sizeIndex = tokens.firstIndex(where: { token in
            let size = token.split(separator: "/").first.map(String.init)?.lowercased() ?? ""
            return sizeKeywords.contains(size) || size.first.map { $0.isNumber || $0 == "." } == true
        }), sizeIndex + 1 < tokens.count else { return nil }
        let families = familyList(tokens[(sizeIndex + 1)...].joined(separator: " "))
        return families.isEmpty ? nil : families
    }

    /// Объявления блока `имя: значение;` — значение без изменения регистра (пути в url).
    /// Точка с запятой внутри `url(…)` и кавычек не режет объявление.
    static func declarations(_ body: String) -> [(name: String, value: String)] {
        var result: [(name: String, value: String)] = []
        var current = ""
        var quote: Character?
        var parentheses = 0
        func finish() {
            let parts = current.split(separator: ":", maxSplits: 1)
            if parts.count == 2 { result.append((parts[0].trimmed.lowercased(), parts[1].trimmed)) }
            current = ""
        }
        for character in body {
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "(" {
                parentheses += 1
            } else if character == ")" {
                parentheses = max(0, parentheses - 1)
            } else if character == ";", parentheses == 0 {
                finish()
                continue
            }
            current.append(character)
        }
        finish()
        return result
    }

    /// Боковой отступ из CSS книги. Проценты — от ширины колонки (около 25 em),
    /// и не больше 6 em: `margin-left: 30%` у эпиграфа не должен съедать колонку.
    private static func sideMargin(_ value: String) -> Double {
        let em: Double
        if value.hasSuffix("%") {
            em = (Double(value.dropLast().trimmed) ?? 0) / 100 * 25
        } else {
            em = length(value) ?? 0
        }
        return min(max(em, 0), 6)
    }

    /// Интервал до и после блока — не больше 3 строк, иначе страница пустеет.
    private static func verticalMargin(_ value: String) -> Double {
        guard !value.hasSuffix("%") else { return 0 }
        return min(max(length(value) ?? 0, 0), 3)
    }

    /// Инлайн, кегль которого задаёт вёрстка: индекс, ссылка-сноска.
    static func isScaledInline(_ nodes: [DocumentNode]) -> Bool {
        guard nodes.count == 1, case .inline(let kind, _) = nodes[0] else { return false }
        switch kind {
        case .superscriptText, .subscriptText, .footnote: return true
        default: return false
        }
    }

    /// Кегль относительно основного: em, проценты, ключевые слова. Крайности
    /// обрезаются — читатель выбрал свой размер, книга может его лишь оттенить.
    private static func fontScale(_ value: String) -> Double? {
        let keywords: [String: Double] = [
            "xx-small": 0.7, "x-small": 0.8, "small": 0.9, "smaller": 0.85, "medium": 1,
            "large": 1.15, "larger": 1.15, "x-large": 1.35, "xx-large": 1.6,
        ]
        let scale: Double?
        if let keyword = keywords[value] {
            scale = keyword
        } else if value.hasSuffix("pt") {
            scale = Double(value.dropLast(2).trimmed).map { $0 / 12 }
        } else {
            scale = length(value)
        }
        return scale.map { min(max($0, 0.7), 1.8) }
    }

    /// em, rem и проценты — в em; пиксели приводим к em грубо, по 16 px, пункты — по 12 pt.
    /// `rem` проверяется раньше `em`: иначе «2rem» читалось как «2r» и em и не читалось вовсе.
    static func length(_ value: String) -> Double? {
        if value.hasSuffix("rem") { return Double(value.dropLast(3).trimmed) }
        if value.hasSuffix("em") { return Double(value.dropLast(2).trimmed) }
        if value.hasSuffix("px") { return Double(value.dropLast(2).trimmed).map { $0 / 16 } }
        if value.hasSuffix("pt") { return Double(value.dropLast(2).trimmed).map { $0 / 12 } }
        if value.hasSuffix("%") { return Double(value.dropLast().trimmed).map { $0 / 100 } }
        return Double(value)
    }
}

/// Собирает инлайновый поток в абзацы. Один `<br>` — перевод строки внутри абзаца,
/// два и больше подряд — граница абзаца. Ведущие пробелы и `&nbsp;` в начале абзаца
/// выбрасываются: это самодельная красная строка, настоящую ставит вёрстка.
struct InlineAccumulator {
    private var groups: [[DocumentNode]] = []
    private var current: [DocumentNode] = []
    private var pendingBreaks = 0

    mutating func addText(_ string: String) {
        guard !string.isEmpty else { return }
        // Пробелы и переводы строк между <br> ничего не значат.
        if pendingBreaks > 0, Self.isIndentation(string) { return }
        resolveBreaks()
        current.append(.text(string))
    }

    mutating func add(_ nodes: [DocumentNode]) {
        guard !nodes.isEmpty else { return }
        resolveBreaks()
        current.append(contentsOf: nodes)
    }

    mutating func lineBreak() {
        pendingBreaks += 1
    }

    mutating func finish() -> [[DocumentNode]] {
        endGroup()
        defer { groups.removeAll() }
        return groups
    }

    private mutating func resolveBreaks() {
        defer { pendingBreaks = 0 }
        if pendingBreaks >= 2 {
            endGroup()
        } else if pendingBreaks == 1, !current.isEmpty {
            current.append(.text("\u{2028}"))
        }
    }

    private mutating func endGroup() {
        pendingBreaks = 0
        let group = Self.trimLeading(current)
        current.removeAll()
        // Абзац без текста выбрасываем, но не картинку (`<p><img/></p>` — самая
        // частая разметка иллюстраций) и не якорь — цель оглавления или ссылки.
        guard !TextNormalizer.isBlank(group.map(\.plainText).joined()) || group.contains(where: Self.isContent) else { return }
        groups.append(group)
    }

    static func isContent(_ node: DocumentNode) -> Bool {
        switch node {
        case .image, .math: true
        case .inline(.anchor, _): true
        case .inline(_, let children), .block(_, _, let children): children.contains(where: isContent)
        case .text, .rule: false
        }
    }

    static func isIndentation(_ string: String) -> Bool {
        string.unicodeScalars.allSatisfy { indentation.contains($0) }
    }

    private static let indentation: Set<Unicode.Scalar> = [
        " ", "\t", "\n", "\r", "\u{00A0}", "\u{2007}", "\u{202F}", "\u{3000}", "\u{2002}", "\u{2003}",
    ]

    private static func trimLeading(_ nodes: [DocumentNode]) -> [DocumentNode] {
        var nodes = nodes
        while let first = nodes.first {
            switch first {
            case .text(let string):
                let trimmed = String(string.unicodeScalars.drop { indentation.contains($0) })
                if trimmed.isEmpty {
                    nodes.removeFirst()
                    continue
                }
                nodes[0] = .text(trimmed)
                return nodes
            case .inline(.anchor, _):
                // Якорь в начале абзаца (`<p><span id="s1">…`) — пустой, но не лишний:
                // на него ведут ссылки и фразы озвучки (ADR-078). Отступ срезаем после него.
                return [first] + trimLeading(Array(nodes.dropFirst()))
            case .inline(let kind, let children):
                let inner = trimLeading(children)
                if inner.isEmpty {
                    nodes.removeFirst()
                    continue
                }
                nodes[0] = .inline(kind, children: inner)
                return nodes
            default:
                return nodes
            }
        }
        return nodes
    }
}
