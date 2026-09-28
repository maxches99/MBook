import Foundation
import MBookFormatEPUB

/// Bubble (bubble.ru) — российское издательство комиксов. Купленные электронные
/// выпуски («синглы») читаются только в ридере сайта под вашим входом: файлов на
/// скачивание нет. Ридер берёт выпуск из `fetch/singles/<id>` (JSON: название,
/// номер в серии, список страниц) и страницы — обычные картинки
/// `single-pages/<id>/full-image` той же сессией. Шифрования и нарезки нет.
///
/// Поэтому — модель фикбука и комиксов: встроенный браузер, вход на сайте делаете
/// вы, пароль приложение не видит. «В MBook» собирает из страниц CBZ с
/// ComicInfo.xml — только то, что сайт и так показывает вам в ридере: чужой
/// выпуск сайт не отдаёт (405), и мы не пытаемся.
public enum Bubble {
    public static let host = "bubble.ru"
    public static let home = URL(string: "https://bubble.ru/")!
    public static let library = URL(string: "https://bubble.ru/personal/library")!
    public static let login = URL(string: "https://bubble.ru/?openLogin=true&back_url=https://bubble.ru/personal/library")!

    public static func owns(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return host == self.host || host.hasSuffix("." + self.host)
    }

    /// Разделы сайта — закладки браузера.
    public static var bookmarks: [SourceBookmark] {
        [
            SourceBookmark(String(localized: "Моя библиотека"), url: library),
            SourceBookmark(String(localized: "Бесплатные комиксы"), url: URL(string: "https://bubble.ru/free-comics")!),
            SourceBookmark(String(localized: "Электронные комиксы"), url: URL(string: "https://bubble.ru/category/elektronnye-komiksy")!),
            SourceBookmark(String(localized: "Главная"), url: home),
        ]
    }

    /// id выпуска из адреса ридера: `/reader/1467`.
    public static func readerID(_ url: URL?) -> Int? {
        guard let url, owns(url) else { return nil }
        let parts = url.pathComponents
        guard let index = parts.firstIndex(of: "reader"), index + 1 < parts.count else { return nil }
        return Int(parts[index + 1])
    }

    /// Ридер выпуска — источник книги на полке.
    public static func reader(_ id: Int) -> URL {
        URL(string: "https://bubble.ru/reader/\(id)")!
    }

    /// Выпуск для ридера: название, номер, страницы.
    public static func single(_ id: Int) -> URL {
        URL(string: "https://bubble.ru/fetch/singles/\(id)")!
    }

    public static func isProductPage(_ url: URL?) -> Bool {
        guard let url, owns(url) else { return false }
        return url.pathComponents.count >= 3 && url.pathComponents[1] == "product"
    }

    /// Сайт отправил на вход: `/?openLogin=true&back_url=…`.
    public static func asksToLogIn(_ url: URL?) -> Bool {
        guard let url, owns(url) else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return items.contains { $0.name == "openLogin" && $0.value == "true" }
    }

    // MARK: - Выпуск

    /// Ответ `fetch/singles/<id>`: то, что нужно для книги.
    public struct Single: Sendable, Equatable {
        public var id: Int
        public var name: String
        /// Место в порядке сайта (`placement_index`). Это не номер выпуска: у «Тагар.
        /// Том 1, пролог» — 28, у кроссовера из «Чумного Доктора» — 18.
        public var placement: Double?
        public var year: Int?
        public var language: String?
        /// Страницы по порядку: книжные, а если их нет — вертикальная лента (webtoon).
        public var pages: [URL]
    }

    private struct SingleResponse: Decodable {
        struct Data: Decodable {
            let id: Int
            let attributes: Attributes
            let relationships: Relationships?
        }
        struct Attributes: Decodable {
            let name: String?
            let placement_index: Double?
            let published_at: String?
            let language: String?
        }
        struct Relationships: Decodable {
            let single_pages: Pages?
            let webtoon_pages: Pages?
        }
        struct Pages: Decodable {
            let data: [Page]
        }
        struct Page: Decodable {
            let attributes: PageAttributes
        }
        struct PageAttributes: Decodable {
            let placement_index: Double?
            let full_image: String?
        }
        let data: Data
    }

    public static func single(json: Data) throws -> Single {
        let response = try JSONDecoder().decode(SingleResponse.self, from: json).data
        func urls(_ pages: SingleResponse.Pages?) -> [URL] {
            (pages?.data ?? [])
                .enumerated()
                .sorted { ($0.element.attributes.placement_index ?? Double($0.offset)) < ($1.element.attributes.placement_index ?? Double($1.offset)) }
                .compactMap { $0.element.attributes.full_image.flatMap(URL.init(string:)) }
        }
        let book = urls(response.relationships?.single_pages)
        let year = response.attributes.published_at.flatMap { Int($0.prefix(4)) }
        return Single(
            id: response.id,
            name: (response.attributes.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            placement: response.attributes.placement_index,
            year: year,
            language: response.attributes.language,
            pages: book.isEmpty ? urls(response.relationships?.webtoon_pages) : book
        )
    }

    // MARK: - Библиотека и страницы сайта

    /// Выпуск в «Моей библиотеке»: полное название («Инок #1 Проданная реликвия,
    /// часть 1» — в JSON только «Проданная реликвия, часть 1») и страница товара.
    public struct LibraryItem: Sendable, Equatable {
        public var id: Int
        public var title: String
        public var product: URL?
    }

    /// Карточки библиотеки: заголовок `<a href="…/product/…" class="feed-product__title">`,
    /// за ним в той же карточке — кнопка «Читать» на `/reader/<id>`.
    public static func libraryItems(html: String) -> [LibraryItem] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a\s+href="([^"]*)"\s+class="feed-product__title"[^>]*>(.*?)</a>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        let source = html as NSString
        let titles = regex.matches(in: html, range: NSRange(location: 0, length: source.length))
        var seen = Set<Int>()
        var items: [LibraryItem] = []
        for (index, match) in titles.enumerated() {
            let end = index + 1 < titles.count ? titles[index + 1].range.location : source.length
            let card = source.substring(with: NSRange(location: match.range.location, length: end - match.range.location))
            guard let id = PublicDomainComics.first(#"https?://(?:www\.)?bubble\.ru/reader/(\d+)"#, in: card).flatMap({ Int($0) }),
                  seen.insert(id).inserted else { continue }
            let title = PublicDomainComics.text(source.substring(with: match.range(at: 2)))
            let product = URL(string: PublicDomainComics.decode(source.substring(with: match.range(at: 1))))
            items.append(LibraryItem(id: id, title: title, product: isProductPage(product) ? product : nil))
        }
        return items
    }

    /// Выпуски, которые открываются ридером с этой страницы: библиотека, бесплатные
    /// комиксы. У ещё не добавленного бесплатного — кнопка «добавить», не ридер.
    public static func readerIDs(html: String) -> [Int] {
        var seen = Set<Int>()
        return PublicDomainComics.all(#"https?://(?:www\.)?bubble\.ru/reader/(\d+)"#, in: html)
            .compactMap { Int($0) }
            .filter { seen.insert($0).inserted }
    }

    /// Страница товара: серия, авторы, описание и выпуски самого товара.
    public struct Product: Sendable, Equatable {
        public var title: String?
        public var series: String?
        public var writers: [String] = []
        public var artists: [String] = []
        public var summary: String?
        /// «Дата выхода: 16.10.2012» — год, если в выпуске его нет.
        public var year: Int?
        /// Выпуски товара: у сингла — один, у сборника — несколько.
        public var singles: [Int] = []
    }

    public static func product(html: String) -> Product {
        var product = Product()
        product.title = PublicDomainComics.first(#"<h1[^>]*>(.*?)</h1>"#, in: html).map(PublicDomainComics.text).flatMap(PublicDomainComics.nonEmpty)
        // «Крошки»: Главная › Электронные комиксы › серия › выпуск.
        if let crumbs = PublicDomainComics.first(#"class="breadcrumbs"(.*?)</ol>"#, in: html) {
            let names = PublicDomainComics.all(#"itemprop="name">(.*?)</span>"#, in: crumbs).map(PublicDomainComics.text)
            if names.count >= 3 { product.series = PublicDomainComics.nonEmpty(names[2]) }
        }
        for match in PublicDomainComics.matches(#"class="author__name">(.*?)</div>\s*<div class="author__position">(.*?)</div>"#, in: html) {
            let name = PublicDomainComics.text(match[0])
            let role = PublicDomainComics.text(match[1]).lowercased()
            guard !name.isEmpty else { continue }
            // Сценарист и художник; колорист, леттерер, художник обложки — не авторы книги.
            if role.contains("сценар") || role == "автор" {
                if !product.writers.contains(name) { product.writers.append(name) }
            } else if role.contains("художник"), !role.contains("облож"), !product.artists.contains(name) {
                product.artists.append(name)
            }
        }
        if let text = PublicDomainComics.first(#"<div class="tabs-box__body__item text"[^>]*>(.*?)</div>"#, in: html) {
            let summary = PublicDomainComics.text(text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive]))
            product.summary = PublicDomainComics.nonEmpty(summary)
        }
        product.year = PublicDomainComics.first(#"Дата выхода:\s*(?:<[^>]+>\s*)*\d{1,2}\.\d{1,2}\.(\d{4})"#, in: html).flatMap { Int($0) }
        // Кнопка «Читать» товара: `inStatArray('inSingles' , [1467])`. Дальше на
        // странице — рекомендации с тем же шаблоном, они не этого товара.
        if let list = PublicDomainComics.first(#"inStatArray\('inSingles'\s*,\s*\[([\d,\s]+)\]\)"#, in: html) {
            product.singles = list.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        return product
    }

    // MARK: - CBZ

    /// Что знаем о выпуске — для ComicInfo.xml и записи на полке.
    public struct Comic: Sendable, Equatable {
        public var single: Single
        public var title: String
        public var series: String?
        public var writers: [String] = []
        public var artists: [String] = []
        public var summary: String?
        /// Номер выпуска — из названия («Инок #1 …»), место в порядке сайта им не считаем.
        public var issue: Double?
        public var year: Int?

        public init(single: Single, item: LibraryItem?, product: Product?) {
            self.single = single
            let name = single.name.isEmpty ? String(localized: "Выпуск \(single.id)") : single.name
            title = item.flatMap { PublicDomainComics.nonEmpty($0.title) } ?? product?.title ?? name
            series = product?.series
            writers = product?.writers ?? []
            artists = product?.artists ?? []
            summary = product?.summary
            issue = PublicDomainComics.first(#"#\s*(\d{1,4}(?:\.\d+)?)\b"#, in: title).flatMap(Double.init)
            year = single.year ?? product?.year
        }

        /// Имя файла: название без символов, которые файловые системы не любят.
        public var fileName: String {
            let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
            let clean = title.components(separatedBy: bad).joined(separator: " ")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (clean.isEmpty ? "bubble-\(single.id)" : String(clean.prefix(120))) + ".cbz"
        }

        /// ComicInfo.xml (ComicRack): название, серия и номер, авторы, описание, язык.
        public var comicInfo: String {
            var fields: [(String, String)] = [("Title", title)]
            if let series {
                fields.append(("Series", series))
                if let index = issue {
                    fields.append(("Number", index.rounded() == index ? String(Int(index)) : String(index)))
                }
            }
            if let summary { fields.append(("Summary", summary)) }
            if let year { fields.append(("Year", String(year))) }
            if !writers.isEmpty { fields.append(("Writer", writers.joined(separator: ", "))) }
            if !artists.isEmpty { fields.append(("Penciller", artists.joined(separator: ", "))) }
            fields.append(("Publisher", "Bubble"))
            fields.append(("Web", Bubble.reader(single.id).absoluteString))
            fields.append(("PageCount", String(single.pages.count)))
            if let language = single.language { fields.append(("LanguageISO", language)) }
            let body = fields.map { "  <\($0.0)>\(Bubble.escape($0.1))</\($0.0)>" }.joined(separator: "\n")
            return """
            <?xml version="1.0" encoding="utf-8"?>
            <ComicInfo xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
            \(body)
            </ComicInfo>
            """
        }
    }

    /// Страница — картинка и её тип из ответа сайта.
    public struct PageImage: Sendable {
        public var data: Data
        public var mimeType: String

        public init(data: Data, mimeType: String) {
            self.data = data
            self.mimeType = mimeType
        }
    }

    /// CBZ: страницы `001.webp`, `002.webp`… по порядку и ComicInfo.xml.
    public static func cbz(_ comic: Comic, pages: [PageImage]) -> Data {
        var zip = ZIPWriter()
        let width = max(3, String(pages.count).count)
        for (index, page) in pages.enumerated() {
            let number = String(index + 1)
            let name = String(repeating: "0", count: max(0, width - number.count)) + number
            zip.add("\(name).\(fileExtension(mimeType: page.mimeType, data: page.data))", page.data)
        }
        zip.add("ComicInfo.xml", Data(comic.comicInfo.utf8))
        return zip.finish()
    }

    /// Расширение по типу ответа, а если он пустой или общий — по сигнатуре.
    static func fileExtension(mimeType: String, data: Data) -> String {
        switch mimeType.lowercased().split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) {
        case "image/webp": return "webp"
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        default: break
        }
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if head.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if head.count >= 12, head[8...11].elementsEqual([0x57, 0x45, 0x42, 0x50]) { return "webp" }
        return "jpg"
    }

    static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
