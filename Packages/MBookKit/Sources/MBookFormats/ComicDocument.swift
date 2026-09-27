import Foundation
import ImageIO
import MBookDomain

/// Комиксы: CBZ (ZIP), CBR (RAR), CB7 (7z), CBT (tar) — архив картинок, по картинке
/// на страницу, по порядку имён. Вид архива для документа не важен (`FileArchive`).
public enum ComicDocument {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp"]

    static func isImage(_ name: String) -> Bool {
        imageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Архив — комикс, если картинок в нём хотя бы половина (рядом бывают
    /// ComicInfo.xml, описание, реклама сканлейтеров).
    public static func isComic(_ names: [String]) -> Bool {
        let files = names.filter { !FileArchives.isJunk($0) }
        let images = files.filter(isImage)
        return !images.isEmpty && images.count * 2 >= files.count
    }

    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        try open(FileArchives.open(data, extracting: { isImage($0) && !FileArchives.isJunk($0) }), name: name)
    }

    public static func open(_ archive: any FileArchive, name: String?) throws -> SimpleDocument {
        let pages = archive.fileNames
            .filter { !FileArchives.isJunk($0) && isImage($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !pages.isEmpty else { throw BookError.corrupted(String(localized: "в архиве нет картинок")) }
        var resources: [String: Data] = [:]
        var chapters: [SimpleDocument.Chapter] = []
        for page in pages {
            let data = try archive.data(for: page)
            resources[page] = data
            chapters.append(.init(title: nil, node: SimpleDocument.section([
                .image(ResourceRef(page), alt: nil, intrinsicSize: Self.size(of: data)),
            ])))
        }
        let title = name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Комикс")
        return try SimpleDocument(metadata: BookMetadata(title: title), chapters: chapters, resources: resources, coverData: resources[pages[0]])
    }

    static func size(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        return CGSize(width: width, height: height)
    }
}
