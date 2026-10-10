import Foundation
import MBookDjVu
import MBookDomain
import MBookFormatEPUB
import MBookFormatFB2
import MBookXML

/// «Взгляд» на файл книги (ADR-070): сведения, число глав или страниц и обложка — то, что
/// показывают миниатюра и предпросмотр в «Файлах» и Finder. Расширениям Quick Look памяти
/// дают в обрез, поэтому тут нет ни вёрстки, ни разбора глав, ни распаковки всей книги:
/// - EPUB, DOCX, ODT, CBZ — центральный каталог ZIP и несколько нужных файлов;
/// - FB2 — начало файла до `</description>` и проход по байтам (`FB2Document.glance`);
/// - MOBI/AZW3 — запись 0 (EXTH) и запись обложки, без копии файла;
/// - CBR/CB7/CBT — перечень архива, распаковывается только первая страница и ComicInfo;
/// - DjVu — заголовки кусков и одна первая страница, сразу в нужном размере;
/// - книга в архиве-упаковке (`.fb2.zip`, `.epub.rar`) — распаковывается только она.
/// PDF и картинки система показывает сама — для них `unsupportedFormat`.
public enum BookGlancer {
    /// Больше этого книгу из архива-упаковки не распаковываем: в расширении это верная смерть.
    public static let unpackLimit = 64 << 20

    /// - Parameters:
    ///   - wantsCover: читать ли обложку (предпросмотру без картинки она не нужна).
    ///   - coverSide: длинная сторона обложки, которую приходится рисовать (DjVu), в пикселях.
    public static func glance(url: URL, wantsCover: Bool = true, coverSide: Int = 600) throws -> BookGlance {
        // Отображение файла: страницы книги — чистая память, система заберёт их обратно.
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try glance(data: data, name: url.lastPathComponent, wantsCover: wantsCover, coverSide: coverSide)
    }

    public static func glance(data: Data, name: String?, wantsCover: Bool = true, coverSide: Int = 600,
                              depth: Int = 2) throws -> BookGlance {
        let data = data.startIndex == 0 ? data : Data(data)
        let head = [UInt8](data.prefix(68))
        let fileName = name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        if head.starts(with: Array("%PDF".utf8)) {
            throw BookError.unsupportedFormat("pdf")
        }
        if DjVuDocument.isDjVu(data) {
            return try djvu(data, title: fileName, wantsCover: wantsCover, coverSide: coverSide)
        }
        // MOBI — раньше архивов: имя книги в заголовке PalmDB может начинаться с «PK».
        if head.count >= 68, String(decoding: head[60..<68], as: UTF8.self) == "BOOKMOBI" {
            return try MOBIDocument.glance(data, title: fileName, wantsCover: wantsCover)
        }
        switch ArchiveKind.detect(data) {
        case .zip:
            return try zip(data, name: name, title: fileName, wantsCover: wantsCover, coverSide: coverSide, depth: depth)
        case .some(let kind):
            return try packed(data, kind: kind, title: fileName, wantsCover: wantsCover, coverSide: coverSide, depth: depth)
        case nil:
            break
        }
        let prefix = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        let ext = ((name ?? "") as NSString).pathExtension.lowercased()
        if prefix.contains("fictionbook") || ext == "fb2" {
            return try FB2Document.glance(data: data, wantsCover: wantsCover)
        }
        throw BookError.unsupportedFormat(ext.isEmpty ? String(localized: "неизвестный") : ext)
    }

    // MARK: - ZIP

    private static func zip(_ data: Data, name: String?, title: String, wantsCover: Bool, coverSide: Int,
                            depth: Int) throws -> BookGlance {
        let archive = try ZIPArchive(data: data)
        if archive.contains("META-INF/container.xml") { return try EPUBDocument.glance(archive: archive, wantsCover: wantsCover) }
        if archive.contains("word/document.xml") { return try OfficeGlance.docx(archive, title: title, wantsCover: wantsCover) }
        if archive.contains("content.xml"), archive.contains("mimetype") {
            return try OfficeGlance.odt(archive, title: title, wantsCover: wantsCover)
        }
        if ComicDocument.isComic(archive.fileNames) {
            return try comic(names: archive.fileNames, format: .cbz, title: title, wantsCover: wantsCover) { try archive.data(for: $0) }
        }
        return try inner(names: archive.fileNames, size: archive.size(of:), wantsCover: wantsCover, coverSide: coverSide,
                         depth: depth) { try archive.data(for: $0) }
    }

    /// RAR, 7z, tar: сначала только перечень (libarchive читает подряд, но ничего не держит),
    /// потом — распаковка одного-двух нужных файлов.
    private static func packed(_ data: Data, kind: ArchiveKind, title: String, wantsCover: Bool, coverSide: Int,
                               depth: Int) throws -> BookGlance {
        let listing = try PackedArchive(data: data, extracting: { _ in false })
        if ComicDocument.isComic(listing.fileNames) {
            let format: BookFormat = switch kind {
            case .rar: .cbr
            case .sevenZip: .cb7
            case .tar, .zip: .cbt
            }
            return try comic(names: listing.fileNames, format: format, title: title, wantsCover: wantsCover) { wanted in
                try PackedArchive(data: data, extracting: { $0 == wanted }).data(for: wanted)
            }
        }
        return try inner(names: listing.fileNames, size: listing.size(of:), wantsCover: wantsCover, coverSide: coverSide,
                         depth: depth) { wanted in
            try PackedArchive(data: data, extracting: { $0 == wanted }).data(for: wanted)
        }
    }

    /// Архив-упаковка: книга внутри — по правилам `ArchivedBook.classify`.
    private static func inner(names: [String], size: (String) -> Int?, wantsCover: Bool, coverSide: Int, depth: Int,
                              read: (String) throws -> Data) throws -> BookGlance {
        guard depth > 0, case .book(let path) = try ArchivedBook.classify(names, size: size) else {
            throw BookError.unsupportedFormat(String(localized: "в архиве нет книги"))
        }
        guard (size(path) ?? 0) <= unpackLimit else {
            throw BookError.unsupportedFormat(String(localized: "книга в архиве слишком большая"))
        }
        let file = (path as NSString).lastPathComponent
        return try glance(data: try read(path), name: file, wantsCover: wantsCover, coverSide: coverSide, depth: depth - 1)
    }

    // MARK: - Комиксы

    /// Страницы — картинки по порядку имён, обложка — первая; сведения — из ComicInfo.xml.
    /// Из архива читаются только эти два файла.
    static func comic(names: [String], format: BookFormat, title: String, wantsCover: Bool,
                      read: (String) throws -> Data) throws -> BookGlance {
        let pages = names
            .filter { !FileArchives.isJunk($0) && ComicDocument.isImage($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard let first = pages.first else { throw BookError.corrupted(String(localized: "в архиве нет картинок")) }
        let info = names.first(where: ComicDocument.isComicInfo)
            .flatMap { try? read($0) }
            .map { ComicInfo(xml: TextDecoding.decode($0)) }
        return BookGlance(
            format: format,
            metadata: info?.metadata(fallbackTitle: title) ?? BookMetadata(title: title),
            pageCount: pages.count,
            coverData: wantsCover ? try? read(first) : nil
        )
    }

    // MARK: - DjVu

    /// Названия у DjVu нет — имя файла; обложка — первая страница, сразу в `coverSide`.
    private static func djvu(_ data: Data, title: String, wantsCover: Bool, coverSide: Int) throws -> BookGlance {
        let document: DjVuDocument
        do {
            document = try DjVuDocument(data: data)
        } catch let error as DjVuError {
            throw BookError.corrupted(error.localizedDescription)
        }
        return BookGlance(
            format: .djvu,
            metadata: BookMetadata(title: title),
            pageCount: document.pageCount,
            coverData: wantsCover ? document.coverJPEG(side: coverSide) : nil
        )
    }
}

// MARK: - MOBI

extension MOBIDocument {
    /// Запись 0 (заголовки MOBI и EXTH) и запись обложки — прямо из `Data`, без копии
    /// всего файла в массив, как у `PalmDB`. Текст не распаковывается: язык — только из
    /// EXTH, глав не считаем (у KF8 их даёт только сборка книги). DRM сведениям не мешает.
    static func glance(_ data: Data, title fallback: String, wantsCover: Bool) throws -> BookGlance {
        guard data.count > 78 else { throw BookError.corrupted(String(localized: "это не MOBI")) }
        let table = [UInt8](data.prefix(78 + 8 * Int(u16([UInt8](data.prefix(78)), 76))))
        let count = Int(u16(table, 76))
        func record(_ index: Int) -> [UInt8] {
            guard index >= 0, index < count else { return [] }
            let start = Int(u32(table, 78 + index * 8))
            let end = index + 1 < count ? Int(u32(table, 78 + (index + 1) * 8)) : data.count
            guard start <= end, end <= data.count else { return [] }
            return [UInt8](data[start..<end])
        }
        let header = record(0)
        guard header.count >= 0xF4 else { throw BookError.corrupted(String(localized: "короткий заголовок MOBI")) }
        let exth = exth(header, headerLength: Int(u32(header, 20)))
        let fullName: String? = {
            let offset = Int(u32(header, 0x54)), length = Int(u32(header, 0x58))
            guard offset + length <= header.count, length > 0 else { return nil }
            return String(decoding: header[offset..<offset + length], as: UTF8.self)
        }()
        let firstImage = u32(header, 0x6C)
        var cover: Data?
        if wantsCover, firstImage != nullIndex, firstImage > 0,
           let number = (exth[201] ?? exth[202])?.first.flatMap({ Int($0) }) {
            let bytes = record(Int(firstImage) + number)
            cover = bytes.isEmpty ? nil : Data(bytes)
        }
        return BookGlance(
            format: .mobi,
            metadata: BookMetadata(
                title: exth[503]?.first ?? fullName ?? fallback,
                authors: exth[100] ?? [],
                language: exth[524]?.first,
                annotation: exth[103]?.first.map { $0.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression) },
                isDRMProtected: u16(header, 12) != 0
            ),
            coverData: cover
        )
    }
}

// MARK: - DOCX и ODT

/// Сведения документа (`docProps/core.xml`, `meta.xml`) и встроенная миниатюра первой
/// страницы, если программа её сохранила. Текст документа не читается.
enum OfficeGlance {
    static func docx(_ archive: ZIPArchive, title: String, wantsCover: Bool) throws -> BookGlance {
        let core = (try? archive.data(for: "docProps/core.xml")).map { XMLReader.parse(TextDecoding.decode($0)) }
        // Word пишет `docProps/thumbnail.jpeg` (или .wmf/.emf — их ImageIO не читает).
        let thumbnail = archive.fileNames.first { name in
            let lower = name.lowercased()
            return lower.hasPrefix("docprops/thumbnail.") && ["jpeg", "jpg", "png"].contains((lower as NSString).pathExtension)
        }
        return BookGlance(
            format: .docx,
            metadata: metadata(core, title: title, creator: ["creator"]),
            coverData: wantsCover ? thumbnail.flatMap { try? archive.data(for: $0) } : nil
        )
    }

    static func odt(_ archive: ZIPArchive, title: String, wantsCover: Bool) throws -> BookGlance {
        let meta = (try? archive.data(for: "meta.xml")).map { XMLReader.parse(TextDecoding.decode($0)) }
        return BookGlance(
            format: .odt,
            metadata: metadata(meta, title: title, creator: ["initial-creator", "creator"]),
            coverData: wantsCover ? try? archive.data(for: "Thumbnails/thumbnail.png") : nil
        )
    }

    private static func metadata(_ root: MarkupElement?, title fallback: String, creator names: [String]) -> BookMetadata {
        func value(_ name: String) -> String? {
            let text = root?.firstDescendant(named: name)?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
        return BookMetadata(
            title: value("title") ?? fallback,
            authors: names.lazy.compactMap(value).first.map { [$0] } ?? [],
            language: value("language"),
            annotation: value("description")
        )
    }
}
