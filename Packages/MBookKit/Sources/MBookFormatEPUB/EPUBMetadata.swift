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
        let authors = (element?.children(named: "creator") ?? [])
            .map { $0.text.trimmed }
            .filter { !$0.isEmpty }
        let annotation = element?.firstChild(named: "description")?.text.trimmed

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
            annotation: (annotation?.isEmpty ?? true) ? nil : annotation,
            isDRMProtected: isDRMProtected,
            isbn: isbn(element)
        )
    }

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
        return manifest.values.first { $0.type.hasPrefix("image/") && $0.href.lowercased().contains("cover") }?.href
    }
}

enum EPUBNavigation {
    /// Заголовок из начала файла: разбирать главу целиком ради оглавления незачем,
    /// терпимый разбор справится и с оборванным куском.
    private static func fallbackTitle(of href: String, in archive: ZIPArchive) -> String? {
        guard let data = try? archive.data(for: href) else { return nil }
        let head = XMLReader.parse(String(decoding: data.prefix(8192), as: UTF8.self))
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
        let indexByHref = Dictionary(uniqueKeysWithValues: hrefs.enumerated().map { ($1, $0) })

        if let nav = manifest.values.first(where: { $0.properties.contains("nav") }),
           let data = try? archive.data(for: nav.href) {
            let document = XMLReader.parse(String(decoding: data, as: UTF8.self))
            let navDirectory = (nav.href as NSString).deletingLastPathComponent
            if let tocNav = document.descendants(named: "nav").first(where: { $0["type"] == "toc" })
                ?? document.descendants(named: "nav").first,
               let list = tocNav.firstDescendant(named: "ol") {
                let entries = navEntries(list, directory: navDirectory, indexByHref: indexByHref, level: 0)
                if !entries.isEmpty { return entries }
            }
        }

        if let ncxID = spineElement?["toc"], let ncx = manifest[ncxID],
           let data = try? archive.data(for: ncx.href) {
            let document = XMLReader.parse(String(decoding: data, as: UTF8.self))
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
            let document = XMLReader.parse(String(decoding: data, as: UTF8.self))
            let directory = (nav.href as NSString).deletingLastPathComponent
            if let list = document.descendants(named: "nav").first(where: { $0["type"] == "page-list" }) {
                let targets = list.descendants(named: "a").compactMap { link in
                    link["href"].flatMap { target($0, label: link.text, directory: directory) }
                }
                if !targets.isEmpty { return targets }
            }
        }
        if let ncxID = spineElement?["toc"], let ncx = manifest[ncxID], let data = try? archive.data(for: ncx.href) {
            let document = XMLReader.parse(String(decoding: data, as: UTF8.self))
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
        list.children(named: "li").compactMap { item -> TOCEntry? in
            guard let link = item.firstDescendant(named: "a"), let href = link["href"] else { return nil }
            let path = EPUBPath.resolve(href, relativeTo: directory)
            guard let index = indexByHref[path] else { return nil }
            let nested = item.firstChild(named: "ol").map {
                navEntries($0, directory: directory, indexByHref: indexByHref, level: level + 1)
            } ?? []
            return TOCEntry(
                title: TextNormalizer.normalize(link.text).trimmed,
                spineIndex: index,
                anchor: anchor(of: href),
                level: level,
                children: nested
            )
        }
    }

    private static func ncxEntries(
        _ parent: MarkupElement, directory: String, indexByHref: [String: Int], level: Int
    ) -> [TOCEntry] {
        parent.children(named: "navpoint").compactMap { point -> TOCEntry? in
            guard let href = point.firstChild(named: "content")?["src"] else { return nil }
            let path = EPUBPath.resolve(href, relativeTo: directory)
            guard let index = indexByHref[path] else { return nil }
            let title = point.firstChild(named: "navlabel")?.firstChild(named: "text")?.text ?? ""
            return TOCEntry(
                title: TextNormalizer.normalize(title).trimmed,
                spineIndex: index,
                anchor: anchor(of: href),
                level: level,
                children: ncxEntries(point, directory: directory, indexByHref: indexByHref, level: level + 1)
            )
        }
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
