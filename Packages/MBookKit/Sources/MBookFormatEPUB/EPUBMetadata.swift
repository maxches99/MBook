import Foundation
import MBookDomain
import MBookXML

enum EPUBMetadata {
    struct Property {
        let name: String
        let value: String
        let id: String?
        let refines: String?
    }

    /// Свойства EPUB 3: `<meta property="…">значение</meta>`. Терпимый разбор
    /// считает `meta` пустым тегом (как в HTML), поэтому значение оказывается
    /// следующим за ним текстом — берём и его.
    static func properties(_ metadata: MarkupElement?) -> [Property] {
        guard let metadata else { return [] }
        var result: [Property] = []
        let children = metadata.children
        for (index, child) in children.enumerated() {
            guard case .element(let meta) = child, meta.name == "meta", let name = meta["property"] else { continue }
            var value = meta.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty, index + 1 < children.count, case .text(let following) = children[index + 1] {
                value = following.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            result.append(Property(name: name.lowercased(), value: value, id: meta["id"],
                                   refines: meta["refines"].map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }))
        }
        return result
    }

    static func parse(_ element: MarkupElement?, isDRMProtected: Bool) -> BookMetadata {
        let title = element?.firstChild(named: "title")?.text.trimmed ?? ""
        let authors = Self.authors(element)
        let annotation = element?.firstChild(named: "description").flatMap(Self.annotation)

        var series: String?
        var seriesIndex: Double?
        for meta in element?.children(named: "meta") ?? [] {
            switch meta["name"] {
            case "calibre:series": series = meta["content"]
            case "calibre:series_index": seriesIndex = meta["content"].flatMap(Double.init)
            default: break
            }
        }
        // EPUB 3: <meta property="belongs-to-collection" id="c1">Дюна</meta>
        // и <meta refines="#c1" property="group-position">2</meta>.
        if series == nil {
            let properties = Self.properties(element)
            if let collection = properties.first(where: { $0.name == "belongs-to-collection" && !$0.value.isEmpty }) {
                series = collection.value
                if let id = collection.id {
                    seriesIndex = properties.first { $0.refines == id && $0.name == "group-position" }
                        .flatMap { Double($0.value) }
                }
            }
        }

        return BookMetadata(
            title: title.isEmpty ? String(localized: "Без названия") : title,
            authors: authors,
            series: series,
            seriesIndex: seriesIndex,
            language: element?.firstChild(named: "language")?.text.trimmed,
            annotation: annotation,
            isDRMProtected: isDRMProtected,
            isbn: isbn(element)
        )
    }

    /// Авторы — `dc:creator` с ролью «aut» или без роли: переводчик, художник и редактор
    /// (`opf:role` EPUB 2, `<meta refines property="role">` EPUB 3) в авторы не идут.
    /// Если авторов так не нашлось — все создатели: лучше редактор, чем пустое место.
    static func authors(_ element: MarkupElement?) -> [String] {
        let roles = properties(element).filter { $0.name == "role" }
        let creators: [(name: String, role: String)] = (element?.children(named: "creator") ?? []).compactMap { creator in
            let name = TextNormalizer.normalize(creator.text).trimmed
            guard !name.isEmpty else { return nil }
            let role = creator["opf:role"] ?? creator["role"]
                ?? creator["id"].flatMap { id in roles.first { $0.refines == id }?.value }
            return (name, (role ?? "").trimmed.lowercased())
        }
        let authors = creators.filter { $0.role.isEmpty || $0.role == "aut" }
        var seen = Set<String>()
        return (authors.isEmpty ? creators : authors).map(\.name).filter { seen.insert($0).inserted }
    }

    /// Аннотация: HTML внутри `dc:description` — разметкой или экранированный, как пишет
    /// Calibre (`&lt;p&gt;…`), — превращается в текст абзацами, без тегов.
    static func annotation(_ description: MarkupElement) -> String? {
        let raw = description.text
        let markup: MarkupElement
        if !description.elements.isEmpty {
            markup = description
        } else if raw.firstMatch(of: htmlTag) != nil {
            markup = XMLReader.parse(raw)
        } else {
            let text = TextNormalizer.normalize(raw).trimmed
            return text.isEmpty ? nil : text
        }
        var paragraphs: [String] = []
        var current = ""
        func flush() {
            let text = TextNormalizer.normalize(current).trimmed
            if !text.isEmpty { paragraphs.append(text) }
            current = ""
        }
        func walk(_ element: MarkupElement) {
            for child in element.children {
                switch child {
                case .text(let text): current += text
                case .element(let inner) where inner.name == "br": flush()
                case .element(let inner) where annotationBlocks.contains(inner.name):
                    flush(); walk(inner); flush()
                case .element(let inner) where ["script", "style"].contains(inner.name): continue
                case .element(let inner): walk(inner)
                }
            }
        }
        walk(markup)
        flush()
        return paragraphs.isEmpty ? nil : paragraphs.joined(separator: "\n")
    }

    nonisolated(unsafe) private static let htmlTag = /<\/?[a-zA-Z][a-zA-Z0-9]*(\s[^>]*)?\/?>/
    private static let annotationBlocks: Set<String> = [
        "p", "div", "li", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "section", "tr", "dd", "dt",
    ]

    /// `dc:identifier`, на который указывает `unique-identifier` пакета, — или первый.
    static func uniqueIdentifier(_ package: MarkupElement) -> String? {
        let identifiers = package.firstChild(named: "metadata")?.children(named: "identifier") ?? []
        let uniqueID = package["unique-identifier"]
        let unique = identifiers.first { $0["id"] != nil && $0["id"] == uniqueID } ?? identifiers.first
        let value = unique?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    /// ISBN среди `dc:identifier`: со схемой ISBN, `urn:isbn:…` или просто
    /// 13 цифр с 978/979. UUID и адреса издательств пропускаются.
    static func isbn(_ element: MarkupElement?) -> String? {
        for identifier in element?.children(named: "identifier") ?? [] {
            let value = identifier.text.trimmed
            let scheme = (identifier["opf:scheme"] ?? identifier["scheme"] ?? "").lowercased()
            let lower = value.lowercased()
            if scheme == "isbn" || lower.hasPrefix("urn:isbn:") || lower.hasPrefix("isbn:") || lower.hasPrefix("isbn ") {
                let digits = value.filter { $0.isNumber || $0 == "X" || $0 == "x" }
                if digits.count == 10 || digits.count == 13 { return digits.uppercased() }
            }
            let digits = value.filter { $0 != "-" && $0 != " " }
            if digits.count == 13, digits.allSatisfy(\.isNumber), digits.hasPrefix("978") || digits.hasPrefix("979") {
                return digits
            }
        }
        return nil
    }

    /// DOI среди `dc:identifier` и `dc:source` (ADR-118): `doi:10.…`, `urn:doi:…`,
    /// `https://doi.org/…` или схема DOI у идентификатора. Номер arXiv — тоже: у него есть DOI.
    static func doi(_ element: MarkupElement?) -> String? {
        let candidates = (element?.children(named: "identifier") ?? []) + (element?.children(named: "source") ?? [])
        for identifier in candidates {
            let value = identifier.text.trimmed
            let scheme = (identifier["opf:scheme"] ?? identifier["scheme"] ?? "").lowercased()
            let lower = value.lowercased()
            guard scheme == "doi" || lower.contains("doi") || lower.hasPrefix("10.") || lower.contains("arxiv") else { continue }
            if let id = ScholarlyID.parse(value) { return id.doi }
        }
        return nil
    }

    static func coverHref(
        metadata: MarkupElement?,
        manifest: [String: (href: String, type: String, properties: String)],
        baseDirectory: String
    ) -> String? {
        // EPUB 3: properties="cover-image". EPUB 2: <meta name="cover" content="id">.
        if let item = manifest.values.first(where: { $0.properties.contains("cover-image") }) {
            return item.href
        }
        let coverID = (metadata?.children(named: "meta") ?? [])
            .first { $0["name"] == "cover" }?["content"]
        if let coverID, let item = manifest[coverID] { return item.href }
        // По имени — одна и та же при каждом открытии: словарь манифеста без порядка.
        // Короткое имя (`cover.jpg`) вернее длинного (`cover-thumb-small.jpg`).
        return manifest.values
            .filter { $0.type.hasPrefix("image/") && $0.href.lowercased().contains("cover") }
            .min { ($0.href.count, $0.href) < ($1.href.count, $1.href) }?.href
    }
}

enum EPUBNavigation {
    /// Заголовок из начала файла: разбирать главу целиком ради оглавления незачем,
    /// терпимый разбор справится и с оборванным куском.
    private static func fallbackTitle(of href: String, in archive: ZIPArchive) -> String? {
        guard let data = try? archive.data(for: href) else { return nil }
        let head = XMLReader.parse(MarkupText.decode(data.prefix(8192)))
        for name in ["h1", "h2", "h3"] {
            if let heading = head.firstDescendant(named: name),
               case let text = TextNormalizer.normalize(heading.text).trimmed, !text.isEmpty {
                return String(text.prefix(80))
            }
        }
        // <title> не берём: у шаблонных книг он одинаковый во всех главах.
        return nil
    }

    static func parse(
        manifest: [String: (href: String, type: String, properties: String)],
        spineElement: MarkupElement?,
        hrefs: [String],
        archive: ZIPArchive,
        readsChapters: Bool = true
    ) -> [TOCEntry] {
        let indexByHref = Dictionary(hrefs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })

        if let nav = manifest.values.first(where: { $0.properties.contains("nav") }),
           let data = try? archive.data(for: nav.href) {
            let document = XMLReader.parse(MarkupText.decode(data))
            let navDirectory = (nav.href as NSString).deletingLastPathComponent
            if let tocNav = document.descendants(named: "nav").first(where: { $0["type"] == "toc" })
                ?? document.descendants(named: "nav").first,
               let list = tocNav.firstDescendant(named: "ol") ?? tocNav.firstDescendant(named: "ul") {
                let entries = navEntries(list, directory: navDirectory, indexByHref: indexByHref, level: 0)
                if !entries.isEmpty { return entries }
            }
        }

        if let ncx = ncxItem(manifest: manifest, spineElement: spineElement),
           let data = try? archive.data(for: ncx.href) {
            let document = XMLReader.parse(MarkupText.decode(data))
            let ncxDirectory = (ncx.href as NSString).deletingLastPathComponent
            if let navMap = document.firstDescendant(named: "navmap") {
                let entries = ncxEntries(navMap, directory: ncxDirectory, indexByHref: indexByHref, level: 0)
                if !entries.isEmpty { return entries }
            }
        }

        // Оглавления нет: плоский список глав, это лучше пустого экрана. Название —
        // первый заголовок главы, иначе «Глава N»: имя файла (`ch1.html`) читателю
        // ничего не говорит.
        return hrefs.enumerated().map { index, href in
            // `readsChapters: false` — «взгляд» на книгу: нужно число глав, а не их названия.
            TOCEntry(title: (readsChapters ? fallbackTitle(of: href, in: archive) : nil) ?? String(localized: "Глава \(index + 1)"),
                     spineIndex: index)
        }
    }

    /// Список страниц бумажного издания: nav EPUB 3 (`epub:type="page-list"`), иначе
    /// `pageList` из NCX. Ссылки вне spine пропускаются.
    static func pageList(
        manifest: [String: (href: String, type: String, properties: String)],
        spineElement: MarkupElement?,
        hrefs: [String],
        archive: ZIPArchive
    ) -> [EPUBPageTarget] {
        let indexByHref = Dictionary(hrefs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        func target(_ href: String, label: String, directory: String) -> EPUBPageTarget? {
            let path = EPUBPath.resolve(href, relativeTo: directory)
            let text = TextNormalizer.normalize(label).trimmed
            guard let index = indexByHref[path], !text.isEmpty else { return nil }
            return EPUBPageTarget(spineIndex: index, anchor: anchor(of: href), label: text)
        }
        if let nav = manifest.values.first(where: { $0.properties.contains("nav") }),
           let data = try? archive.data(for: nav.href) {
            let document = XMLReader.parse(MarkupText.decode(data))
            let directory = (nav.href as NSString).deletingLastPathComponent
            if let list = document.descendants(named: "nav").first(where: { $0["type"] == "page-list" }) {
                let targets = list.descendants(named: "a").compactMap { link in
                    link["href"].flatMap { target($0, label: link.text, directory: directory) }
                }
                if !targets.isEmpty { return targets }
            }
        }
        if let ncx = ncxItem(manifest: manifest, spineElement: spineElement), let data = try? archive.data(for: ncx.href) {
            let document = XMLReader.parse(MarkupText.decode(data))
            let directory = (ncx.href as NSString).deletingLastPathComponent
            if let list = document.firstDescendant(named: "pagelist") {
                return list.children(named: "pagetarget").compactMap { point in
                    guard let href = point.firstChild(named: "content")?["src"] else { return nil }
                    let label = point.firstChild(named: "navlabel")?.firstChild(named: "text")?.text ?? point["value"] ?? ""
                    return target(href, label: label, directory: directory)
                }
            }
        }
        return []
    }

    private static func navEntries(
        _ list: MarkupElement, directory: String, indexByHref: [String: Int], level: Int
    ) -> [TOCEntry] {
        list.children(named: "li").flatMap { item -> [TOCEntry] in
            let isList = { (element: MarkupElement) in element.name == "ol" || element.name == "ul" }
            let sublist = item.elements.first(where: isList)
            // Ссылка и название пункта — свои, не из вложенного списка: иначе раздел
            // `<span>Часть первая</span><ol>…` назывался бы первой своей главой.
            let own = item.elements.filter { !isList($0) }
            let link = own.first { $0.name == "a" } ?? own.lazy.compactMap { $0.firstDescendant(named: "a") }.first
            let title = TextNormalizer.normalize((link ?? own.first)?.text ?? "").trimmed
            let resolved = link?["href"].flatMap { href in
                indexByHref[EPUBPath.resolve(href, relativeTo: directory)].map { (index: $0, anchor: anchor(of: href)) }
            }
            return section(title: title, target: resolved, level: level) { level in
                sublist.map { navEntries($0, directory: directory, indexByHref: indexByHref, level: level) } ?? []
            }
        }
    }

    private static func ncxEntries(
        _ parent: MarkupElement, directory: String, indexByHref: [String: Int], level: Int
    ) -> [TOCEntry] {
        parent.children(named: "navpoint").flatMap { point -> [TOCEntry] in
            let title = TextNormalizer.normalize(point.firstChild(named: "navlabel")?.firstChild(named: "text")?.text ?? "").trimmed
            let resolved = point.firstChild(named: "content")?["src"].flatMap { href in
                indexByHref[EPUBPath.resolve(href, relativeTo: directory)].map { (index: $0, anchor: anchor(of: href)) }
            }
            return section(title: title, target: resolved, level: level) { level in
                ncxEntries(point, directory: directory, indexByHref: indexByHref, level: level)
            }
        }
    }

    /// Пункт оглавления. Без своей главы в spine — пункт-раздел (`<span>` без ссылки,
    /// ссылка на титул части вне spine) ведёт на первую вложенную главу; раздел без
    /// названия уступает место своим пунктам, а без вложенных глав пропадает.
    private static func section(
        title: String, target: (index: Int, anchor: String?)?, level: Int, children: (Int) -> [TOCEntry]
    ) -> [TOCEntry] {
        if let target {
            return [TOCEntry(title: title, spineIndex: target.index, anchor: target.anchor, level: level, children: children(level + 1))]
        }
        guard !title.isEmpty else { return children(level) }
        let nested = children(level + 1)
        guard let first = nested.first else { return [] }
        return [TOCEntry(title: title, spineIndex: first.spineIndex, anchor: first.anchor, level: level, children: nested)]
    }

    /// NCX EPUB 2: по `spine/@toc`, иначе по типу в манифесте — атрибут часто забывают.
    static func ncxItem(
        manifest: [String: (href: String, type: String, properties: String)], spineElement: MarkupElement?
    ) -> (href: String, type: String, properties: String)? {
        if let id = spineElement?["toc"], let item = manifest[id] { return item }
        return manifest.values
            .filter { $0.type == "application/x-dtbncx+xml" || $0.href.lowercased().hasSuffix(".ncx") }
            .min { $0.href < $1.href }
    }

    private static func anchor(of href: String) -> String? {
        guard let hash = href.firstIndex(of: "#") else { return nil }
        return String(href[href.index(after: hash)...])
    }
}

/// Страница бумажного издания в EPUB (ADR-118): глава spine, якорь начала страницы и её номер.
public struct EPUBPageTarget: Sendable, Hashable {
    public var spineIndex: Int
    public var anchor: String?
    public var label: String

    public init(spineIndex: Int, anchor: String?, label: String) {
        self.spineIndex = spineIndex
        self.anchor = anchor
        self.label = label
    }
}
