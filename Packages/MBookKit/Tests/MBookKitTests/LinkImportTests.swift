import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookOPDS

@Suite("Книга по ссылке")
struct LinkImportTests {
    @Test("Адрес из вставленного: пробелы, кавычки, без схемы")
    func normalize() {
        #expect(LinkImporter.normalize("  «https://example.org/a.epub» ")?.absoluteString == "https://example.org/a.epub")
        #expect(LinkImporter.normalize("flibusta.is/b/123")?.absoluteString == "https://flibusta.is/b/123")
        #expect(LinkImporter.normalize("просто текст") == nil)
        #expect(LinkImporter.normalize("ftp://example.org/x") == nil)
    }

    @Test("Ссылки на книги со страницы: EPUB первым, флибустовские форматы, без дублей")
    func candidates() {
        let html = """
        <html><body>
        <a href="/b/123/fb2">(fb2)</a> <a href="/b/123/epub">(epub)</a>
        <a href="/b/123/read">читать</a>
        <a href="https://www.gutenberg.org/ebooks/1342.epub3.images" type="application/epub+zip">EPUB3 (E-readers incl. Send-to-Kindle)</a>
        <a href="files/Tolstoy%20-%20War.fb2.zip">Война и мир</a>
        <a href="/b/123/epub">ещё раз</a>
        <a href="about.html">О сайте</a>
        </body></html>
        """
        let found = LinkImporter.candidates(inHTML: html, base: URL(string: "https://flibusta.is/b/123")!)
        #expect(found.map(\.format) == [.epub, .epub, .fb2zip, .fb2zip])
        #expect(found.contains { $0.url.absoluteString == "https://flibusta.is/b/123/epub" })
        #expect(found.first { $0.format == .fb2zip && $0.url.path.hasSuffix(".zip") }?.title == "Война и мир")
        #expect(found.first { $0.url.path == "/b/123/epub" }?.title == "epub", "подпись «(epub)» — не название, берём имя файла")
    }

    @Test("Книга ли это: по содержимому, а не по заголовкам")
    func sniff() {
        let epub = Data([0x50, 0x4B, 0x03, 0x04]) + Data("....mimetypeapplication/epub+zip".utf8)
        #expect(LinkImporter.sniff(epub, url: URL(string: "https://x/download")!, mimeType: "application/octet-stream") == .epub)
        let fb2 = Data(#"<?xml version="1.0"?><FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">"#.utf8)
        #expect(LinkImporter.sniff(fb2, url: URL(string: "https://x/b/1")!, mimeType: "text/xml") == .fb2)
        let zip = Data([0x50, 0x4B, 0x03, 0x04]) + Data("book.fb2".utf8)
        #expect(LinkImporter.sniff(zip, url: URL(string: "https://x/b/1/fb2")!, mimeType: nil) == .fb2zip)
        #expect(LinkImporter.sniff(Data("<html>".utf8), url: URL(string: "https://x")!, mimeType: "text/html") == nil)
        #expect(LinkImporter.isOPDS(#"<?xml?><feed xmlns="http://www.w3.org/2005/Atom" xmlns:opds="http://opds-spec.org/2010/catalog">"#))
    }

    @Test("Входящие расширения: ссылки и файлы по порядку, разобранное удаляется")
    func inbox() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let link = URL(string: "https://example.org/book")!
        try SharedInbox.add(link: link, in: root)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).fb2")
        try Data("<FictionBook/>".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try SharedInbox.add(file: file, in: root)
        let wish = URL(string: "https://example.org/wish")!
        try SharedInbox.add(wish: wish, in: root)

        let items = SharedInbox.pending(in: root)
        #expect(items.count == 3)
        #expect(items.contains(.link(link)))
        #expect(items.contains(.wish(wish)), "«Хочу прочитать» — отдельно от ссылок на скачивание")
        let stored = items.compactMap { if case .file(let url) = $0 { url } else { nil } }.first
        #expect(stored?.lastPathComponent == file.lastPathComponent)

        for item in items { SharedInbox.remove(item, in: root) }
        #expect(SharedInbox.pending(in: root).isEmpty)
    }
}
