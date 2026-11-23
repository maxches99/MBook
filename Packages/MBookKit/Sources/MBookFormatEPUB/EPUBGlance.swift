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

    /// Архив от корня книги: перепакованный вместе с папкой EPUB открывается как обычный.
    static func root(of archive: ZIPArchive) -> ZIPArchive {
        archive.epubRoot.map { archive.rooted(at: $0) } ?? archive
    }

    init(archive: ZIPArchive) throws {
        let containerXML = MarkupText.decode(try archive.data(for: "META-INF/container.xml"))
        let container = XMLReader.parse(containerXML)
        guard let rootFile = container.firstDescendant(named: "rootfile"),
              let opfPath = rootFile["full-path"]
        else { throw BookError.corrupted(String(localized: "container.xml без rootfile")) }

        let opfXML = MarkupText.decode(try archive.data(for: opfPath))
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

    /// Главы по spine — HTML и SVG-страницы (иллюстрация, титул), которые действительно
    /// есть в архиве: файла нет — главу пропускаем, а не роняем всю книгу на ней. Файл,
    /// уже стоящий в spine, второй раз не берётся: путь главы — её идентификатор, и повтор
    /// в OPF ронял открытие.
    func spineHrefs(in archive: ZIPArchive) -> [String] {
        var hrefs: [String] = []
        var seen = Set<String>()
        for itemref in spineElement?.children(named: "itemref") ?? [] {
            guard let idref = itemref["idref"], let item = manifest[idref] else { continue }
            guard item.type.contains("html") || item.type.contains("svg") || item.type.isEmpty else { continue }
            guard archive.contains(item.href), seen.insert(item.href).inserted else { continue }
            hrefs.append(item.href)
        }
        return hrefs
    }

    /// Главы вне основного потока: `<itemref linear="no">` — обложка, примечания, колофон.
    func nonLinearHrefs() -> Set<String> {
        Set((spineElement?.children(named: "itemref") ?? []).compactMap { itemref in
            guard itemref["linear"]?.trimmingCharacters(in: .whitespaces).lowercased() == "no",
                  let idref = itemref["idref"] else { return nil }
            return manifest[idref]?.href
        })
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
        let archive = EPUBPackage.root(of: archive)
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
