import Foundation
import MBookDomain
import MBookXML

/// Пакет EPUB: `container.xml` → OPF → манифест. Общее у открытия книги и у «взгляда»
/// на неё (`EPUBDocument.glance`) — тот читает только это и файл обложки.
struct EPUBPackage {
    typealias Manifest = [String: (href: String, type: String, properties: String)]

    /// Элемент `<package>` из OPF.
    let root: MarkupElement
    let baseDirectory: String
    /// id → (href, media-type, properties); href — путь в архиве.
    let manifest: Manifest

    init(archive: ZIPArchive) throws {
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
        self.root = root
        baseDirectory = (opfPath as NSString).deletingLastPathComponent

        var manifest: Manifest = [:]
        for item in root.firstChild(named: "manifest")?.children(named: "item") ?? [] {
            guard let id = item["id"], let href = item["href"] else { continue }
            manifest[id] = (
                href: EPUBPath.resolve(href, relativeTo: baseDirectory),
                type: item["media-type"] ?? "",
                properties: item["properties"] ?? ""
            )
        }
        self.manifest = manifest
    }

    var metadataElement: MarkupElement? { root.firstChild(named: "metadata") }
    var spineElement: MarkupElement? { root.firstChild(named: "spine") }

    /// Главы по spine — только HTML, который действительно есть в архиве: файла нет —
    /// главу пропускаем, а не роняем всю книгу на ней.
    func spineHrefs(in archive: ZIPArchive) -> [String] {
        var hrefs: [String] = []
        for itemref in spineElement?.children(named: "itemref") ?? [] {
            guard let idref = itemref["idref"], let item = manifest[idref] else { continue }
            guard item.type.contains("html") || item.type.isEmpty else { continue }
            guard archive.contains(item.href) else { continue }
            hrefs.append(item.href)
        }
        return hrefs
    }

    /// Spine пуст — все HTML манифеста по имени.
    func looseChapters(in archive: ZIPArchive) -> [String] {
        manifest.values.filter { $0.type.contains("html") && archive.contains($0.href) }.map(\.href).sorted()
    }

    var coverHref: String? {
        EPUBMetadata.coverHref(metadata: metadataElement, manifest: manifest, baseDirectory: baseDirectory)
    }
}

extension EPUBDocument {
    /// Сведения и обложка: `container.xml`, OPF, оглавление (nav или NCX) и файл обложки.
    /// Главы не читаются: нет оглавления — глав столько, сколько файлов в spine.
    /// DRM не мешает: сведения в OPF открыты, отмечается только `isDRMProtected`.
    public static func glance(archive: ZIPArchive, wantsCover: Bool = true) throws -> BookGlance {
        let package = try EPUBPackage(archive: archive)
        var metadata = EPUBMetadata.parse(package.metadataElement, isDRMProtected: detectDRM(in: archive))
        metadata.identifier = EPUBMetadata.uniqueIdentifier(package.root)
        var hrefs = package.spineHrefs(in: archive)
        if hrefs.isEmpty { hrefs = package.looseChapters(in: archive) }
        let toc = EPUBNavigation.parse(manifest: package.manifest, spineElement: package.spineElement, hrefs: hrefs,
                                       archive: archive, readsChapters: false)
        let cover = wantsCover ? package.coverHref.flatMap { try? archive.data(for: $0) } : nil
        return BookGlance(format: .epub, metadata: metadata, chapterCount: toc.isEmpty ? nil : toc.count, coverData: cover)
    }
}
