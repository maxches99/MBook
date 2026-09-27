import Foundation
import MBookDomain
import MBookXML

/// EPUB 2/3. Читается прямо из ZIP: для MVP этого достаточно, распаковка на диск
/// появится вместе с импортом больших библиотек (ARCHITECTURE §7).
public final class EPUBDocument: BookDocument {
    public let metadata: BookMetadata
    public let spine: [SpineItem]
    public let toc: [TOCEntry]
    public let footnotes: [String: DocumentNode] = [:]
    public let coverData: Data?
    public let layout: BookLayout
    /// `<spine page-progression-direction="rtl">` — манга и японские книги-макеты.
    public let pageProgression: PageProgression

    private let archive: ZIPArchive
    private let hrefBySpineIndex: [String]
    private let styleCache = StyleSheetCache()
    /// Обфусцированные шрифты: путь → ключ. Снимается при любом чтении файла.
    private let obfuscation: FontObfuscation.Table
    /// Встроенные шрифты книги: регистрируются при первом упоминании в CSS,
    /// снимаются вместе с документом.
    private let fonts: BookFonts

    public init(data: Data) throws {
        let archive = try ZIPArchive(data: data)
        self.archive = archive

        let containerXML = String(decoding: try archive.data(for: "META-INF/container.xml"), as: UTF8.self)
        let container = XMLReader.parse(containerXML)
        guard let rootFile = container.firstDescendant(named: "rootfile"),
              let opfPath = rootFile["full-path"]
        else { throw BookError.corrupted(String(localized: "container.xml без rootfile")) }

        let opfXML = String(decoding: try archive.data(for: opfPath), as: UTF8.self)
        let package = XMLReader.parse(opfXML)
        guard let root = package.firstDescendant(named: "package") else {
            throw BookError.corrupted(String(localized: "нет элемента <package>"))
        }
        let baseDirectory = (opfPath as NSString).deletingLastPathComponent

        // Манифест: id → (href, media-type, properties)
        var manifest: [String: (href: String, type: String, properties: String)] = [:]
        for item in root.firstChild(named: "manifest")?.children(named: "item") ?? [] {
            guard let id = item["id"], let href = item["href"] else { continue }
            manifest[id] = (
                href: EPUBPath.resolve(href, relativeTo: baseDirectory),
                type: item["media-type"] ?? "",
                properties: item["properties"] ?? ""
            )
        }

        let drm = Self.detectDRM(in: archive)
        metadata = EPUBMetadata.parse(root.firstChild(named: "metadata"), isDRMProtected: drm)

        let obfuscation = Self.obfuscationTable(in: archive, package: root)
        self.obfuscation = obfuscation
        fonts = BookFonts { path in
            (try? archive.data(for: path)).map { obfuscation.reveal($0, path: path) }
        }

        // Spine: только то, что действительно читается подряд.
        let spineElement = root.firstChild(named: "spine")
        pageProgression = spineElement?["page-progression-direction"]?.lowercased() == "rtl" ? .rightToLeft : .leftToRight
        var hrefs: [String] = []
        for itemref in spineElement?.children(named: "itemref") ?? [] {
            guard let idref = itemref["idref"], let item = manifest[idref] else { continue }
            guard item.type.contains("html") || item.type.isEmpty else { continue }
            // Файла нет в архиве — главу пропускаем, а не роняем всю книгу на ней.
            guard archive.contains(item.href) else { continue }
            hrefs.append(item.href)
        }
        if hrefs.isEmpty {
            hrefs = manifest.values.filter { $0.type.contains("html") && archive.contains($0.href) }.map(\.href).sorted()
        }
        guard !hrefs.isEmpty else { throw BookError.corrupted(String(localized: "пустой spine")) }
        hrefBySpineIndex = hrefs

        // Вес главы для прогресса берём из размера файла: разбирать всю книгу при
        // открытии нельзя, а точный `characterCount` проставит фоновая индексация.
        spine = hrefs.enumerated().map { index, href in
            SpineItem(id: href, index: index, characterCount: archive.size(of: href) ?? 0)
        }

        toc = EPUBNavigation.parse(
            manifest: manifest,
            spineElement: spineElement,
            hrefs: hrefs,
            archive: archive
        )

        coverData = EPUBMetadata.coverHref(
            metadata: root.firstChild(named: "metadata"),
            manifest: manifest,
            baseDirectory: baseDirectory
        ).flatMap { try? archive.data(for: $0) }

        if FixedLayout.detect(metadata: root.firstChild(named: "metadata"), archive: archive) {
            // Размер макета — по первой странице: у фиксированной книги он общий.
            let first = (try? archive.data(for: hrefs[0])).map { XMLReader.parse(String(decoding: $0.prefix(16_384), as: UTF8.self)) }
            layout = .fixed(pageSize: first.flatMap(FixedLayout.viewport), spread: FixedLayout.spread(metadata: root.firstChild(named: "metadata")))
        } else {
            layout = .reflowable
        }

        if drm { throw BookError.drmProtected }
    }

    /// Путь файла главы в архиве — для просмотрщика фиксированной вёрстки,
    /// который показывает страницу как есть.
    public func href(of item: SpineItem) -> String? {
        hrefBySpineIndex.indices.contains(item.index) ? hrefBySpineIndex[item.index] : nil
    }

    /// Размер страницы-макета главы: у каждой страницы может быть свой.
    public func pageSize(of item: SpineItem) -> CGSize? {
        guard let href = href(of: item), let data = try? archive.data(for: href) else { return nil }
        return FixedLayout.viewport(in: XMLReader.parse(String(decoding: data.prefix(16_384), as: UTF8.self)))
    }

    /// Любой файл архива по пути — для загрузки страницы в WebKit.
    public func file(at path: String) -> Data? {
        (try? archive.data(for: path)).map { obfuscation.reveal($0, path: path) }
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard hrefBySpineIndex.indices.contains(item.index) else {
            throw BookError.corrupted(String(localized: "глава \(item.index) отсутствует"))
        }
        let href = hrefBySpineIndex[item.index]
        let raw = try archive.data(for: href)
        let document = XMLReader.parse(String(decoding: raw, as: UTF8.self))
        let body = document.firstDescendant(named: "body") ?? document
        return XHTMLNodeBuilder.build(body, filePath: href, styles: styleSheet(for: document, filePath: href), fonts: fonts)
    }

    /// «путь#якорь» → глава spine. Ссылка на файл вне spine (оглавление, файл сносок)
    /// не разрешается: читать там нечего.
    public func resolveLink(_ target: String) -> LinkLocation? {
        let parts = target.split(separator: "#", maxSplits: 1)
        guard let path = parts.first, let index = hrefBySpineIndex.firstIndex(of: String(path)) else { return nil }
        return LinkLocation(spineIndex: index, anchor: parts.count > 1 ? String(parts[1]) : nil)
    }

    /// Сноска по идентификатору «путь#якорь». Файл сносок разбирается по требованию:
    /// заранее собирать все сноски книги незачем, открывают их по одной.
    public func footnote(_ id: String) async -> DocumentNode? {
        let parts = id.split(separator: "#", maxSplits: 1)
        guard parts.count == 2, let data = try? archive.data(for: String(parts[0])) else { return nil }
        let document = XMLReader.parse(String(decoding: data, as: UTF8.self))
        return XHTMLNodeBuilder.footnote(in: document, id: String(parts[1]), filePath: String(parts[0]),
                                         styles: styleSheet(for: document, filePath: String(parts[0])), fonts: fonts)
    }

    /// CSS главы: подключённые файлы (разбираются один раз на книгу) и `<style>`
    /// в самом документе — в порядке появления, как в браузере.
    private func styleSheet(for document: MarkupElement, filePath: String) -> StyleSheet {
        guard let head = document.firstDescendant(named: "head") else { return .empty }
        let directory = (filePath as NSString).deletingLastPathComponent
        var sheets: [StyleSheet] = []
        for element in head.elements {
            switch element.name {
            case "link":
                let rel = (element["rel"] ?? "").lowercased()
                guard rel.contains("stylesheet"), !rel.contains("alternate"), let href = element["href"] else { continue }
                let path = EPUBPath.resolve(href, relativeTo: directory)
                sheets.append(styleCache.sheet(for: path) { [archive] in
                    (try? archive.data(for: path)).map { String(decoding: $0, as: UTF8.self) }
                })
            case "style":
                sheets.append(StyleSheet(css: element.text, directory: directory))
            default:
                continue
            }
        }
        return sheets.count == 1 ? sheets[0] : StyleSheet(combining: sheets)
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        obfuscation.reveal(try archive.data(for: ref.identifier), path: ref.identifier)
    }

    /// Ключи обфускации из `encryption.xml` и идентификаторов OPF.
    private static func obfuscationTable(in archive: ZIPArchive, package: MarkupElement) -> FontObfuscation.Table {
        guard archive.contains("META-INF/encryption.xml"),
              let data = try? archive.data(for: "META-INF/encryption.xml")
        else { return .empty }
        let identifiers = package.firstChild(named: "metadata")?.children(named: "identifier") ?? []
        let uniqueID = package["unique-identifier"]
        let unique = identifiers.first { $0["id"] != nil && $0["id"] == uniqueID } ?? identifiers.first
        return FontObfuscation.table(
            encryptionXML: XMLReader.parse(String(decoding: data, as: UTF8.self)),
            uniqueIdentifier: unique?.text,
            identifiers: identifiers.map(\.text)
        )
    }

    /// Шифрование шрифтов по IDPF/Adobe — это обфускация, а не DRM: книга читается.
    private static func detectDRM(in archive: ZIPArchive) -> Bool {
        guard archive.contains("META-INF/encryption.xml"),
              let data = try? archive.data(for: "META-INF/encryption.xml")
        else { return false }
        let xml = XMLReader.parse(String(decoding: data, as: UTF8.self))
        let algorithms = xml.descendants(named: "encryptionmethod").compactMap { $0["algorithm"] }
        // `enc#RC` — настоящий адрес алгоритма Adobe; `#RC4SHA1` держим для старых книг.
        let obfuscation = [
            FontObfuscation.Algorithm.idpf.uri,
            FontObfuscation.Algorithm.adobe.uri,
            "http://ns.adobe.com/pdf/enc#RC4SHA1",
        ]
        return algorithms.contains { algorithm in !obfuscation.contains(algorithm.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

enum EPUBPath {
    /// Склейка относительного href с каталогом, с разбором `..` и percent-encoding.
    static func resolve(_ href: String, relativeTo directory: String) -> String {
        let decoded = href.removingPercentEncoding ?? href
        let path = decoded.split(separator: "#", maxSplits: 1).first.map(String.init) ?? decoded
        if path.hasPrefix("/") { return String(path.dropFirst()) }
        var components = directory.isEmpty ? [] : directory.split(separator: "/").map(String.init)
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(String(component))
            }
        }
        return components.joined(separator: "/")
    }
}
