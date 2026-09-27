import Foundation
import MBookDomain
import MBookFormatEPUB
import MBookXML

/// Статья — книгой EPUB из одной главы: файл ложится на полку и синхронизируется,
/// как любая книга, картинки живут внутри. Сборник — несколько таких статей
/// главами одной книги.
public enum ArticleBook {
    /// Тип картинки по первым байтам; незнакомое не кладём — читалка его не покажет.
    public static func imageType(_ data: Data) -> (mediaType: String, fileExtension: String)? {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return ("image/jpeg", "jpg") }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return ("image/png", "png") }
        if head.starts(with: [0x47, 0x49, 0x46, 0x38]) { return ("image/gif", "gif") }
        if head.count >= 12, head.starts(with: [0x52, 0x49, 0x46, 0x46]), Array(head[8..<12]) == [0x57, 0x45, 0x42, 0x50] {
            return ("image/webp", "webp")
        }
        return nil
    }

    /// Подпись под заголовком: автор · сайт · дата.
    static func byline(_ article: WebArticle) -> String {
        [article.author, article.siteName, article.day].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Тело главы: заголовок, подпись, адрес источника и текст статьи.
    static func chapterBody(_ article: WebArticle, images: [URL: String]) -> String {
        var body = "<h1>\(EPUBWriter.escape(article.title))</h1>\n"
        let byline = byline(article)
        if !byline.isEmpty { body += "<p class=\"byline\">\(EPUBWriter.escape(byline))</p>\n" }
        let source = EPUBWriter.escape(article.url.absoluteString)
        body += "<p class=\"source\"><a href=\"\(source)\">\(source)</a></p>\n"
        return body + article.xhtml(images: images)
    }

    /// EPUB статьи. `images` — скачанные картинки по их адресам на странице.
    public static func epub(_ article: WebArticle, images: [URL: Data]) -> Data {
        var writer = EPUBWriter(identifier: article.url.absoluteString, title: article.title.isEmpty ? article.url.absoluteString : article.title)
        writer.authors = article.author.map { [$0] } ?? []
        writer.language = article.language ?? "ru"
        writer.date = article.published
        writer.publisher = article.siteName
        writer.source = article.url
        writer.description = article.excerpt
        var local: [URL: String] = [:]
        for url in article.images {
            guard let data = images[url], let type = imageType(data) else { continue }
            let path = "images/\(writer.resources.count + 1).\(type.fileExtension)"
            writer.resources.append(.init(path: path, data: data, mediaType: type.mediaType))
            local[url] = "../" + path
        }
        // Первая картинка статьи — обложка на полке.
        writer.coverPath = writer.resources.first?.path
        writer.chapters = [.init(title: writer.title, body: chapterBody(article, images: local))]
        return writer.data()
    }

    /// Статья, собранная MBook: глава и её картинки — для сборника.
    public struct Piece: Sendable {
        public var title: String
        public var authors: [String]
        public var body: String
        public var resources: [EPUBWriter.Resource]
    }

    /// Разобрать свой же EPUB статьи. Чужой EPUB (не из MBook) — nil.
    public static func piece(from data: Data) -> Piece? {
        guard let archive = try? ZIPArchive(data: data),
              let opfData = try? archive.data(for: "OEBPS/content.opf"),
              let page = try? archive.data(for: "OEBPS/" + EPUBWriter.chapterPath(0)) else { return nil }
        let opf = XMLReader.parse(String(decoding: opfData, as: UTF8.self))
        let html = String(decoding: page, as: UTF8.self)
        guard let open = html.range(of: "<body>"), let close = html.range(of: "</body>", options: .backwards) else { return nil }
        let title = opf.firstDescendant(named: "title")?.collapsedText ?? ""
        let authors = opf.descendants(named: "creator").map(\.collapsedText)
        var resources: [EPUBWriter.Resource] = []
        for item in opf.descendants(named: "item") {
            guard let href = item["href"], href.hasPrefix("images/"), let type = item["media-type"],
                  let data = try? archive.data(for: "OEBPS/" + href) else { continue }
            resources.append(.init(path: href, data: data, mediaType: type))
        }
        return Piece(title: title, authors: authors,
                     body: String(html[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines),
                     resources: resources)
    }

    /// Сборник: статьи — главами, картинки каждой — в своей папке.
    public static func anthology(title: String, pieces: [Piece], language: String = "ru") -> Data {
        var writer = EPUBWriter(identifier: "urn:mbook:digest:" + pieces.map(\.title).joined(separator: "|"), title: title)
        writer.language = language
        var authors: [String] = []
        for author in pieces.flatMap(\.authors) where !authors.contains(author) { authors.append(author) }
        writer.authors = Array(authors.prefix(5))
        for (index, piece) in pieces.enumerated() {
            let folder = "images/\(index + 1)/"
            var body = piece.body
            for resource in piece.resources {
                let name = String(resource.path.dropFirst("images/".count))
                writer.resources.append(.init(path: folder + name, data: resource.data, mediaType: resource.mediaType))
                body = body.replacingOccurrences(of: "\"../images/\(name)\"", with: "\"../\(folder)\(name)\"")
            }
            writer.chapters.append(.init(title: piece.title, body: body))
        }
        writer.coverPath = writer.resources.first?.path
        return writer.data()
    }
}
