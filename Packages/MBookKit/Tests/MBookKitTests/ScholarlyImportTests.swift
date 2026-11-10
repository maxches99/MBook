import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookSharedUI

/// Подменная сеть научного режима: ответы по полному адресу, счётчик и User-Agent запросов.
final class ScholarlyStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]
    nonisolated(unsafe) static var hits: [String] = []
    nonisolated(unsafe) static var agents: [String] = []
    static let lock = NSLock()

    static func reset(_ newRoutes: [URL: Data]) {
        lock.withLock {
            routes = Dictionary(uniqueKeysWithValues: newRoutes.map { ($0.key.absoluteString, $0.value) })
            hits = []
            agents = []
        }
    }

    static var requested: [String] { lock.withLock { hits } }
    static var userAgents: [String] { lock.withLock { agents } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let body = Self.lock.withLock { () -> Data? in
            Self.hits.append(url.absoluteString)
            Self.agents.append(request.value(forHTTPHeaderField: "User-Agent") ?? "")
            return Self.routes[url.absoluteString]
        }
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data("Resource not found.".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Научный режим: импорт, полка, EPUB", .serialized)
struct ScholarlyImportTests {
    static func fixture(_ name: String) throws -> Data { try ScholarlyTests.fixture(name) }

    /// PDF статьи в одну страницу: номер arXiv в шапке, как у настоящих препринтов.
    static func pdf(_ line: String) -> Data {
        pdf(pages: [[line, "A synthetic article body for tests."]])
    }

    static func pdf(pages: [[String]]) -> Data {
        let output = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 420, height: 620)
        let context = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        for lines in pages {
            context.beginPDFPage(nil)
            for (index, text) in lines.enumerated() {
                let attributed = NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font])
                context.textPosition = CGPoint(x: 40, y: 560 - CGFloat(index) * 20)
                CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return output as Data
    }

    static func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("scholarly-\(UUID().uuidString)", isDirectory: true)
    }

    static func importer(_ store: LibraryStore, settings: ScholarlySettings = ScholarlySettings()) -> ScholarlyImporter {
        ScholarlyImporter(store: store, client: ScholarlyClient(settings: settings, protocolClasses: [ScholarlyStub.self]))
    }

    @Test("arXiv: сведения и PDF у arXiv, книга на полке с номером и типом; второй раз — уже на полке")
    func importsArXiv() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let id = ArXivID(id: "2401.01234")
        ScholarlyStub.reset([
            ArXivAPI.url(id): try Self.fixture("arxiv-2401.01234.atom"),
            URL(string: "https://arxiv.org/pdf/2401.01234v2")!: Self.pdf("arXiv:2401.01234v2 [cs.CL] 3 Jan 2024"),
        ])
        guard case .added(let record) = try await Self.importer(store).importWork(.arxiv(id)) else {
            Issue.record("книга не добавилась")
            return
        }
        #expect(record.title == "A Synthetic Preprint About Testing")
        #expect(record.authors == ["Alice B. Example", "Ludwig van Beethoven"])
        #expect(record.year == 2024)
        #expect(record.publisher == "arXiv")
        #expect(record.annotation == "We describe a fixture used only in tests.")
        #expect(record.scholarly?.kind == .preprint)
        #expect(record.scholarly?.arxiv == "2401.01234v2")
        #expect(record.scholarlyUpdatedAt != nil)
        #expect(ScholarlyStub.requested.allSatisfy { !$0.contains("unpaywall") })
        #expect(ScholarlyStub.userAgents.allSatisfy { $0 == "MBook/1.0 (e-book reader)" })

        guard case .duplicate(let again) = try await Self.importer(store).importWork(.arxiv(id)) else {
            Issue.record("второй импорт — не «уже на полке»")
            return
        }
        #expect(again.id == record.id)
    }

    @Test("DOI с препринтом: PDF с arXiv без Unpaywall, сведения журнала от Crossref, подпись адресом")
    func importsDOIWithPreprint() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let doi = "10.5555/PhysRevD.76.013009"
        ScholarlyStub.reset([
            Crossref.url(doi: doi): try Self.fixture("crossref-article.json"),
            URL(string: "https://arxiv.org/pdf/0704.0001")!: Self.pdf("doi:10.5555/PhysRevD.76.013009"),
        ])
        let settings = ScholarlySettings(email: "me@example.org", usesUnpaywall: true, signsRequests: true)
        guard case .added(let record) = try await Self.importer(store, settings: settings).importWork(.doi(doi)) else {
            Issue.record("статья не добавилась")
            return
        }
        #expect(record.title == "Neutrino oscillations in matter: a test fixture")
        #expect(record.scholarly?.kind == .article)
        #expect(record.scholarly?.doi == doi)
        #expect(record.scholarly?.container == "Physical Review D")
        #expect(record.scholarly?.people?.count == 3)
        #expect(record.year == 2007)
        // PDF нашёлся без Unpaywall — его и не спрашивали.
        #expect(ScholarlyStub.requested.allSatisfy { !$0.contains("unpaywall") })
        #expect(ScholarlyStub.userAgents.allSatisfy { $0.contains("mailto:me@example.org") })
    }

    @Test("DOI без открытой версии: без адреса Unpaywall не зовётся — запись в «Хочу прочитать»")
    func wishlistsWithoutEmail() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let doi = "10.5555/nauka.2019.1"
        ScholarlyStub.reset([Crossref.url(doi: doi): try Self.fixture("crossref-book-ru.json")])
        // Включён, но без адреса — всё равно нет.
        let outcome = try await Self.importer(store, settings: ScholarlySettings(usesUnpaywall: true)).importWork(.doi(doi))
        guard case .wishlisted(let item, let reason) = outcome else {
            Issue.record("не в «Хочу прочитать»")
            return
        }
        #expect(reason == .unpaywallOff)
        #expect(item.title == "История вопроса")
        #expect(item.link?.absoluteString == "https://doi.org/10.5555/nauka.2019.1")
        #expect(ScholarlyStub.requested == [Crossref.url(doi: doi).absoluteString])
        #expect(await store.wishlist().contains { $0.id == item.id })
        #expect(LinkImportModel.message(for: outcome).contains("Unpaywall"))
    }

    @Test("DOI без открытой версии: с адресом — один запрос к Unpaywall и «открытой версии нет»")
    func wishlistsAfterUnpaywall() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let doi = "10.5555/nauka.2019.1"
        let unpaywall = try #require(Unpaywall.url(doi: doi, email: "me@example.org"))
        ScholarlyStub.reset([
            Crossref.url(doi: doi): try Self.fixture("crossref-book-ru.json"),
            unpaywall: try Self.fixture("unpaywall-closed.json"),
        ])
        let settings = ScholarlySettings(email: "me@example.org", usesUnpaywall: true)
        guard case .wishlisted(_, let reason) = try await Self.importer(store, settings: settings).importWork(.doi(doi)) else {
            Issue.record("не в «Хочу прочитать»")
            return
        }
        #expect(reason == .noOpenVersion)
        #expect(ScholarlyStub.requested.filter { $0.contains("unpaywall") } == [unpaywall.absoluteString])
        // Подписи нет — не разрешали.
        #expect(ScholarlyStub.userAgents.allSatisfy { !$0.contains("mailto") })
    }

    @Test("Неизвестный DOI — ошибка «нет такой работы», в «Хочу прочитать» не попадает")
    func unknownDOI() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        ScholarlyStub.reset([:])
        await #expect(throws: ScholarlySourceError.notFound) { try await Self.importer(store).importWork(.doi("10.5555/none")) }
        #expect(await store.wishlist().isEmpty)
    }

    @Test("Импорт файла: arXiv с первой страницы PDF — в сведениях книги без отметки правки")
    func detectsIdentifierInPDF() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("paper.pdf")
        try Self.pdf("arXiv:2401.01234v2 [cs.CL] 3 Jan 2024").write(to: file)
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        guard case .imported(let record) = try await store.importBook(from: file) else {
            Issue.record("файл не добавился")
            return
        }
        #expect(record.scholarly?.arxiv == "2401.01234v2")
        #expect(record.scholarly?.kind == .preprint)
        #expect(record.scholarlyUpdatedAt == nil)
    }

    @Test("Импорт файла: DOI из списка литературы на второй странице — чужой, статье его не приписать")
    func ignoresCitedDOI() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("short.pdf")
        try Self.pdf(pages: [["A short note without its own DOI.", "Body text."],
                             ["References", "[1] Brown A. Learning. J. Tests. 2019. doi:10.5555/jot.2019.12.3.45"]]).write(to: file)
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        guard case .imported(let record) = try await store.importBook(from: file) else {
            Issue.record("файл не добавился")
            return
        }
        #expect(record.scholarly == nil)
    }

    @Test("Правка сведений — с отметкой времени; правка названия — без; сведения с другого устройства")
    func storeUpdates() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("paper.pdf")
        try Self.pdf("Plain article without identifiers").write(to: file)
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        guard case .imported(var record) = try await store.importBook(from: file) else {
            Issue.record("файл не добавился")
            return
        }
        #expect(record.scholarly == nil)
        record.title = "Новое название"
        try await store.update(record)
        #expect(await store.book(id: record.id)?.scholarlyUpdatedAt == nil)

        record.scholarly = ScholarlyMetadata(kind: .article, doi: " https://doi.org/10.5555/x ", container: "J")
        try await store.update(record)
        let edited = try #require(await store.book(id: record.id))
        #expect(edited.scholarly?.doi == "10.5555/x")
        let stamp = try #require(edited.scholarlyUpdatedAt)

        let remote = SyncedScholarly(metadata: ScholarlyMetadata(kind: .chapter, container: "Book"), year: 1999, publisher: "P",
                                     title: "Чужое", authors: ["B"], updatedAt: stamp.addingTimeInterval(10))
        await store.applySyncedScholarly(bookID: record.id, remote)
        let synced = try #require(await store.book(id: record.id))
        #expect(synced.scholarly?.kind == .chapter)
        #expect(synced.year == 1999)
        // Здесь сведения уже правили — название своё.
        #expect(synced.title == "Новое название")
        #expect(synced.scholarlyUpdatedAt == remote.updatedAt)
    }

    @Test("Список литературы на диске: по ключу вёрстки; «искали и не нашли» — тоже ответ")
    func bibliographyCache() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let id = UUID()
        #expect(await store.cachedBibliography(for: id, key: "a") == nil)
        let bibliography = try #require(BibliographyParser.find(in: [ScholarlyTests.text("chapter-ru-numbered.txt")]))
        await store.saveBibliography(bibliography, for: id, key: "a")
        #expect(await store.cachedBibliography(for: id, key: "a") == .some(bibliography))
        #expect(await store.cachedBibliography(for: id, key: "b") == nil)
        await store.saveBibliography(nil, for: id, key: "b")
        let none = await store.cachedBibliography(for: id, key: "b")
        #expect(none != nil && none! == nil)
    }

    @Test("EPUB 3: DOI из dc:identifier, страницы бумажного издания из nav page-list")
    func epubPageList() throws {
        let document = try EPUBDocument(data: Self.epub(version3: true))
        #expect(document.metadata.doi == "10.5555/epub.2021.3")
        #expect(document.pageList() == [
            EPUBPageTarget(spineIndex: 0, anchor: "p1", label: "1"),
            EPUBPageTarget(spineIndex: 0, anchor: "p2", label: "2"),
            EPUBPageTarget(spineIndex: 1, anchor: nil, label: "iii"),
        ])
        #expect(LibraryStore.detectedScholarly(document) == ScholarlyMetadata(doi: "10.5555/epub.2021.3"))
    }

    @Test("EPUB 2: DOI по opf:scheme, страницы из pageList в NCX")
    func epubNCXPageList() throws {
        let document = try EPUBDocument(data: Self.epub(version3: false))
        #expect(document.metadata.doi == "10.5555/ncx.7")
        #expect(document.pageList() == [
            EPUBPageTarget(spineIndex: 0, anchor: "page5", label: "5"),
            EPUBPageTarget(spineIndex: 1, anchor: "page6", label: "6"),
        ])
    }

    static func epub(version3: Bool) throws -> Data {
        var zip = ZIPWriter()
        zip.add("mimetype", Data("application/epub+zip".utf8))
        zip.add("META-INF/container.xml", Data("""
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """.utf8))
        let identifier = version3
            ? #"<dc:identifier id="uid">urn:uuid:12345678-1234-1234-1234-123456789012</dc:identifier><dc:identifier>doi:10.5555/epub.2021.3</dc:identifier>"#
            : #"<dc:identifier id="uid" opf:scheme="UUID">12345678</dc:identifier><dc:identifier opf:scheme="DOI">10.5555/ncx.7</dc:identifier>"#
        let navItem = version3
            ? #"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#
            : #"<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>"#
        zip.add("OEBPS/content.opf", Data("""
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" xmlns:opf="http://www.idpf.org/2007/opf" version="\(version3 ? "3.0" : "2.0")" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Научная книга</dc:title>
            <dc:creator>Иван Иванов</dc:creator>
            <dc:language>ru</dc:language>
            \(identifier)
          </metadata>
          <manifest>
            \(navItem)
            <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine\(version3 ? "" : #" toc="ncx""#)><itemref idref="c1"/><itemref idref="c2"/></spine>
        </package>
        """.utf8))
        if version3 {
            zip.add("OEBPS/nav.xhtml", Data("""
            <?xml version="1.0"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
            <nav epub:type="toc"><ol><li><a href="ch1.xhtml">Первая</a></li><li><a href="ch2.xhtml">Вторая</a></li></ol></nav>
            <nav epub:type="page-list" hidden=""><ol>
              <li><a href="ch1.xhtml#p1">1</a></li>
              <li><a href="ch1.xhtml#p2">2</a></li>
              <li><a href="ch2.xhtml">iii</a></li>
              <li><a href="missing.xhtml#p9">9</a></li>
            </ol></nav>
            </body></html>
            """.utf8))
        } else {
            zip.add("OEBPS/toc.ncx", Data("""
            <?xml version="1.0"?>
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
              <navMap><navPoint id="n1"><navLabel><text>Первая</text></navLabel><content src="ch1.xhtml"/></navPoint></navMap>
              <pageList>
                <pageTarget id="pg5" type="normal" value="5"><navLabel><text>5</text></navLabel><content src="ch1.xhtml#page5"/></pageTarget>
                <pageTarget id="pg6" type="normal" value="6"><navLabel><text>6</text></navLabel><content src="ch2.xhtml#page6"/></pageTarget>
              </pageList>
            </ncx>
            """.utf8))
        }
        for (name, page) in [("ch1.xhtml", "p1"), ("ch2.xhtml", "page6")] {
            zip.add("OEBPS/\(name)", Data("""
            <?xml version="1.0"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
            <p><span id="\(page)"/>Текст главы со ссылкой [1].</p>
            <p><span id="p2"/>Ещё абзац.</p>
            </body></html>
            """.utf8))
        }
        return zip.finish()
    }

    @MainActor
    @Test("«Книга по ссылке»: DOI и номер arXiv — идентификаторы, а не адреса сайтов")
    func linkImportRecognizesIdentifiers() {
        let store = LibraryStore(root: Self.temporaryRoot())
        #expect(LinkImportModel(store: store, text: "2401.01234").scholarlyID == .arxiv(ArXivID(id: "2401.01234")))
        #expect(LinkImportModel(store: store, text: "https://doi.org/10.5555/x").scholarlyID == .doi("10.5555/x"))
        #expect(LinkImportModel(store: store, text: "10.5555/x").canStart)
        #expect(LinkImportModel(store: store, text: "https://example.org/book.epub").scholarlyID == nil)
        #expect(LinkImportModel(store: store, text: "https://example.org/book.epub").canStart)
    }
}
