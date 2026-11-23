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
    /// Пакет — для разбора озвучки по требованию: SMIL читаются, только когда её включили.
    private let package: EPUBPackage
    /// Главы с озвучкой (`media-overlay`, ADR-078): spine → путь SMIL.
    public let mediaOverlayFiles: [Int: String]

    public init(data: Data) throws {
        let archive = EPUBPackage.root(of: try ZIPArchive(data: data))
        self.archive = archive

        let package = try EPUBPackage(archive: archive)
        self.package = package
        let root = package.root
        let manifest = package.manifest

        let drm = Self.detectDRM(in: archive)
        var parsed = EPUBMetadata.parse(root.firstChild(named: "metadata"), isDRMProtected: drm)
        parsed.identifier = EPUBMetadata.uniqueIdentifier(root)
        parsed.doi = EPUBMetadata.doi(root.firstChild(named: "metadata"))
        metadata = parsed

        let obfuscation = Self.obfuscationTable(in: archive, package: root)
        self.obfuscation = obfuscation
        fonts = BookFonts { path in
            (try? archive.data(for: path)).map { obfuscation.reveal($0, path: path) }
        }

        // Spine: только то, что действительно читается подряд.
        let spineElement = root.firstChild(named: "spine")
        pageProgression = spineElement?["page-progression-direction"]?.lowercased() == "rtl" ? .rightToLeft : .leftToRight
        var hrefs = package.spineHrefs(in: archive)
        if hrefs.isEmpty { hrefs = package.looseChapters(in: archive) }
        guard !hrefs.isEmpty else { throw BookError.corrupted(String(localized: "пустой spine")) }
        hrefBySpineIndex = hrefs
        mediaOverlayFiles = MediaOverlay.smilPaths(package: package, hrefs: hrefs)

        // Вес главы для прогресса берём из размера файла: разбирать всю книгу при
        // открытии нельзя, а точный `characterCount` проставит фоновая индексация.
        // `linear="no"` остаётся в spine на своём месте — номера глав не сдвигаются;
        // при чтении подряд её пропускает читалка (FORMATS §1.2).
        let nonLinear = package.nonLinearHrefs()
        spine = hrefs.enumerated().map { index, href in
            SpineItem(id: href, index: index, characterCount: archive.size(of: href) ?? 0, isLinear: !nonLinear.contains(href))
        }

        toc = EPUBNavigation.parse(
            manifest: manifest,
            spineElement: spineElement,
            hrefs: hrefs,
            archive: archive
        )

        coverData = package.coverHref.flatMap { try? archive.data(for: $0) }

        if FixedLayout.detect(metadata: root.firstChild(named: "metadata"), archive: archive) {
            // Размер макета — по первой странице: у фиксированной книги он общий.
            let first = (try? archive.data(for: hrefs[0])).map { XMLReader.parse(MarkupText.decode($0.prefix(16_384))) }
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
        return FixedLayout.viewport(in: XMLReader.parse(MarkupText.decode(data.prefix(16_384))))
    }

    /// Страницы бумажного издания (ADR-118): `<nav epub:type="page-list">` EPUB 3 или
    /// `<pageList>` NCX EPUB 2 — глава, якорь начала страницы и её номер. Разбирается по
    /// требованию: нужен только для ссылки на страницу при копировании цитаты.
    public func pageList() -> [EPUBPageTarget] {
        EPUBNavigation.pageList(manifest: package.manifest, spineElement: package.spineElement, hrefs: hrefBySpineIndex, archive: archive)
    }

    /// Есть ли у книги встроенная озвучка — значок на полке и пункт «Слушать озвучку».
    public var hasMediaOverlay: Bool { !mediaOverlayFiles.isEmpty }

    /// Озвучка целиком: все SMIL разбираются здесь, при каждом вызове — держит её тот,
    /// кто включил «Слушать озвучку».
    public func mediaOverlay() -> MediaOverlay? {
        guard hasMediaOverlay else { return nil }
        return MediaOverlay.parse(package: package, hrefs: hrefBySpineIndex, archive: archive)
    }

    /// Файл архива (звук озвучки) — в файл на диске, без копии в памяти (ADR-078).
    public func extractFile(_ path: String, to url: URL) throws {
        try archive.extract(path, to: url)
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
        let document = XMLReader.parse(MarkupText.decode(raw))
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
        let document = XMLReader.parse(MarkupText.decode(data))
        return XHTMLNodeBuilder.footnote(in: document, id: String(parts[1]), filePath: String(parts[0]),
                                         styles: styleSheet(for: document, filePath: String(parts[0])), fonts: fonts)
    }

    /// Сноски главы разом (ADR-084): каждый файл сносок читается и разбирается
    /// один раз, а не на каждую сноску.
    public func footnotes(_ ids: [String]) async -> [String: DocumentNode] {
        var byFile: [String: [String]] = [:]
        for id in ids {
            let parts = id.split(separator: "#", maxSplits: 1)
            guard parts.count == 2 else { continue }
            byFile[String(parts[0]), default: []].append(String(parts[1]))
        }
        var result: [String: DocumentNode] = [:]
        for (path, anchors) in byFile {
            guard let data = try? archive.data(for: path) else { continue }
            let document = XMLReader.parse(MarkupText.decode(data))
            let styles = styleSheet(for: document, filePath: path)
            for anchor in anchors {
                if let node = XHTMLNodeBuilder.footnote(in: document, id: anchor, filePath: path, styles: styles, fonts: fonts) {
                    result[path + "#" + anchor] = node
                }
            }
        }
        return result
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
                    (try? archive.data(for: path)).map { MarkupText.decode($0) }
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
            encryptionXML: XMLReader.parse(MarkupText.decode(data)),
            uniqueIdentifier: unique?.text,
            identifiers: identifiers.map(\.text)
        )
    }

    /// Шифрование шрифтов по IDPF/Adobe — это обфускация, а не DRM: книга читается.
    static func detectDRM(in archive: ZIPArchive) -> Bool {
        guard archive.contains("META-INF/encryption.xml"),
              let data = try? archive.data(for: "META-INF/encryption.xml")
        else { return false }
        let xml = XMLReader.parse(MarkupText.decode(data))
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
