import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
@testable import MBookFormatFB2
@testable import MBookFormats
@testable import MBookLibrary

/// «Взгляд» на книгу для Quick Look (ADR-070): то же, что даёт полное открытие, но без
/// разбора глав. Сверяется с полным открытием на корпусе и на собранных здесь файлах.
@Suite("Миниатюры и предпросмотр: сведения без открытия книги", .serialized)
struct GlanceTests {
    static let corpus = CorpusTests.directory

    static var corpusBooks: [String] {
        CorpusTests.books.filter { $0.hasSuffix(".epub") || $0.hasSuffix(".fb2") || $0.hasSuffix(".fb2.zip") }
    }

    @Test("Корпус: сведения и обложка — как у полного открытия, главы — по оглавлению", arguments: corpusBooks)
    func corpusBook(_ name: String) async throws {
        let url = Self.corpus.appendingPathComponent(name)
        let data = try Data(contentsOf: url)
        let format = try BookFormatDetector.detect(url: url, data: data)
        let full: (any BookDocument, Data?)
        do {
            full = try await BookOpener.open(data: data, format: format, name: name)
        } catch BookError.drmProtected {
            // Книгу с DRM не открыть, а сведения показать можно.
            let glance = try BookGlancer.glance(url: url)
            #expect(glance.metadata.isDRMProtected)
            return
        } catch {
            // Битую книгу полное открытие не берёт — взгляд не обязан, но и падать не должен.
            _ = try? BookGlancer.glance(url: url)
            return
        }
        let glance = try BookGlancer.glance(url: url)
        #expect(glance.format == format)
        #expect(glance.metadata == full.0.metadata)
        #expect(glance.coverData == full.1)
        switch format {
        case .epub:
            #expect(glance.chapterCount == full.0.toc.count)
        case .fb2:
            // Главы до нарезки ADR-061: секции верхнего уровня.
            let payload = try BookOpener.unpacked(data, name: name).data
            let legacy = try FB2Document(data: payload, legacySpine: true)
            #expect(glance.chapterCount == legacy.spine.count)
        default:
            Issue.record("неожиданный формат \(format)")
        }
    }

    // MARK: - FB2

    static let fb2 = """
    <?xml version="1.0" encoding="windows-1251"?>
    <FictionBook xmlns:l="http://www.w3.org/1999/xlink">
    <description><title-info>
      <author><first-name>Лев</first-name><last-name>Толстой</last-name></author>
      <book-title>Война &amp; мир</book-title>
      <annotation><p>Роман-эпопея.</p></annotation>
      <lang>ru</lang>
      <sequence name="Собрание" number="4"/>
      <coverpage><image l:href="#cover.png"/></coverpage>
    </title-info>
    <publish-info><isbn>978-5-17-000000-2</isbn></publish-info>
    </description>
    <body>
      <section><title><p>Том 1</p></title>
        <section><title><p>Часть 1</p></title><p>Текст.</p></section>
        <section><title><p>Часть 2</p></title><p>Текст.</p></section>
      </section>
      <section/>
      <SECTION><p>Третья</p></SECTION>
    </body>
    <body name="notes"><section id="n1"><p>Сноска</p></section><section id="n2"><p>Ещё</p></section></body>
    <binary id="other.png" content-type="image/png">AAAA</binary>
    <binary content-type="image/png" id="cover.png">
    COVER
    </binary>
    </FictionBook>
    """

    static func fb2Data(cover: Data) -> Data {
        let cp1251 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue)))
        let base64 = cover.base64EncodedString(options: [.lineLength76Characters])
        return fb2.replacingOccurrences(of: "COVER", with: base64).data(using: cp1251)!
    }

    @Test("FB2 в cp1251: описание, ISBN, серия, главы без сносок, обложка по ссылке из coverpage")
    func fb2Glance() throws {
        let cover = ArchiveSamples.png(width: 30, height: 45)
        let glance = try FB2Document.glance(data: Self.fb2Data(cover: cover))
        #expect(glance.metadata.title == "Война & мир")
        #expect(glance.metadata.authors == ["Лев Толстой"])
        #expect(glance.metadata.series == "Собрание")
        #expect(glance.metadata.seriesIndex == 4)
        #expect(glance.metadata.isbn == "9785170000002")
        #expect(glance.metadata.language == "ru")
        #expect(glance.chapterCount == 3, "вложенные секции и сноски — не главы, пустая <section/> — глава")
        #expect(glance.coverData == cover)
        #expect(try FB2Document.glance(data: Self.fb2Data(cover: cover), wantsCover: false).coverData == nil)
    }

    @Test("FB2 в UTF-16 и тело без секций — одна глава")
    func fb2UTF16() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-16"?>
        <FictionBook><description><title-info><book-title>Повесть</book-title></title-info></description>
        <body><p>Просто текст.</p></body></FictionBook>
        """
        var data = Data([0xFF, 0xFE])
        data.append(xml.data(using: .utf16LittleEndian)!)
        let glance = try FB2Document.glance(data: data)
        #expect(glance.metadata.title == "Повесть")
        #expect(glance.chapterCount == 1)
        #expect(glance.coverData == nil)
    }

    @Test("FB2 в архиве-упаковке: ZIP и 7z — распаковывается только книга")
    func wrappedFB2() throws {
        let cover = ArchiveSamples.png(width: 10, height: 15)
        let book = Self.fb2Data(cover: cover)
        let zip = try FormatsTests.zip(["Война и мир.fb2": book, "readme.txt": Data("раздача".utf8)], name: "wm.fb2.zip")
        let fromZip = try BookGlancer.glance(data: zip, name: "wm.fb2.zip")
        #expect(fromZip.format == .fb2)
        #expect(fromZip.metadata.title == "Война & мир")
        #expect(fromZip.coverData == cover)
        let sevenZip = try ArchiveSamples.sevenZip([("book.fb2", book)])
        let from7z = try BookGlancer.glance(data: sevenZip, name: "book.fb2.7z")
        #expect(from7z.metadata.authors == ["Лев Толстой"])
        #expect(from7z.chapterCount == 3)
    }

    // MARK: - MOBI

    @Test("MOBI: EXTH и запись обложки — как у полного открытия; DRM не мешает сведениям")
    func mobi() async throws {
        let cover = Array(ArchiveSamples.png(width: 12, height: 18))
        let text = Array("<html><body><h1>Глава</h1><p>Текст книги.</p></body></html>".utf8)
        func book(encrypted: Bool) -> Data {
            var header = MOBITests.record0(
                compression: 1, textLength: text.count, textRecords: 1, version: 6,
                fields: [0x6C: 2],
                exth: [(100, Array("Автор Первый".utf8)), (100, Array("Автор Второй".utf8)), (503, Array("Длинное название".utf8)),
                       (524, Array("ru".utf8)), (103, Array("<p>О книге</p>".utf8)), (201, MOBITests.u32(0))]
            )
            if encrypted { header.replaceSubrange(12..<14, with: MOBITests.u16(2)) }
            return MOBITests.palmDB([header, text, cover])
        }
        let glance = try BookGlancer.glance(data: book(encrypted: false), name: "book.azw3")
        #expect(glance.format == .mobi)
        #expect(glance.metadata.title == "Длинное название")
        #expect(glance.metadata.authors == ["Автор Первый", "Автор Второй"])
        #expect(glance.metadata.annotation == "О книге")
        #expect(glance.metadata.language == "ru")
        #expect(glance.coverData == Data(cover))
        let full = try MOBIDocument.open(data: book(encrypted: false), name: "book.azw3")
        #expect(full.coverData == glance.coverData)
        #expect(full.metadata.title == glance.metadata.title)

        let locked = try BookGlancer.glance(data: book(encrypted: true), name: "book.azw3")
        #expect(locked.metadata.isDRMProtected)
        #expect(locked.metadata.title == "Длинное название")
    }

    // MARK: - Комиксы

    @Test("CBZ и CB7: ComicInfo, число страниц, обложка — первая страница по порядку имён")
    func comics() throws {
        let first = ArchiveSamples.png(width: 20, height: 30, gray: 0.1)
        let files: [String: Data] = [
            "page10.png": ArchiveSamples.png(gray: 0.9),
            "page2.png": ArchiveSamples.png(gray: 0.5),
            "page1.png": first,
            "ComicInfo.xml": Data("<ComicInfo><Series>Хроники</Series><Number>2</Number><Writer>Сценарист</Writer></ComicInfo>".utf8),
            "__MACOSX/._page0.png": Data("мусор".utf8),
        ]
        let cbz = try BookGlancer.glance(data: try FormatsTests.zip(files, name: "c.cbz"), name: "c.cbz")
        #expect(cbz.format == .cbz)
        #expect(cbz.pageCount == 3)
        #expect(cbz.coverData == first)
        #expect(cbz.metadata.title == "Хроники #2")
        #expect(cbz.metadata.authors == ["Сценарист"])

        let cb7 = try BookGlancer.glance(data: try ArchiveSamples.sevenZip(files.sorted { $0.key < $1.key }), name: "Выпуск.cb7")
        #expect(cb7.format == .cb7)
        #expect(cb7.pageCount == 3)
        #expect(cb7.coverData == first)
        #expect(cb7.metadata.series == "Хроники")
        #expect(cb7.chapterCount == nil)
    }

    // MARK: - DjVu, DOCX, ODT, PDF

    @Test("DjVu: число страниц, название — имя файла, обложка — первая страница нужного размера")
    func djvu() throws {
        let page = DjVuTests.textPage(width: 400, height: 600, seed: 7)
        let data = DjVuBuilder.file(DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: 400, height: 600),
                                                              DjVuBuilder.chunk("Sjbz", page.sjbz)]))
        let glance = try BookGlancer.glance(data: data, name: "Скан.djvu", coverSide: 120)
        #expect(glance.format == .djvu)
        #expect(glance.metadata.title == "Скан")
        #expect(glance.pageCount == 1)
        let cover = try #require(glance.coverData.flatMap { GlanceCover.image($0, maxPixelSize: 1000) })
        #expect(max(cover.width, cover.height) <= 120)
        #expect(cover.height > cover.width)
    }

    @Test("DOCX и ODT: сведения документа и встроенная миниатюра; без миниатюры — без обложки")
    func office() throws {
        let thumbnail = ArchiveSamples.png(width: 16, height: 24)
        let core = """
        <cp:coreProperties xmlns:cp="x" xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:title>Отчёт</dc:title><dc:creator>Иванов</dc:creator><dc:language>ru-RU</dc:language>
        <dc:description>Кратко.</dc:description></cp:coreProperties>
        """
        let docx = try FormatsTests.zip([
            "word/document.xml": Data("<w:document><w:body/></w:document>".utf8),
            "docProps/core.xml": Data(core.utf8),
            "docProps/thumbnail.png": thumbnail,
        ], name: "r.docx")
        let word = try BookGlancer.glance(data: docx, name: "r.docx")
        #expect(word.format == .docx)
        #expect(word.metadata.title == "Отчёт")
        #expect(word.metadata.authors == ["Иванов"])
        #expect(word.metadata.annotation == "Кратко.")
        #expect(word.coverData == thumbnail)

        let meta = "<office:document-meta><office:meta><meta:initial-creator>Петров</meta:initial-creator></office:meta></office:document-meta>"
        let odt = try FormatsTests.zip([
            "mimetype": Data("application/vnd.oasis.opendocument.text".utf8),
            "content.xml": Data("<office:document-content/>".utf8),
            "meta.xml": Data(meta.utf8),
        ], name: "n.odt")
        let writer = try BookGlancer.glance(data: odt, name: "Заметки.odt")
        #expect(writer.format == .odt)
        #expect(writer.metadata.title == "Заметки")
        #expect(writer.metadata.authors == ["Петров"])
        #expect(writer.coverData == nil)
    }

    @Test("PDF и незнакомое — не наше: систему не подменяем")
    func unsupported() {
        #expect(throws: BookError.self) { try BookGlancer.glance(data: Data("%PDF-1.7\n".utf8), name: "a.pdf") }
        #expect(throws: BookError.self) { try BookGlancer.glance(data: Data("просто текст".utf8), name: "a.bin") }
    }

    // MARK: - Картинки и страница

    @Test("Обложка уменьшается при раскодировании и не растягивается; обложка из названия — 2:3")
    func coverImages() throws {
        let big = ArchiveSamples.png(width: 300, height: 450)
        let small = try #require(GlanceCover.image(big, maxPixelSize: 60))
        #expect(small.width == 40 && small.height == 60)
        let same = try #require(GlanceCover.image(big, maxPixelSize: 2000))
        #expect(same.width == 300 && same.height == 450)
        #expect(GlanceCover.image(Data("не картинка".utf8), maxPixelSize: 60) == nil)

        let generated = try #require(GlanceCover.titleCover(title: "Очень длинное название книги, которое не влезет в одну строку",
                                                            author: "Автор", maxPixelSize: 300))
        #expect(generated.height == 300 && generated.width == 200)
        #expect(GlanceCover.jpeg(generated).map { $0.starts(with: [0xFF, 0xD8]) } == true)
    }

    @Test("Страница предпросмотра: экранирование, серия с номером, обложка вложением, DRM")
    func page() {
        let glance = BookGlance(
            format: .fb2,
            metadata: BookMetadata(title: "<Дюна>", authors: ["Фрэнк Герберт"], series: "Хроники Дюны", seriesIndex: 2,
                                   language: "ru", annotation: "Первая строка.\n\nВторая & последняя.", isDRMProtected: true),
            chapterCount: 12
        )
        let html = GlancePage.html(glance, coverName: "cover.jpg", locale: Locale(identifier: "ru"))
        #expect(html.contains("<h1>&lt;Дюна&gt;</h1>"))
        #expect(html.contains("src=\"cid:cover.jpg\""))
        #expect(html.contains("Хроники Дюны, книга 2"))
        #expect(html.contains("<dd>12</dd>"))
        #expect(html.contains("<dd>Русский</dd>"))
        #expect(html.contains("<p>Вторая &amp; последняя.</p>"))
        #expect(html.contains("DRM"))
        #expect(!html.contains("<script"))

        let plain = GlancePage.html(BookGlance(format: .cbz, metadata: BookMetadata(title: "Комикс", seriesIndex: 1.5), pageCount: 3),
                                    coverName: nil)
        #expect(!html.isEmpty && !plain.contains("<img"))
        #expect(plain.contains("<dd>CBZ</dd>"))
        #expect(GlancePage.seriesLine(BookMetadata(title: "x", series: "С", seriesIndex: 1.5)) == "С, книга 1.5")
    }
}
