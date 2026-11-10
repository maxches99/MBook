import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary

/// Научный режим (ADR-118): идентификаторы, ответы Crossref, arXiv и Unpaywall, список
/// литературы и ссылки на него, форматы ссылок, RIS и экспорт, печатные страницы. Без сети:
/// ответы — фикстурами.
@Suite("Научный режим: разбор и форматы")
struct ScholarlyTests {
    static let directory = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/Scholarly")

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    static func text(_ name: String) throws -> String {
        String(decoding: try fixture(name), as: UTF8.self)
    }

    /// 8 ноября 2026 года — «дата обращения» в ссылках на электронные ресурсы.
    static let accessed = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 8, hour: 12))!

    // MARK: - Идентификаторы

    @Test("DOI: голый, с приставкой, ссылкой doi.org, с точкой в конце предложения, старый SICI")
    func parsesDOI() {
        #expect(ScholarlyID.parse("10.1000/xyz123") == .doi("10.1000/xyz123"))
        #expect(ScholarlyID.parse("  doi:10.1000/XYZ  ") == .doi("10.1000/XYZ"))
        #expect(ScholarlyID.parse("DOI 10.1000/abc.") == .doi("10.1000/abc"))
        #expect(ScholarlyID.parse("https://doi.org/10.1000/xyz123") == .doi("10.1000/xyz123"))
        #expect(ScholarlyID.parse("http://dx.doi.org/10.1000/xyz123") == .doi("10.1000/xyz123"))
        #expect(ScholarlyID.parse("https://doi.org/10.1000%2Fencoded") == .doi("10.1000/encoded"))
        let sici = "10.1002/(SICI)1097-4571(199806)49:8<693::AID-ASI4>3.0.CO;2-0"
        #expect(ScholarlyID.parse(sici) == .doi(sici))
        #expect(ScholarlyID.parse("https://doi.org/" + sici) == .doi(sici))
        // DOI препринта arXiv — это arXiv.
        #expect(ScholarlyID.parse("10.48550/arXiv.2401.01234") == .arxiv(ArXivID(id: "2401.01234")))
        #expect(ScholarlyID.doiKey("10.1000/ABC") == ScholarlyID.doiKey("10.1000/abc"))
    }

    @Test("arXiv: новый и старый номер, версия, ссылки abs и pdf")
    func parsesArXiv() {
        #expect(ScholarlyID.parse("2401.01234") == .arxiv(ArXivID(id: "2401.01234")))
        #expect(ScholarlyID.parse("arXiv:2401.01234v2") == .arxiv(ArXivID(id: "2401.01234", version: 2)))
        #expect(ScholarlyID.parse("https://arxiv.org/abs/2401.01234") == .arxiv(ArXivID(id: "2401.01234")))
        #expect(ScholarlyID.parse("arxiv.org/pdf/2401.01234v3.pdf") == .arxiv(ArXivID(id: "2401.01234", version: 3)))
        #expect(ScholarlyID.parse("https://export.arxiv.org/abs/hep-th/9901001") == .arxiv(ArXivID(id: "hep-th/9901001")))
        #expect(ScholarlyID.parse("hep-th/9901001") == .arxiv(ArXivID(id: "hep-th/9901001")))
        #expect(ScholarlyID.parse("math.gt/0309136v1") == .arxiv(ArXivID(id: "math.GT/0309136", version: 1)))
        #expect(ScholarlyID.parse("0704.0001") == .arxiv(ArXivID(id: "0704.0001")))

        let id = ArXivID(id: "2401.01234", version: 2)
        #expect(id.year == 2024)
        #expect(id.pdfURL.absoluteString == "https://arxiv.org/pdf/2401.01234v2")
        #expect(id.absURL.absoluteString == "https://arxiv.org/abs/2401.01234v2")
        #expect(id.doi == "10.48550/arXiv.2401.01234")
        #expect(ArXivID(id: "hep-th/9901001").year == 1999)
        #expect(ArXivID(id: "hep-th/9901001").archive == "hep-th")
        #expect(ArXivID(id: "math.GT/0309136").archive == "math")
    }

    @Test("Не идентификаторы: обычные адреса, неверные месяцы и длины номеров, чужие архивы")
    func rejectsNonIdentifiers() {
        #expect(ScholarlyID.parse("https://example.org/10.1000/xyz") == nil)
        #expect(ScholarlyID.parse("https://link.example.com/article/10.1007/s123") == nil)
        #expect(ScholarlyID.parse("1234.5678") == nil)  // месяц 34
        #expect(ScholarlyID.parse("0612.1234") == nil)  // новые номера — с апреля 2007-го
        #expect(ScholarlyID.parse("1501.1234") == nil)  // с 2015-го — пять цифр
        #expect(ScholarlyID.parse("1401.12345") == nil)  // до 2015-го — четыре
        #expect(ScholarlyID.parse("foo/9901001") == nil)
        #expect(ScholarlyID.parse("книга") == nil)
        #expect(ScholarlyID.parse("") == nil)
    }

    @Test("Идентификаторы в тексте: по порядку, без повторов, голые числа — не arXiv")
    func findsInText() {
        let text = "См. doi:10.1000/a1, также https://doi.org/10.1000/b2. Препринт arXiv:2401.01234 и 1234.5678; снова 10.1000/A1."
        #expect(ScholarlyID.find(in: text) == [.doi("10.1000/a1"), .doi("10.1000/b2"), .arxiv(ArXivID(id: "2401.01234"))])
        #expect(ScholarlyID.urls(in: "Текст https://example.org/page). Конец").map(\.absoluteString) == ["https://example.org/page"])
    }

    // MARK: - Crossref, arXiv, Unpaywall

    @Test("Crossref: статья — авторы с организацией, журнал, том, страницы, год печати, аннотация без JATS, препринт")
    func crossrefArticle() throws {
        let work = try Crossref.parse(Self.fixture("crossref-article.json"))
        #expect(work.title == "Neutrino oscillations in matter: a test fixture")
        #expect(work.authors.map(\.family) == ["Smith", "van der Waals", "CMS Collaboration"])
        #expect(work.authors[0].given == "Jane A.")
        #expect(work.authors[2].literal == true)
        #expect(work.authorLine == ["Jane A. Smith", "Johannes van der Waals", "CMS Collaboration"])
        #expect(work.year == 2007)
        #expect(work.publisher == "Example Physical Society")
        #expect(work.language == "en")
        #expect(work.abstract == "We study a synthetic problem & its solution.\nSecond paragraph.")
        #expect(work.preprint == ArXivID(id: "0704.0001"))
        #expect(work.subjects == ["Nuclear and High Energy Physics"])
        let metadata = work.metadata
        #expect(metadata.kind == .article)
        #expect(metadata.doi == "10.5555/PhysRevD.76.013009")
        #expect(metadata.container == "Physical Review D")
        #expect(metadata.volume == "76")
        #expect(metadata.issue == "1")
        #expect(metadata.pages == "013009–013020")
        #expect(metadata.issn == "1550-7998")
        #expect(Crossref.url(doi: "10.1000/a b").absoluteString == "https://api.crossref.org/works/10.1000/a%20b")
    }

    @Test("Crossref: монография — без «журнала», город, ISBN; неизвестный DOI — «не найдено»")
    func crossrefBook() throws {
        let work = try Crossref.parse(Self.fixture("crossref-book-ru.json"))
        #expect(work.metadata.kind == .book)
        #expect(work.metadata.container == nil)
        #expect(work.metadata.place == "М.")
        #expect(work.isbn == "9785020400009")
        #expect(work.year == 2019)
        #expect(work.authors.first?.initials == "И. П.")
        #expect(throws: ScholarlySourceError.notFound) { try Crossref.parse(Data("Resource not found.".utf8)) }
        #expect(throws: ScholarlySourceError.malformed) { try Crossref.parse(Data("{\"status\":\"ok\"}".utf8)) }
    }

    @Test("arXiv: препринт — название в одну строку, авторы с частицами, PDF по https, разделы")
    func arxivPreprint() throws {
        let work = try ArXivAPI.parse(Self.fixture("arxiv-2401.01234.atom"))
        #expect(work.title == "A Synthetic Preprint About Testing")
        #expect(work.authors.map(\.family) == ["Example", "van Beethoven"])
        #expect(work.authors[0].given == "Alice B.")
        #expect(work.abstract == "We describe a fixture used only in tests.")
        #expect(work.year == 2024)
        #expect(work.publisher == "arXiv")
        #expect(work.pdfURL?.absoluteString == "https://arxiv.org/pdf/2401.01234v2")
        #expect(work.subjects == ["cs.CL", "cs.AI"])
        #expect(work.metadata.kind == .preprint)
        #expect(work.metadata.arxiv == "2401.01234v2")
        #expect(work.metadata.url?.absoluteString == "https://arxiv.org/abs/2401.01234v2")
        #expect(ArXivAPI.url(ArXivID(id: "2401.01234")).absoluteString
            == "https://export.arxiv.org/api/query?id_list=2401.01234&max_results=1")
    }

    @Test("arXiv: старый номер с журналом и DOI; ошибка и пустая лента — «не найдено»")
    func arxivOldStyleAndErrors() throws {
        let work = try ArXivAPI.parse(Self.fixture("arxiv-hep-th-9901001.atom"))
        #expect(work.metadata.kind == .article)
        #expect(work.metadata.container == "Fixture Journal 12 (1999) 34-56")
        #expect(work.metadata.doi == "10.5555/oldstyle.1999.001")
        #expect(work.metadata.arxiv == "hep-th/9901001v1")
        #expect(work.year == 1999)
        #expect(work.authors.first?.family == "Petrov")
        #expect(work.publisher == nil)
        #expect(throws: ScholarlySourceError.notFound) { try ArXivAPI.parse(Self.fixture("arxiv-error.atom")) }
        let empty = Data(#"<?xml version="1.0"?><feed xmlns="http://www.w3.org/2005/Atom"><title>empty</title></feed>"#.utf8)
        #expect(throws: ScholarlySourceError.notFound) { try ArXivAPI.parse(empty) }
    }

    @Test("Unpaywall: PDF — из любого открытого места; закрытая статья — nil; без адреса — ни запроса")
    func unpaywall() throws {
        let open = try #require(try Unpaywall.parse(Self.fixture("unpaywall-oa.json")))
        #expect(open.pdfURL?.absoluteString == "https://mirror.example.org/files/42.pdf")
        #expect(open.version == "submittedVersion")
        #expect(open.license == "cc-by")
        #expect(try Unpaywall.parse(Self.fixture("unpaywall-closed.json")) == nil)
        #expect(Unpaywall.url(doi: "10.1000/x", email: "") == nil)
        #expect(Unpaywall.url(doi: "10.1000/x", email: "не адрес") == nil)
        #expect(Unpaywall.url(doi: "10.1000/x", email: "me@example.org")?.absoluteString
            == "https://api.unpaywall.org/v2/10.1000/x?email=me@example.org")
    }

    // MARK: - Настройки и план импорта

    @Test("Настройки: Unpaywall и подпись запросов — только с адресом и только если включены")
    func settings() {
        var settings = ScholarlySettings()
        #expect(settings.unpaywallEmail == nil)
        #expect(settings.userAgent == "MBook/1.0 (e-book reader)")
        settings.email = "me@example.org"
        #expect(settings.unpaywallEmail == nil)
        #expect(settings.contact == nil)
        settings.usesUnpaywall = true
        settings.signsRequests = true
        #expect(settings.unpaywallEmail == "me@example.org")
        #expect(settings.userAgent == "MBook/1.0 (e-book reader; mailto:me@example.org)")
        settings.email = "me@"
        #expect(settings.unpaywallEmail == nil)
        #expect(!settings.userAgent.contains("mailto"))

        let defaults = UserDefaults(suiteName: "scholarly-\(UUID().uuidString)")!
        ScholarlySettings(email: " me@example.org ", usesUnpaywall: true, signsRequests: false, style: .apa7).save(defaults)
        let loaded = ScholarlySettings.load(defaults)
        #expect(loaded.email == "me@example.org")
        #expect(loaded.usesUnpaywall)
        #expect(!loaded.signsRequests)
        #expect(loaded.style == .apa7)
        #expect(ScholarlySettings.load(UserDefaults(suiteName: "scholarly-\(UUID().uuidString)")!).style == .gost2008)
    }

    @Test("Откуда PDF: arXiv — свой; DOI — открытая версия, иначе препринт, иначе неоткуда")
    func pdfSource() throws {
        let preprint = try ArXivAPI.parse(Self.fixture("arxiv-2401.01234.atom"))
        #expect(ScholarlyImporter.pdfURL(for: .arxiv(ArXivID(id: "2401.01234")), work: preprint, openAccess: nil)?.absoluteString
            == "https://arxiv.org/pdf/2401.01234v2")
        let article = try Crossref.parse(Self.fixture("crossref-article.json"))
        let doi = ScholarlyID.doi("10.5555/PhysRevD.76.013009")
        #expect(ScholarlyImporter.pdfURL(for: doi, work: article, openAccess: nil)?.absoluteString == "https://arxiv.org/pdf/0704.0001")
        let open = Unpaywall.OpenAccess(pdfURL: URL(string: "https://oa.example.org/a.pdf"))
        #expect(ScholarlyImporter.pdfURL(for: doi, work: article, openAccess: open)?.absoluteString == "https://oa.example.org/a.pdf")
        let book = try Crossref.parse(Self.fixture("crossref-book-ru.json"))
        #expect(ScholarlyImporter.pdfURL(for: .doi("10.5555/nauka.2019.1"), work: book, openAccess: nil) == nil)
    }

    @Test("«Хочу прочитать» без открытой версии: название, авторы, doi.org, DOI в заметке, один id на DOI")
    func wishlistItem() throws {
        let book = try Crossref.parse(Self.fixture("crossref-book-ru.json"))
        let item = ScholarlyImporter.wishlistItem(for: .doi("10.5555/nauka.2019.1"), work: book, landing: nil)
        #expect(item.title == "История вопроса")
        #expect(item.authors == ["Иван Петрович Иванов", "Пётр Сидоров"])
        #expect(item.isbn == "9785020400009")
        #expect(item.link?.absoluteString == "https://doi.org/10.5555/nauka.2019.1")
        #expect(item.note == "DOI: 10.5555/nauka.2019.1. 2019")
        let again = ScholarlyImporter.wishlistItem(for: .doi("10.5555/NAUKA.2019.1"), work: book, landing: URL(string: "https://oa.example.org"))
        #expect(again.id == item.id)
        #expect(again.link?.absoluteString == "https://oa.example.org")
    }

    @Test("Запрос: User-Agent с адресом — только с разрешения")
    func requestHeaders() {
        let url = URL(string: "https://api.crossref.org/works/10.1000/x")!
        let anonymous = ScholarlyClient(settings: ScholarlySettings(email: "me@example.org")).request(url, accept: "application/json")
        #expect(anonymous.value(forHTTPHeaderField: "User-Agent") == "MBook/1.0 (e-book reader)")
        #expect(anonymous.timeoutInterval == 15)
        let signed = ScholarlyClient(settings: ScholarlySettings(email: "me@example.org", signsRequests: true)).request(url, accept: "application/json")
        #expect(signed.value(forHTTPHeaderField: "User-Agent")?.contains("mailto:me@example.org") == true)
        #expect(signed.value(forHTTPHeaderField: "Accept") == "application/json")
    }

    // MARK: - Список литературы

    @Test("Заголовки раздела: с номером, двоеточием, заглавными; длинная строка — не заголовок")
    func headings() {
        for heading in ["References", "7. References", "Список литературы:", "БИБЛИОГРАФИЧЕСКИЙ СПИСОК", "Literature Cited",
                        "VII. Литература", "Список использованных источников"] {
            #expect(BibliographyParser.isHeading(heading), "\(heading)")
        }
        #expect(!BibliographyParser.isHeading("References to the past are many in this sentence"))
        #expect(!BibliographyParser.isHeading("Литературная жизнь"))
    }

    @Test("Нумерованный список в главе: записи с DOI, arXiv и адресом; приложение после — не список")
    func numberedChapter() throws {
        let text = try Self.text("chapter-ru-numbered.txt")
        let bibliography = try #require(BibliographyParser.find(in: ["Глава 1\nТекст без списка.", text]))
        #expect(bibliography.style == .numbered)
        #expect(bibliography.heading == "Список литературы")
        #expect(bibliography.startText == 1)
        #expect(bibliography.entries.map(\.number) == [1, 2, 3, 4])
        let first = bibliography.entries[0]
        #expect(first.firstAuthor == "Иванов")
        #expect(first.year == 2019)
        #expect(first.text == "Иванов И. И. История вопроса. М. : Наука, 2019. 240 с.")
        #expect(bibliography.entries[1].doi == "10.5555/vn.2020.5.2.10")
        #expect(bibliography.entries[1].year == 2020)
        #expect(bibliography.entries[2].arxiv == "0704.0001")
        #expect(bibliography.entries[3].url?.absoluteString == "https://example.org/kuznetsov")
        #expect(bibliography.entries[1].openTarget == "doi:10.5555/vn.2020.5.2.10")
        #expect(bibliography.entries[2].openTarget == "arXiv:0704.0001")
        #expect(bibliography.entries[3].openTarget == "https://example.org/kuznetsov")
        #expect(bibliography.entries[0].openTarget == nil)
        #expect(bibliography.entries[0].label == "[1]")
    }

    @Test("Нумерованные ссылки: диапазон, страница, ссылка в никуда, год в скобках")
    func numberedMarkers() throws {
        let text = try Self.text("chapter-ru-numbered.txt")
        let bibliography = try #require(BibliographyParser.find(in: [text]))
        let markers = CitationMarkers.markers(in: text)
        let ns = text as NSString
        #expect(markers.map { ns.substring(with: $0.range) }.prefix(4) == ["[1, 3–4]", "[2, с. 45]", "[7]", "[2019]"])
        #expect(markers[0].refs == [.number(1), .number(3), .number(4)])
        #expect(bibliography.entries(for: markers[0]).map(\.number) == [1, 3, 4])
        #expect(markers[1].locator == "с. 45")
        #expect(bibliography.entries(for: markers[1]).map(\.number) == [2])
        #expect(bibliography.entries(for: markers[2]).isEmpty)
        #expect(bibliography.entries(for: markers[3]).isEmpty)
        // Тап внутрь «[1, 3–4]» — та же ссылка.
        let inside = ns.range(of: "3–4").location
        #expect(CitationMarkers.marker(at: inside, in: text)?.range == markers[0].range)
        #expect(CitationMarkers.marker(at: ns.range(of: "задача").location, in: text) == nil)
    }

    /// Страницы PDF из фикстуры: конец страницы — строка с её номером («12», «13»).
    static func pages() throws -> [String] {
        var pages: [String] = [""]
        for line in try text("pages-en-author-year.txt").components(separatedBy: "\n") {
            pages[pages.count - 1] += (pages[pages.count - 1].isEmpty ? "" : "\n") + line
            if line == "12" || line == "13" { pages.append("") }
        }
        return pages
    }

    @Test("Автор — год на страницах PDF: перенесённые строки склеены, журнал на новой строке — не запись")
    func authorYearPages() throws {
        let pages = try Self.pages()
        #expect(pages.count == 3)
        let bibliography = try #require(BibliographyParser.find(in: pages, continues: true))
        #expect(bibliography.style == .authorYear)
        #expect(bibliography.heading == "References")
        #expect(bibliography.startText == 1)
        #expect(bibliography.entries.map(\.firstAuthor) == ["Brown", "Garcia", "Müller", "Smith", "Smith"])
        #expect(bibliography.entries[0].text
            == "Brown, A., & Lee, K. (2019). Learning from fixtures. Journal of Tests, 12(3), 45–67. https://doi.org/10.5555/jot.2019.12.3.45")
        #expect(bibliography.entries[0].doi == "10.5555/jot.2019.12.3.45")
        #expect(bibliography.entries[0].url == nil)
        #expect(bibliography.entries[1].text.hasSuffix("In Proceedings of the Fixture Conference (pp. 1–10)."))
        #expect(bibliography.entries[2].arxiv == "2101.00001")
        #expect(bibliography.entries[3].yearSuffix == "a")
        #expect(bibliography.entries[3].text.hasSuffix("First paper of the year. Fixture Letters, 5, 1–9."))
        #expect(bibliography.entries[4].url?.absoluteString == "https://example.org/smith-2020b")
        #expect(!bibliography.entries.contains { $0.text.contains("appendix") })
        #expect(bibliography.entries[3].label == "Smith, 2020a")
    }

    @Test("Ссылки «автор — год»: несколько в скобках, «et al.», буква года, фамилия перед скобкой, страница")
    func authorYearMarkers() throws {
        let pages = try Self.pages()
        let bibliography = try #require(BibliographyParser.find(in: pages, continues: true))
        let text = pages[0]
        let ns = text as NSString
        let markers = CitationMarkers.markers(in: text)
        func entries(_ snippet: String) -> [String?] {
            let location = ns.range(of: snippet).location
            guard let marker = markers.first(where: { NSLocationInRange(location, $0.range) }) else { return ["нет ссылки"] }
            return bibliography.entries(for: marker).map { "\($0.firstAuthor ?? "")\($0.year.map(String.init) ?? "")\($0.yearSuffix ?? "")" }
        }
        #expect(entries("Smith et al., 2020a") == ["Smith2020a", "Brown2019"])
        #expect(entries("Garcia (2018)") == ["Garcia2018"])
        #expect(entries("Müller and Schmidt") == ["Müller2021"])
        #expect(entries("Smith et al., 2020b") == ["Smith2020b"])
        #expect(entries("Nobody, 2005") == [])
        #expect(entries("(2017)") == ["нет ссылки"])
        let mueller = try #require(markers.first { ns.substring(with: $0.range).hasPrefix("Müller") })
        #expect(mueller.locator == "p. 12")
        #expect(ns.substring(with: mueller.range) == "Müller and Schmidt (2021, p. 12)")
    }

    @Test("Ссылки в строке вёрстки: мягкие переносы не мешают, диапазон — в исходной строке")
    func softHyphens() {
        let text = "Как писал (Ива\u{AD}нов, 2019, с. 5), и [Пет\u{AD}ров, 2020]."
        let markers = CitationMarkers.markers(in: text)
        #expect(markers.count == 2)
        #expect(markers[0].refs == [.author(surname: "Иванов", year: 2019, suffix: nil)])
        #expect(markers[0].locator == "с. 5")
        #expect((text as NSString).substring(with: markers[0].range) == "(Ива\u{AD}нов, 2019, с. 5)")
        #expect(markers[1].refs == [.author(surname: "Петров", year: 2020, suffix: nil)])
    }

    @Test("«——» в начале записи — те же авторы; буква года без букв в записях — по порядку")
    func sameAuthorsDash() {
        let (style, entries) = BibliographyParser.split(["Smith, J. (2019). First.", "——. (2019). Second.", "Doe, R. (2020). Third."])
        #expect(style == .authorYear)
        #expect(entries.count == 3)
        #expect(entries[1].firstAuthor == "Smith")
        #expect(entries[1].authorsKey == entries[0].authorsKey)
        let bibliography = Bibliography(style: style, heading: "References", entries: entries, startText: 0)
        let marker = CitationMarker(range: NSRange(location: 0, length: 1), refs: [.author(surname: "Smith", year: 2019, suffix: "b")])
        #expect(bibliography.entries(for: marker).map(\.id) == [1])
    }

    // MARK: - Ссылки на источник

    static let article = CitationSource(
        kind: .article, title: "Метод решения",
        authors: [PersonName(family: "Петров", given: "Пётр Петрович"), PersonName(family: "Сидоров", given: "Сидор Сидорович")],
        container: "Вопросы науки", year: 2020, volume: "5", issue: "2", pages: "10-20", doi: "10.5555/vn.2020.5.2.10", language: "ru"
    )

    @Test("ГОСТ Р 7.0.5–2008 и 7.0.100–2018: статья в журнале")
    func gostArticle() {
        #expect(CitationFormatter.reference(Self.article, style: .gost2008, accessed: Self.accessed)
            == "Петров П. П. Метод решения / П. П. Петров, С. С. Сидоров // Вопросы науки. 2020. Т. 5, № 2. С. 10–20. DOI: 10.5555/vn.2020.5.2.10.")
        #expect(CitationFormatter.reference(Self.article, style: .gost2018, accessed: Self.accessed)
            == "Петров, П. П. Метод решения / П. П. Петров, С. С. Сидоров. – Текст : непосредственный // Вопросы науки. – 2020. – Т. 5, № 2. – С. 10–20. – DOI 10.5555/vn.2020.5.2.10.")
        // Цитируемая страница вместо диапазона статьи.
        #expect(CitationFormatter.reference(Self.article, style: .gost2008, page: "12", accessed: Self.accessed)
            .contains("Т. 5, № 2. С. 12. DOI"))
    }

    @Test("ГОСТ: книга с городом и издательством, четыре автора, латиница, препринт с URL и датой обращения")
    func gostBooksAndPreprints() {
        let book = CitationSource(kind: .book, title: "История вопроса", authors: [PersonName(family: "Иванов", given: "Иван Петрович")],
                                  publisher: "Наука", place: "М.", year: 2019, isbn: "9785020400009", language: "ru")
        #expect(CitationFormatter.reference(book, style: .gost2008, page: "45") == "Иванов И. П. История вопроса. М. : Наука, 2019. С. 45.")
        #expect(CitationFormatter.reference(book, style: .gost2018)
            == "Иванов, И. П. История вопроса / И. П. Иванов. – М. : Наука, 2019. – ISBN 9785020400009. – Текст : непосредственный.")

        let four = CitationSource(kind: .book, title: "A Book", authors: ["A", "B", "C", "D"].map { PersonName(family: "Author\($0)", given: "X") },
                                  publisher: "Fixture Press", place: "New York", year: 2010)
        let gost = CitationFormatter.reference(four, style: .gost2008)
        #expect(gost == "A Book / X. AuthorA, X. AuthorB, X. AuthorC [et al.]. New York : Fixture Press, 2010.")
        #expect(CitationFormatter.reference(four, style: .gost2018).hasPrefix("A Book / X. AuthorA, X. AuthorB, X. AuthorC, X. AuthorD. – "))

        let preprint = CitationSource(kind: .preprint, title: "A Synthetic Preprint", authors: [PersonName(family: "Example", given: "Alice B.")],
                                      year: 2024, arxiv: ArXivID(id: "2401.01234"))
        #expect(CitationFormatter.reference(preprint, style: .gost2008, accessed: Self.accessed)
            == "Example A. B. A Synthetic Preprint [Электронный ресурс] // arXiv. 2024. arXiv:2401.01234. URL: https://arxiv.org/abs/2401.01234 (дата обращения: 08.11.2026).")
        #expect(CitationFormatter.reference(preprint, style: .gost2018, accessed: Self.accessed)
            == "Example, A. B. A Synthetic Preprint / A. B. Example. – Текст : электронный // arXiv. – 2024. – arXiv:2401.01234. – URL: https://arxiv.org/abs/2401.01234 (дата обращения: 08.11.2026).")
    }

    @Test("APA 7: статья, глава с редакторами, препринт; ссылка в тексте по-русски и по-английски")
    func apa() {
        #expect(CitationFormatter.apa(Self.article)
            == "Петров, П. П., & Сидоров, С. С. (2020). Метод решения. Вопросы науки, 5(2), 10–20. https://doi.org/10.5555/vn.2020.5.2.10")
        #expect(CitationFormatter.apaInText(Self.article, page: "12") == "(Петров и Сидоров, 2020, с. 12)")
        let chapter = CitationSource(kind: .chapter, title: "On fixtures", authors: [PersonName(family: "Doe", given: "Richard")],
                                     editors: [PersonName(family: "Roe", given: "Paula"), PersonName(family: "Poe", given: "Edgar A.")],
                                     container: "Testing Handbook", publisher: "Fixture Press", year: 2021, pages: "5-17")
        #expect(CitationFormatter.apa(chapter) == "Doe, R. (2021). On fixtures. In P. Roe & E. A. Poe (Eds.), Testing Handbook (pp. 5–17). Fixture Press.")
        #expect(CitationFormatter.apaInText(chapter, page: nil) == "(Doe, 2021)")
        let preprint = CitationSource(kind: .preprint, title: "A Synthetic Preprint",
                                      authors: [PersonName(family: "Example", given: "Alice"), PersonName(family: "Other", given: "Bob"),
                                                PersonName(family: "Third", given: "Carol")],
                                      year: 2024, arxiv: ArXivID(id: "2401.01234"))
        #expect(CitationFormatter.apa(preprint)
            == "Example, A., Other, B., & Third, C. (2024). A Synthetic Preprint (arXiv:2401.01234). arXiv. https://doi.org/10.48550/arXiv.2401.01234")
        #expect(CitationFormatter.apaInText(preprint, page: "3") == "(Example et al., 2024, p. 3)")
    }

    @Test("BibTeX: тип, ключ латиницей, двойные дефисы страниц, организация в скобках, экранирование")
    func bibtex() {
        let key = CitationFormatter.bibtexKey(Self.article)
        #expect(key == "petrov2020metod")
        #expect(CitationFormatter.bibtex(Self.article, key: key) == """
        @article{petrov2020metod,
          author = {Петров, Пётр Петрович and Сидоров, Сидор Сидорович},
          title = {Метод решения},
          journal = {Вопросы науки},
          year = {2020},
          volume = {5},
          number = {2},
          pages = {10--20},
          doi = {10.5555/vn.2020.5.2.10},
          language = {russian},
        }
        """)
        #expect(CitationFormatter.escapeBibTeX(##"Profit & Loss: 100% of $5_x {a} ~b^c \ d#"##)
            == ##"Profit \& Loss: 100\% of \$5\_x \{a\} \textasciitilde{}b\textasciicircum{}c \textbackslash{} d\#"##)
        let collaboration = CitationSource(kind: .preprint, title: "Data", authors: [PersonName(family: "CMS Collaboration", literal: true)],
                                           year: 2024, arxiv: ArXivID(id: "hep-th/9901001", version: 1))
        let entry = CitationFormatter.bibtex(collaboration, key: "cms")
        #expect(entry.hasPrefix("@misc{cms,"))
        #expect(entry.contains("author = {{CMS Collaboration}},"))
        #expect(entry.contains("eprint = {hep-th/9901001v1},"))
        #expect(entry.contains("archiveprefix = {arXiv},"))
        #expect(entry.contains("primaryclass = {hep-th},"))
        #expect(entry.contains("url = {https://arxiv.org/abs/hep-th/9901001v1},"))
    }

    @Test("Цитата с источником: кавычки по языку, страница, BibTeX с \\cite")
    func quotes() {
        let quote = CitationFormatter.quote("  Задача\nрешается  ", source: Self.article, style: .gost2008, page: "12", accessed: Self.accessed)
        #expect(quote.hasPrefix("«Задача решается»\n\nПетров П. П. Метод решения"))
        #expect(quote.contains("С. 12."))
        let english = CitationSource(kind: .book, title: "A Book", authors: [PersonName(family: "Smith", given: "Jane")], year: 2010)
        #expect(CitationFormatter.quote("Words", source: english, style: .apa7, page: "15").hasPrefix("“Words” (Smith, 2010, p. 15)\n\nSmith, J. (2010)."))
        #expect(CitationFormatter.quote("50% off", source: english, style: .bibtex, page: "15")
            .hasPrefix("``50\\% off'' \\cite[p.~15]{smith2010book}\n\n@book{smith2010book,"))
    }

    @Test("RIS: теги по стандарту, CRLF, страницы началом и концом, конец записи")
    func ris() {
        let entry = RISWriter.entry(Self.article)
        let lines = entry.components(separatedBy: "\r\n")
        #expect(lines.first == "TY  - JOUR")
        #expect(lines.last == "ER  - ")
        #expect(lines.contains("AU  - Петров, Пётр Петрович"))
        #expect(lines.contains("JO  - Вопросы науки"))
        #expect(lines.contains("SP  - 10"))
        #expect(lines.contains("EP  - 20"))
        #expect(lines.contains("DO  - 10.5555/vn.2020.5.2.10"))
        #expect(lines.contains("UR  - https://doi.org/10.5555/vn.2020.5.2.10"))
        #expect(!entry.contains("\n\n"))
        let file = RISWriter.file([Self.article, Self.article])
        #expect(file.hasSuffix("ER  - \r\n"))
        #expect(file.components(separatedBy: "TY  - ").count == 3)
    }

    @Test("Экспорт полки: ключи BibTeX без повторов, аудиокниги не входят, научные сведения записи")
    func export() {
        func record(_ title: String, format: BookFormat = .epub) -> BookRecord {
            var record = BookRecord(title: title, authors: ["Jane Smith"], format: format, fileName: "f", fileSize: 1,
                                    contentHash: UUID().uuidString, hasCover: false)
            record.year = 2020
            return record
        }
        var article = record("First Paper", format: .pdf)
        article.scholarly = ScholarlyMetadata(kind: .article, doi: "10.5555/x", container: "Fixture Letters", volume: "5", pages: "1-9")
        let books = [record("First Book"), record("First Book"), article, record("Heard", format: .audio)]
        let bib = BibliographyExport.text(books, format: .bibtex)
        #expect(bib.contains("@book{smith2020first,"))
        #expect(bib.contains("@book{smith2020firsta,"))
        #expect(bib.contains("@article{smith2020firstb,"))
        #expect(bib.contains("journal = {Fixture Letters},"))
        #expect(!bib.contains("Heard"))
        let ris = BibliographyExport.text(books, format: .ris)
        #expect(ris.components(separatedBy: "ER  - ").count == 4)
        #expect(ris.contains("TY  - JOUR\r\nAU  - Smith, Jane"))
    }

    @Test("Источник по записи: разобранные имена — пока авторов не правили; тип по arXiv")
    func sourceFromRecord() {
        var record = BookRecord(title: "Data", authors: ["Jane A. Smith", "Johannes van der Waals"], format: .pdf, fileName: "f",
                                fileSize: 1, contentHash: "h", hasCover: false)
        record.scholarly = ScholarlyMetadata(people: [PersonName(family: "Smith", given: "Jane A."), PersonName(family: "van der Waals", given: "Johannes")])
        #expect(CitationSource(record: record).authors.map(\.family) == ["Smith", "van der Waals"])
        record.authors = ["Иван Иванов"]
        #expect(CitationSource(record: record).authors == [PersonName(family: "Иванов", given: "Иван")])
        record.scholarly = ScholarlyMetadata(arxiv: "2401.01234")
        #expect(CitationSource(record: record).kind == .preprint)
        #expect(CitationSource(record: record).link?.absoluteString == "https://arxiv.org/abs/2401.01234")
    }

    @Test("Имена: «Фамилия, Имя», «Фамилия И. О.», частицы, инициалы с дефисом")
    func personNames() {
        #expect(PersonName.parse("Иванов, Иван Петрович") == PersonName(family: "Иванов", given: "Иван Петрович"))
        #expect(PersonName.parse("Иванов И. П.") == PersonName(family: "Иванов", given: "И. П."))
        #expect(PersonName.parse("Johannes van der Waals") == PersonName(family: "van der Waals", given: "Johannes"))
        #expect(PersonName.parse("Platon") == PersonName(family: "Platon"))
        #expect(PersonName(family: "Sartre", given: "Jean-Paul").initials == "J.-P.")
        #expect(PersonName(family: "Tolkien", given: "J.R.R.").initials == "J. R. R.")
    }

    // MARK: - Печатные страницы

    @Test("Страница по page-list: последняя метка до места, начало главы, метка прошлых глав")
    func pageLabels() {
        let markers = [
            PageMarker(spine: 0, anchor: nil, label: "i"),
            PageMarker(spine: 1, anchor: "p1", label: "1"),
            PageMarker(spine: 1, anchor: "p2", label: "2"),
            PageMarker(spine: 3, anchor: nil, label: "5"),
        ]
        let anchors = ["p1": 10, "p2": 500]
        #expect(PageLabels.label(spine: 1, offset: 5, markers: markers, anchors: anchors) == "i")
        #expect(PageLabels.label(spine: 1, offset: 10, markers: markers, anchors: anchors) == "1")
        #expect(PageLabels.label(spine: 1, offset: 600, markers: markers, anchors: anchors) == "2")
        #expect(PageLabels.label(spine: 2, offset: 0, markers: markers, anchors: [:]) == "2")
        #expect(PageLabels.label(spine: 3, offset: 40, markers: markers, anchors: [:]) == "5")
        #expect(PageLabels.label(spine: 0, offset: 0, markers: [], anchors: [:]) == nil)
    }

    @Test("Страница PDF статьи по её страницам в журнале; лишняя первая — титул; не сходится — без страницы")
    func pdfArticlePages() {
        #expect(PageLabels.pdfLabel(page: 0, pageCount: 23, printed: nil, articlePages: "123–145") == "123")
        #expect(PageLabels.pdfLabel(page: 22, pageCount: 23, printed: nil, articlePages: "123-145") == "145")
        #expect(PageLabels.pdfLabel(page: 0, pageCount: 24, printed: nil, articlePages: "123–145") == nil)
        #expect(PageLabels.pdfLabel(page: 1, pageCount: 24, printed: nil, articlePages: "123–145") == "123")
        #expect(PageLabels.pdfLabel(page: 3, pageCount: 30, printed: nil, articlePages: "123–145") == nil)
        #expect(PageLabels.pdfLabel(page: 3, pageCount: 23, printed: nil, articlePages: "e1234") == nil)
        #expect(PageLabels.pdfLabel(page: 3, pageCount: 23, printed: nil, articlePages: nil) == nil)
    }

    // MARK: - Запись и синхронизация

    @Test("Запись книги: старый JSON без научных сведений читается; тип из будущего — «другое»; пустое — nil")
    func recordCompatibility() throws {
        var record = BookRecord(title: "T", authors: [], format: .pdf, fileName: "f", fileSize: 1, contentHash: "h", hasCover: false)
        let old = try JSONEncoder().encode(record)
        #expect(!String(decoding: old, as: UTF8.self).contains("scholarly"))
        #expect(try JSONDecoder().decode(BookRecord.self, from: old).scholarly == nil)

        record.scholarly = ScholarlyMetadata(kind: .article, doi: "10.5555/x", volume: "5")
        record.scholarlyUpdatedAt = Self.accessed
        let decoded = try JSONDecoder().decode(BookRecord.self, from: JSONEncoder().encode(record))
        #expect(decoded.scholarly == record.scholarly)
        #expect(decoded.scholarlyUpdatedAt == Self.accessed)

        let future = try JSONDecoder().decode(ScholarlyMetadata.self, from: Data(#"{"type":"dataset","doi":"10.5555/d","newField":1}"#.utf8))
        #expect(future.kind == .other)
        #expect(future.type == "dataset")
        #expect(ScholarlyMetadata(doi: "  ", container: "").cleaned == nil)
        #expect(ScholarlyMetadata(doi: "https://doi.org/10.5555/x", arxiv: "arXiv:2401.01234v1").cleaned
            == ScholarlyMetadata(doi: "10.5555/x", arxiv: "2401.01234v1"))
    }

    @Test("Синхронизация: свежая правка побеждает; название и авторы — только у научной записи")
    func syncedScholarly() {
        var record = BookRecord(title: "Файл", authors: [], format: .pdf, fileName: "f", fileSize: 1, contentHash: "h", hasCover: false)
        #expect(SyncedScholarly(record) == nil)
        record.scholarlyUpdatedAt = Self.accessed
        record.year = 2001
        #expect(SyncedScholarly(record)?.title == nil)
        #expect(SyncedScholarly(record)?.year == 2001)
        record.scholarly = ScholarlyMetadata(doi: "10.5555/x")
        #expect(SyncedScholarly(record)?.title == "Файл")

        let local = SyncedScholarly(record)
        let older = SyncedScholarly(metadata: nil, year: 1990, publisher: nil, title: nil, authors: nil, updatedAt: Self.accessed.addingTimeInterval(-60))
        let newer = SyncedScholarly(metadata: ScholarlyMetadata(doi: "10.5555/y"), year: 2002, publisher: "P", title: "Статья", authors: ["A"],
                                    updatedAt: Self.accessed.addingTimeInterval(60))
        #expect(SyncedScholarly.newest(local: local, remote: [older]) == local)
        #expect(SyncedScholarly.newest(local: local, remote: [older, newer]) == newer)
        #expect(SyncedScholarly.newest(local: nil, remote: []) == nil)
    }

    @Test("Слияние сведений: новое поверх старого, пустое не затирает")
    func merge() {
        let old = ScholarlyMetadata(kind: .article, doi: "10.5555/x", container: "J", volume: "5", place: "М.")
        let merged = ScholarlyMerge.merged(old, ScholarlyMetadata(kind: .article, container: "Journal", issue: "2"))
        #expect(merged == ScholarlyMetadata(kind: .article, doi: "10.5555/x", container: "Journal", volume: "5", issue: "2", place: "М."))
    }
}
