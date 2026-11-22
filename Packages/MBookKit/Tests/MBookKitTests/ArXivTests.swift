import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookSharedUI
@testable import MBookUpdates

/// arXiv (ADR-123): HTML-версия статьи книгой, новые версии и выход в журнале, поиск и ленты.
/// Без сети: ответы — фикстурами, сеть подменена `ScholarlyStub`. Вложен в набор импорта:
/// подменная сеть у них общая, и идти они должны по очереди, а не параллельно.
extension ScholarlyImportTests {
    @Suite("arXiv: HTML-версия, версии, поиск, ленты", .serialized)
    struct ArXivTests {
        static let id = ArXivID(id: "2401.01234", version: 2)
        static let image = URL(string: "https://arxiv.org/html/2401.01234v2/x1.png")!
        /// PNG 1×1.
        static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

        static func page() throws -> Data { try ScholarlyTests.fixture("arxiv-2401.01234v2.html") }

        static func paper() throws -> ArXivHTML.Paper {
            try #require(ArXivHTML.parse(html: String(decoding: page(), as: UTF8.self), url: ArXivHTML.url(id)))
        }

        static func chapter(_ data: Data, _ index: Int) throws -> String {
            String(decoding: try ZIPArchive(data: data).data(for: "OEBPS/" + EPUBWriter.chapterPath(index)), as: UTF8.self)
        }

        static func client(_ settings: ScholarlySettings = ScholarlySettings()) -> ScholarlyClient {
            ScholarlyClient(settings: settings, protocolClasses: [ScholarlyStub.self])
        }

        static var session: URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ScholarlyStub.self]
            return URLSession(configuration: configuration)
        }

        // MARK: - HTML-версия

        @Test("Страница LaTeXML: название, авторы до переноса, аннотация, разделы — главами, формулы, картинки, ошибки")
        func parsesPage() throws {
            let paper = try Self.paper()
            #expect(paper.title == "A Synthetic Preprint About Testing")
            #expect(paper.authors == ["Alice B. Example", "Ludwig van Beethoven"])
            #expect(paper.abstract == "We describe a fixture used only in tests.")
            #expect(paper.chapters.map(\.title) == ["1 Introduction", "2 Method", "References", "Appendix A Proofs"])
            #expect(paper.formulas == 4)
            #expect(paper.errors == 1)
            #expect(paper.images == [Self.image])
            #expect(paper.hasBibliography)
            #expect(paper.isUsable)
        }

        @Test("Не страница LaTeXML и короткая заглушка — HTML не годится, импорт возьмёт PDF")
        func rejectsStubs() {
            #expect(ArXivHTML.parse(html: "<html><body><p>HTML is not available for the source.</p></body></html>", url: ArXivHTML.url(Self.id)) == nil)
            let short = """
            <html><body><article class="ltx_document"><h1 class="ltx_title ltx_title_document">T</h1>
            <section class="ltx_section"><h2 class="ltx_title">1 Intro</h2><p class="ltx_p">Conversion failed.</p></section></article></body></html>
            """
            let paper = ArXivHTML.parse(html: short, url: ArXivHTML.url(Self.id))
            #expect(paper != nil)
            #expect(paper?.isUsable == false)
        }

        @Test("EPUB: MathML с номером формулы, сноска EPUB 3, «[1]» текстом, список литературы записями, картинка внутри")
        func buildsEPUB() async throws {
            let paper = try Self.paper()
            let data = ArXivHTML.epub(paper, metadata: .init(id: Self.id, title: "A Synthetic Preprint About Testing",
                                                             authors: ["Alice B. Example", "Ludwig van Beethoven"], date: "2024"),
                                      images: [Self.image: Self.png])
            let opf = String(decoding: try ZIPArchive(data: data).data(for: "OEBPS/content.opf"), as: UTF8.self)
            #expect(opf.contains("doi:10.48550/arXiv.2401.01234"))
            #expect(opf.contains("https://arxiv.org/abs/2401.01234v2"))
            #expect(opf.contains(#"properties="mathml""#))

            let front = try Self.chapter(data, 0)
            #expect(front.contains("<h1>A Synthetic Preprint About Testing</h1>"))
            #expect(front.contains("<h2>Abstract</h2>"))
            #expect(!front.contains("Back to abstract"))

            let intro = try Self.chapter(data, 1)
            #expect(intro.contains(#"<math xmlns="http://www.w3.org/1998/Math/MathML" alttext="x^{2}" display="inline">"#))
            #expect(intro.contains(#"<annotation encoding="application/x-tex">x^{2}</annotation>"#))
            #expect(!intro.contains("S1.p1.m1"))
            #expect(intro.contains("before [1], see also Section 2"))
            #expect(!intro.contains("<cite"))
            #expect(intro.contains(#"xmlns:epub="http://www.idpf.org/2007/ops""#))
            #expect(intro.contains(##"<a epub:type="noteref" href="#fn1"><sup>1</sup></a>"##))
            #expect(intro.contains(#"<aside epub:type="footnote" id="fn1"><p>1. Code at <a href="https://example.org/code">"#))
            #expect(!intro.contains("weirdmacro"))
            #expect(intro.contains("<li><p>first point</p></li>"))
            #expect(!intro.contains("•"))
            #expect(!intro.contains("ltx_"))

            let method = try Self.chapter(data, 2)
            #expect(method.contains(#"<mspace width="2em"/><mtext>(1)</mtext></mrow></math>"#))
            #expect(method.contains("\u{2003}(2)</p>"))
            #expect(method.contains(#"<img src="../images/1.png" alt="Refer to caption"/>"#))
            #expect(method.contains(#"<td colspan="2">Score</td>"#))
            #expect(method.contains("<pre>def f(x):\n    return x &lt; 2</pre>"))
            #expect(method.contains("<h3>2.1 Details</h3>"))
            // Подпись «\textbf{A plot}. Higher is better.»: жирное — только заголовок подписи.
            #expect(method.contains("<b>A plot</b>. Higher is better."))
            #expect(!method.contains("⬇"))

            let references = try Self.chapter(data, 3)
            #expect(references.contains("<h2>References</h2>"))
            #expect(references.contains(#"<p class="bibitem">[1] A. Author and B. Author. An earlier result. <i>arXiv preprint arXiv:2108.07732</i>, 2021.</p>"#))

            // Каждая глава — правильный XML: иначе строгие читалки EPUB её не откроют.
            for index in 0..<5 {
                let parser = XMLParser(data: Data(try Self.chapter(data, index).utf8))
                #expect(parser.parse(), "глава \(index + 1)")
            }
            let (document, _) = try await BookOpener.open(data: data, format: .epub)
            #expect(document.spine.count == 5)
            #expect(document.metadata.doi == "10.48550/arXiv.2401.01234")
        }

        // MARK: - Импорт

        @Test("Импорт arXiv: HTML-версия книгой — EPUB с номером, сведениями arXiv и картинкой; PDF не качается")
        func importsHTML() async throws {
            let root = ScholarlyImportTests.temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = LibraryStore(root: root)
            ScholarlyStub.reset([
                ArXivAPI.url(ArXivID(id: "2401.01234")): try ScholarlyTests.fixture("arxiv-2401.01234.atom"),
                ArXivHTML.url(Self.id): try Self.page(),
                Self.image: Self.png,
            ])
            guard case .added(let record) = try await ScholarlyImporter(store: store, client: Self.client()).importWork(.arxiv(ArXivID(id: "2401.01234"))) else {
                Issue.record("книга не добавилась")
                return
            }
            #expect(record.format == .epub)
            #expect(record.title == "A Synthetic Preprint About Testing")
            #expect(record.scholarly?.arxiv == "2401.01234v2")
            #expect(record.scholarly?.kind == .preprint)
            #expect(ScholarlyStub.requested.contains(Self.image.absoluteString))
            #expect(!ScholarlyStub.requested.contains { $0.contains("/pdf/") })
        }

        @Test("Импорт arXiv: в настройках «PDF» — HTML-версия не спрашивается")
        func importsPDFWhenAsked() async throws {
            let root = ScholarlyImportTests.temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = LibraryStore(root: root)
            ScholarlyStub.reset([
                ArXivAPI.url(ArXivID(id: "2401.01234")): try ScholarlyTests.fixture("arxiv-2401.01234.atom"),
                ArXivHTML.url(Self.id): try Self.page(),
                ArXivID(id: "2401.01234", version: 2).pdfURL: ScholarlyImportTests.pdf("arXiv:2401.01234v2 [cs.CL] 3 Jan 2024"),
            ])
            let settings = ScholarlySettings(arxivFormat: .pdf)
            guard case .added(let record) = try await ScholarlyImporter(store: store, client: Self.client(settings)).importWork(.arxiv(ArXivID(id: "2401.01234"))) else {
                Issue.record("книга не добавилась")
                return
            }
            #expect(record.format == .pdf)
            #expect(!ScholarlyStub.requested.contains { $0.contains("/html/") })
        }

        @Test("Импорт arXiv: HTML-версии нет — PDF, как раньше")
        func fallsBackToPDF() async throws {
            let root = ScholarlyImportTests.temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = LibraryStore(root: root)
            ScholarlyStub.reset([
                ArXivAPI.url(ArXivID(id: "2401.01234")): try ScholarlyTests.fixture("arxiv-2401.01234.atom"),
                ArXivID(id: "2401.01234", version: 2).pdfURL: ScholarlyImportTests.pdf("arXiv:2401.01234v2 [cs.CL] 3 Jan 2024"),
            ])
            guard case .added(let record) = try await ScholarlyImporter(store: store, client: Self.client()).importWork(.arxiv(ArXivID(id: "2401.01234"))) else {
                Issue.record("книга не добавилась")
                return
            }
            #expect(record.format == .pdf)
            #expect(ScholarlyStub.requested.contains(ArXivHTML.url(Self.id).absoluteString))
        }

        // MARK: - Версии

        @Test("Пакетный запрос: номера без версий; в ответе — последние версии, журнал и DOI")
        func batchQuery() throws {
            let url = ArXivAPI.url(ids: [ArXivID(id: "2401.01234"), ArXivID(id: "hep-th/9901001")])
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.first { $0.name == "id_list" }?.value == "2401.01234,hep-th/9901001")
            #expect(items.first { $0.name == "max_results" }?.value == "2")
            let (works, total) = try ArXivAPI.works(try ScholarlyTests.fixture("arxiv-batch.atom"))
            #expect(total == 2)
            #expect(works.map { $0.metadata.arxiv } == ["2401.01234v3", "hep-th/9901001v1"])
            #expect(works[0].metadata.container == "J. Fixtures 12, 34-56 (2024)")
            #expect(works[0].metadata.doi == "10.1000/fixture.2024.42")
            #expect(works[0].metadata.kind == .article)
        }

        static func record(arxiv: String, container: String? = nil, doi: String? = nil) -> BookRecord {
            var record = BookRecord(title: "Paper", authors: [], format: .pdf, fileName: "paper.pdf", fileSize: 1, contentHash: "h", hasCover: false)
            record.scholarly = ScholarlyMetadata(kind: .preprint, doi: doi, arxiv: arxiv, container: container)
            return record
        }

        @Test("Сравнение: новая версия и выход в журнале; без своей версии — только журнал; всё известно — ничего")
        func comparesVersions() throws {
            let work = try ArXivAPI.works(try ScholarlyTests.fixture("arxiv-batch.atom")).works[0]
            let fresh = try #require(ArXivVersionCheck.compare(Self.record(arxiv: "2401.01234v2"), known: ArXivID(id: "2401.01234", version: 2), work: work))
            #expect(fresh.isNewVersion)
            #expect(fresh.latest.string == "2401.01234v3")
            #expect(fresh.publication == "J. Fixtures 12, 34-56 (2024)")

            let unversioned = try #require(ArXivVersionCheck.compare(Self.record(arxiv: "2401.01234"), known: ArXivID(id: "2401.01234"), work: work))
            #expect(!unversioned.isNewVersion)
            #expect(unversioned.publication != nil)

            let known = Self.record(arxiv: "2401.01234v3", container: "J. Fixtures", doi: "10.1000/fixture.2024.42")
            #expect(ArXivVersionCheck.compare(known, known: ArXivID(id: "2401.01234", version: 3), work: work) == nil)
        }

        @Test("Проверка полки: одна пачка на все статьи, журнал — в сведения, новая версия — файлом того же вида")
        func checksShelf() async throws {
            let root = ScholarlyImportTests.temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = LibraryStore(root: root)
            ScholarlyStub.reset([
                ArXivAPI.url(ArXivID(id: "2401.01234")): try ScholarlyTests.fixture("arxiv-2401.01234.atom"),
                ArXivID(id: "2401.01234", version: 2).pdfURL: ScholarlyImportTests.pdf("arXiv:2401.01234v2 [cs.CL] 3 Jan 2024"),
            ])
            let client = Self.client(ScholarlySettings(arxivFormat: .pdf))
            guard case .added(let record) = try await ScholarlyImporter(store: store, client: client).importWork(.arxiv(ArXivID(id: "2401.01234"))) else {
                Issue.record("книга не добавилась")
                return
            }
            ScholarlyStub.reset([
                ArXivAPI.url(ids: [ArXivID(id: "2401.01234")]): try ScholarlyTests.fixture("arxiv-batch.atom"),
                ArXivID(id: "2401.01234", version: 3).pdfURL: ScholarlyImportTests.pdf("arXiv:2401.01234v3 [cs.CL] 20 May 2024"),
            ])
            let check = ArXivVersionCheck(client: client)
            let findings = try #require(await check.check(ArXivVersionCheck.candidates(await store.books())))
            #expect(findings.count == 1)
            #expect(ScholarlyStub.requested.filter { $0.contains("export.arxiv.org") }.count == 1)
            let finding = try #require(findings.first)
            #expect(finding.bookID == record.id)
            #expect(finding.isNewVersion)

            let file = try await check.file(for: finding, format: record.format)
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            #expect(file.pathExtension == "pdf")

            let published = try #require(await store.notePublication(finding.work, bookID: record.id))
            #expect(published.scholarly?.container == "J. Fixtures 12, 34-56 (2024)")
            #expect(published.scholarly?.doi == "10.1000/fixture.2024.42")
            #expect(published.scholarly?.kind == .article)
            #expect(published.scholarly?.arxiv == "2401.01234v2")
            #expect(published.title == record.title)

            await store.setArXivVersion(finding.latest, bookID: record.id)
            #expect(await store.book(id: record.id)?.scholarly?.arxiv == "2401.01234v3")

            let update = BookUpdate(bookID: record.id, title: record.title, file: file, addedChapters: 0, arxiv: finding.latest)
            #expect(update.summary(russian: true) == "версия v3 на arXiv")
        }

        // MARK: - Поиск

        @Test("Запрос поиска: слова, фразы, рубрика (архив целиком), автор; плюс не становится пробелом")
        func buildsQuery() throws {
            #expect(ArXivQuery(text: "mixture of experts").expression == "all:mixture AND all:of AND all:experts")
            let query = ArXivQuery(text: "«sparse attention» c++", category: "math", author: "van Dam")
            #expect(query.expression == #"all:"sparse attention" AND all:c++ AND cat:math.* AND au:"van Dam""#)
            #expect(query.title == "arXiv: math — van Dam — «sparse attention» c++")
            #expect(ArXivQuery(category: "cs.LG").expression == "cat:cs.LG")
            #expect(ArXivQuery(text: "  AND ( ) ").expression == nil)
            let url = try #require(ArXivAPI.searchURL(query, start: 25, count: 25))
            #expect(url.host() == "export.arxiv.org")
            #expect(url.absoluteString.contains("c%2B%2B"))
            #expect(url.absoluteString.contains("sortBy=relevance"))
            #expect(url.absoluteString.contains("start=25"))
            #expect(ArXivAPI.searchURL(ArXivQuery()) == nil)
        }

        @Test("Поиск: выдача и сколько всего нашлось")
        func searches() async throws {
            let query = ArXivQuery(text: "fixture")
            ScholarlyStub.reset([try #require(ArXivAPI.searchURL(query)): try ScholarlyTests.fixture("arxiv-batch.atom")])
            let page = try await Self.client().search(query)
            #expect(page.total == 2)
            #expect(page.works.map(\.title) == ["A Synthetic Preprint About Testing", "An Old Style Number"])
        }

        // MARK: - Ленты

        @Test("Ленты arXiv: запись — по номеру без версии, и из Atom API, и из RSS arXiv; чужая запись — как была")
        func normalizesItems() {
            let api = SyndicationItem(id: "http://arxiv.org/abs/2401.01234v2", title: "A", link: URL(string: "http://arxiv.org/abs/2401.01234v2"))
            #expect(ArticleFeedService.normalized(api).id == "arxiv:2401.01234")
            let rss = SyndicationItem(id: "oai:arXiv.org:2401.01234v1", title: "A", link: URL(string: "https://arxiv.org/abs/2401.01234"))
            #expect(ArticleFeedService.normalized(rss).id == "arxiv:2401.01234")
            let blog = SyndicationItem(id: "post-1", title: "B", link: URL(string: "https://example.org/post"))
            #expect(ArticleFeedService.normalized(blog).id == "post-1")
        }

        static func service(_ root: URL, store: LibraryStore) -> ArticleFeedService {
            let defaults = UserDefaults(suiteName: "arxiv-feeds-\(UUID().uuidString)")!
            return ArticleFeedService(store: store, root: root, session: Self.session, defaults: defaults, scholarly: Self.client())
        }

        static func feedURL(_ query: ArXivQuery) throws -> URL {
            var sorted = query
            sorted.sort = .submittedDate
            return try #require(ArXivAPI.searchURL(sorted, count: 50))
        }

        @Test("Подписка на запрос arXiv по статье: работа — на полку научным импортом; новая версия той же статьи второй раз не ложится")
        func subscribesPerArticle() async throws {
            let root = ScholarlyImportTests.temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = LibraryStore(root: root)
            let service = Self.service(root, store: store)
            let query = ArXivQuery(category: "cs.CL")
            ScholarlyStub.reset([
                try Self.feedURL(query): try ScholarlyTests.fixture("arxiv-2401.01234.atom"),
                ArXivAPI.url(ArXivID(id: "2401.01234")): try ScholarlyTests.fixture("arxiv-2401.01234.atom"),
                ArXivHTML.url(Self.id): try Self.page(),
                Self.image: Self.png,
            ])
            let feed = try await service.subscribe(arXiv: query, mode: .perArticle)
            #expect(feed.title == "arXiv: cs.CL")
            #expect(feed.fullText == .feedOnly)
            #expect(feed.knownIDs == ["arxiv:2401.01234"])
            let books = await store.books()
            #expect(books.count == 1)
            #expect(books.first?.format == .epub)
            #expect(books.first?.feedID == feed.id)
            #expect(books.first?.isArticle != true)
            #expect(feed.nextCheckAt.map { $0.timeIntervalSince(feed.checkedAt ?? .distantPast) } == ArticleFeedService.arxivFeedInterval)

            // Та же статья в версии v3 и новая, которой нет в открытом доступе (→ «Хочу прочитать»).
            ScholarlyStub.reset([
                try Self.feedURL(query): try ScholarlyTests.fixture("arxiv-batch.atom"),
                ArXivAPI.url(ArXivID(id: "hep-th/9901001")): try ScholarlyTests.fixture("arxiv-hep-th-9901001.atom"),
            ])
            await service.refresh(force: true)
            #expect(await store.books().count == 1)
            let refreshed = try #require(await service.feeds.feed(for: try Self.feedURL(query)))
            #expect(refreshed.knownIDs.contains("arxiv:hep-th/9901001"))
            #expect(!ScholarlyStub.requested.contains { $0.contains("2401.01234") })
        }

        @Test("Подписка на запрос arXiv выпуском: аннотация из ленты, страница статьи не запрашивается")
        func subscribesDigest() async throws {
            let root = ScholarlyImportTests.temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = LibraryStore(root: root)
            let service = Self.service(root, store: store)
            let query = ArXivQuery(text: "fixture")
            ScholarlyStub.reset([try Self.feedURL(query): try ScholarlyTests.fixture("arxiv-2401.01234.atom")])
            let now = ISO8601DateFormatter().date(from: "2024-01-05T12:00:00Z")!
            let feed = try await service.subscribe(arXiv: query, mode: .digest, now: now)
            #expect(feed.pending.count == 1)
            #expect(feed.pending.first?.title == "A Synthetic Preprint About Testing")
            #expect(ScholarlyStub.requested.count == 1)
        }
    }
}
