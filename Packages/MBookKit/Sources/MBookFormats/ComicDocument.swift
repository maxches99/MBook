import CoreGraphics
import Foundation
import ImageIO
import MBookDomain
import MBookFormatEPUB
import MBookXML

/// Комиксы: CBZ (ZIP), CBR (RAR), CB7 (7z), CBT (tar) — архив картинок, по картинке
/// на страницу, по порядку имён. Вид архива для документа не важен (`FileArchive`).
/// Книга-макет: страницы не верстаются, а показываются целиком (ADR-026); метаданные —
/// из `ComicInfo.xml` (формат ComicRack), если он есть.
public final class ComicDocument: BookDocument {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp"]

    public let metadata: BookMetadata
    public let layout: BookLayout
    public let pageProgression: PageProgression
    public let spine: [SpineItem]
    public let toc: [TOCEntry] = []
    public let footnotes: [String: DocumentNode] = [:]
    public let coverData: Data?
    /// Имена картинок страниц — они же идентификаторы ресурсов.
    public let pages: [String]
    /// Размер каждой страницы в пикселях, если картинка читается.
    public let pageSizes: [CGSize?]
    /// Страницы читаются из архива по запросу: CBZ на 300 МБ не должен занимать
    /// 300 МБ памяти, пока его читают (ADR-068). У RAR/7z/tar архив и так распакован.
    private let archive: any FileArchive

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

    public static func open(data: Data, name: String?) throws -> ComicDocument {
        let archive = try FileArchives.open(data, extracting: { !FileArchives.isJunk($0) && (isImage($0) || isComicInfo($0)) })
        return try ComicDocument(archive: archive, name: name)
    }

    static func isComicInfo(_ name: String) -> Bool {
        (name as NSString).lastPathComponent.lowercased() == "comicinfo.xml"
    }

    public init(archive: any FileArchive, name: String?) throws {
        let pages = archive.fileNames
            .filter { !FileArchives.isJunk($0) && Self.isImage($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !pages.isEmpty else { throw BookError.corrupted(String(localized: "в архиве нет картинок")) }
        // Размеры страниц нужны разворотам заранее; страница читается, меряется и
        // отпускается — ничего не копится.
        var sizes: [CGSize?] = []
        var cover: Data?
        for (index, page) in pages.enumerated() {
            let data = try archive.data(for: page)
            if index == 0 { cover = data }
            sizes.append(Self.size(of: data))
        }
        self.pages = pages
        self.archive = archive
        pageSizes = sizes
        coverData = cover
        spine = pages.indices.map { SpineItem(id: "page-\($0)", index: $0, characterCount: 1) }
        // Страницы комикса разные по размеру; общий — по первой, разворот допустим всегда.
        layout = .fixed(pageSize: sizes.first ?? nil, spread: true)

        let fallback = name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Комикс")
        let info = archive.fileNames.first(where: Self.isComicInfo)
            .flatMap { try? archive.data(for: $0) }
            .map { ComicInfo(xml: TextDecoding.decode($0)) }
        metadata = info?.metadata(fallbackTitle: fallback) ?? BookMetadata(title: fallback)
        pageProgression = info?.isRightToLeft == true ? .rightToLeft : .leftToRight
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard pages.indices.contains(item.index) else { throw BookError.corrupted("страница \(item.index) отсутствует") }
        return SimpleDocument.section([
            .image(ResourceRef(pages[item.index]), alt: nil, intrinsicSize: pageSizes[item.index]),
        ])
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        try archive.data(for: ref.identifier)
    }

    /// Картинка страницы — синхронно, прямо из архива.
    public func image(at index: Int) -> Data? {
        pages.indices.contains(index) ? try? archive.data(for: pages[index]) : nil
    }

    static func size(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        // Повёрнутые снимки: ширина и высота — после поворота.
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}

/// `ComicInfo.xml` — метаданные комикса в формате ComicRack: серия и номер выпуска,
/// сценарист и художник, описание, язык и признак манги.
public struct ComicInfo: Sendable, Equatable {
    public var title: String?
    public var series: String?
    public var number: String?
    public var writers: [String] = []
    public var pencillers: [String] = []
    public var summary: String?
    public var language: String?
    public var manga: String?
    /// Остальное, что пригодится поиску сведений (ADR-092): том, дата обложки,
    /// издатель, жанр, рейтинг, остальные роли.
    public var volume: String?
    public var year: Int?
    public var publisher: String?
    public var genre: String?
    public var ageRating: String?
    public var web: String?
    public var inkers: [String] = []
    public var colorists: [String] = []
    public var letterers: [String] = []
    public var coverArtists: [String] = []
    public var editors: [String] = []

    public init(xml: String) {
        let root = XMLReader.parse(xml)
        // Терпимый разбор приводит имена элементов к нижнему регистру.
        let info = root.firstDescendant(named: "comicinfo") ?? root
        func value(_ name: String) -> String? {
            let text = info.firstChild(named: name.lowercased())?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty ?? true) ? nil : text
        }
        func people(_ name: String) -> [String] {
            (value(name) ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        title = value("Title")
        series = value("Series")
        number = value("Number")
        writers = people("Writer")
        pencillers = people("Penciller")
        summary = value("Summary")
        language = value("LanguageISO")
        manga = value("Manga")
        volume = value("Volume")
        year = value("Year").flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        publisher = value("Publisher")
        genre = value("Genre")
        ageRating = value("AgeRating")
        web = value("Web")
        inkers = people("Inker")
        colorists = people("Colorist")
        letterers = people("Letterer")
        coverArtists = people("CoverArtist")
        editors = people("Editor")
    }

    /// ComicInfo.xml из файла комикса, не открывая книгу: у ZIP читается один файл,
    /// у RAR/7z/tar — проход по перечню и распаковка только его. nil — нет или не архив.
    public static func read(url: URL) -> ComicInfo? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        switch ArchiveKind.detect(data) {
        case .zip:
            guard let archive = try? ZIPArchive(data: data),
                  let name = archive.fileNames.first(where: ComicDocument.isComicInfo),
                  let xml = try? archive.data(for: name) else { return nil }
            return ComicInfo(xml: TextDecoding.decode(xml))
        case .rar, .sevenZip, .tar:
            guard let archive = try? PackedArchive(data: data, extracting: ComicDocument.isComicInfo),
                  let name = archive.fileNames.first(where: ComicDocument.isComicInfo),
                  let xml = try? archive.data(for: name) else { return nil }
            return ComicInfo(xml: TextDecoding.decode(xml))
        case nil:
            return nil
        }
    }

    /// Манга вообще — и «отзеркаленная» (`Yes`), и справа налево.
    public var isManga: Bool { manga?.lowercased().hasPrefix("yes") == true }

    /// Манга листается справа налево только при `YesAndRightToLeft`: просто `Yes` —
    /// манга, но уже «отзеркаленная» под западное чтение.
    public var isRightToLeft: Bool { manga?.caseInsensitiveCompare("YesAndRightToLeft") == .orderedSame }

    /// Номер выпуска числом: «3», «3.5», «12a» → 12; «½» и прочее — нет.
    public var seriesIndex: Double? {
        guard let number else { return nil }
        let digits = number.replacingOccurrences(of: ",", with: ".").prefix { $0.isNumber || $0 == "." }
        return Double(digits)
    }

    /// Название: своё у выпуска, иначе «Серия #номер», иначе имя файла.
    /// Авторы — сценаристы, затем художники (без повторов).
    public func metadata(fallbackTitle: String) -> BookMetadata {
        let issue = series.map { series in number.map { "\(series) #\($0)" } ?? series }
        var authors: [String] = []
        for person in writers + pencillers where !authors.contains(person) { authors.append(person) }
        return BookMetadata(
            title: title ?? issue ?? fallbackTitle,
            authors: authors,
            series: series,
            seriesIndex: seriesIndex,
            language: language,
            annotation: summary
        )
    }
}
