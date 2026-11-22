import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
@testable import MBookXML

/// Кривые EPUB из дикой природы: книга не должна падать при открытии, а текст —
/// пропадать, слипаться или обрастать служебным мусором.
@Suite("EPUB: кривые книги")
struct EPUBRobustnessTests {
    // MARK: - Сборка книги

    static let container = """
    <?xml version="1.0"?>
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
    <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
    </container>
    """

    static func page(_ body: String, head: String = "") -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><title>t</title>\(head)</head><body>\(body)</body></html>
        """
    }

    /// Книга из глав `c1.xhtml`, `c2.xhtml`… с оглавлением nav; `spine` — порядок id
    /// глав, если он не просто по одной. `prefix` — папка, в которую завёрнута книга.
    static func epub(chapters: [Data], spine: [Int]? = nil, extra: [String: Data] = [:], prefix: String = "") -> Data {
        let ids = chapters.indices.map { "c\($0 + 1)" }
        let manifest = ids.map { #"<item id="\#($0)" href="\#($0).xhtml" media-type="application/xhtml+xml"/>"# }.joined()
        let order = (spine ?? Array(chapters.indices)).map { #"<itemref idref="\#(ids[$0])"/>"# }.joined()
        let nav = ids.enumerated().map { #"<li><a href="\#($1).xhtml">Глава \#($0 + 1)</a></li>"# }.joined()
        let opf = """
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:identifier id="id">urn:uuid:11111111-2222-3333-4444-555555555555</dc:identifier>
        <dc:title>Проба</dc:title><dc:language>ru</dc:language>
        </metadata>
        <manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\(manifest)</manifest>
        <spine>\(order)</spine>
        </package>
        """
        var zip = ZIPWriter()
        zip.add(prefix + "mimetype", Data("application/epub+zip".utf8))
        zip.add(prefix + "META-INF/container.xml", Data(container.utf8))
        zip.add(prefix + "OEBPS/content.opf", Data(opf.utf8))
        zip.add(prefix + "OEBPS/nav.xhtml", Data(page(#"<nav epub:type="toc"><ol>\#(nav)</ol></nav>"#).utf8))
        for (index, chapter) in chapters.enumerated() { zip.add(prefix + "OEBPS/\(ids[index]).xhtml", chapter) }
        for (path, data) in extra { zip.add(prefix + path, data) }
        return zip.finish()
    }

    static func chapter(_ body: String) -> Data { Data(page(body).utf8) }

    /// Разобранная глава книги из одной главы.
    static func parse(_ body: String) async throws -> DocumentNode {
        let document = try EPUBDocument(data: epub(chapters: [chapter(body)]))
        return try await document.content(of: document.spine[0])
    }

    /// Все блоки дерева подряд, вглубь.
    static func blocks(_ node: DocumentNode) -> [(kind: BlockKind, text: String)] {
        guard case .block(let kind, _, let children) = node else { return [] }
        return [(kind, node.plainText)] + children.flatMap(blocks)
    }

    // MARK: - Открытие

    @Test("Глава дважды в spine: книга открывается, повтор отброшен, оглавление на месте")
    func duplicateSpine() throws {
        let data = Self.epub(chapters: [Self.chapter("<p>Один</p>"), Self.chapter("<p>Два</p>")], spine: [0, 1, 0])
        let document = try EPUBDocument(data: data)
        #expect(document.spine.map(\.id) == ["OEBPS/c1.xhtml", "OEBPS/c2.xhtml"])
        #expect(document.toc.map(\.spineIndex) == [0, 1])
        let glance = try EPUBDocument.glance(archive: ZIPArchive(data: data))
        #expect(glance.chapterCount == 2)
    }

    @Test("Книга в папке верхнего уровня открывается; две книги в архиве — не книга")
    func topLevelFolder() async throws {
        let data = Self.epub(chapters: [Self.chapter("<p>Текст в папке</p>")], prefix: "Моя книга/")
        let archive = try ZIPArchive(data: data)
        #expect(archive.epubRoot == "Моя книга/")
        let document = try EPUBDocument(data: data)
        #expect(document.metadata.title == "Проба")
        #expect(try await document.content(of: document.spine[0]).plainText.contains("Текст в папке"))
        #expect(try EPUBDocument.glance(archive: archive).metadata.title == "Проба")

        #expect(try ZIPArchive(data: Self.epub(chapters: [Self.chapter("<p>x</p>")])).epubRoot == "")
        var two = ZIPWriter()
        two.add("A/META-INF/container.xml", Data(Self.container.utf8))
        two.add("B/META-INF/container.xml", Data(Self.container.utf8))
        #expect(try ZIPArchive(data: two.finish()).epubRoot == nil)
    }

    @Test("Кодировки: UTF-16 с BOM и без, windows-1251 с объявлением и без, честный знак замены в UTF-8")
    func encodings() async throws {
        let text = "Съешь же ещё этих мягких французских булок"
        func xhtml(_ encoding: String) -> String {
            Self.page("<p>\(text)</p>").replacingOccurrences(of: #"encoding="utf-8""#, with: #"encoding="\#(encoding)""#)
        }
        let utf16BOM = Data([0xFF, 0xFE]) + xhtml("utf-16").data(using: .utf16LittleEndian)!
        let utf16BE = xhtml("utf-16").data(using: .utf16BigEndian)!
        let declared1251 = xhtml("windows-1251").data(using: .windowsCP1251)!
        let undeclared1251 = Self.page("<p>\(text)</p>").replacingOccurrences(of: #" encoding="utf-8""#, with: "").data(using: .windowsCP1251)!
        for data in [utf16BOM, utf16BE, declared1251, undeclared1251] {
            #expect(MarkupText.decode(data).contains(text))
        }
        let document = try EPUBDocument(data: Self.epub(chapters: [utf16BOM, declared1251]))
        for item in document.spine {
            #expect(try await document.content(of: item).plainText.contains(text))
        }
        // Знак замены в правильном UTF-8 — это текст книги, а не повод перекодировать.
        let honest = Data("<p>Ошибка: \u{FFFD} — так и было</p>".utf8)
        #expect(MarkupText.decode(honest).contains("Ошибка: \u{FFFD}"))
        #expect(MarkupText.declaredEncoding(Data(#"@charset "windows-1251"; p { }"#.utf8)) == "windows-1251")
        #expect(MarkupText.declaredEncoding(Data(#"<meta charset="koi8-r"/>"#.utf8)) == "koi8-r")
    }

    // MARK: - Текст главы

    @Test("Код, стили и запасной текст видео — не текст книги")
    func ignoredTags() async throws {
        let node = try await Self.parse("""
        <p>До</p><script>var x = 1;</script><style>p { color: red }</style>
        <video src="a.mp4"><p>Ваш браузер не поддерживает видео</p></video><audio>нет звука</audio>
        <p>После <span>и <script>alert(1)</script>дальше</span></p>
        """)
        let text = node.plainText
        #expect(text.contains("До") && text.contains("После") && text.contains("дальше"))
        for junk in ["var x", "color", "браузер", "нет звука", "alert"] { #expect(!text.contains(junk)) }
    }

    @Test("Скрытое атрибутом hidden и инлайновым display:none пропадает, якорь остаётся")
    func hiddenMarkup() async throws {
        let node = try await Self.parse("""
        <p>Видно</p><div style="display: none" id="d">скрыто-стилем</div><p hidden="hidden">скрыто-атрибутом</p>
        <p>Строка <span style="DISPLAY:none !important">скрытый-кусок</span>есть</p>
        """)
        #expect(!node.plainText.contains("скрыто"))
        #expect(!node.plainText.contains("скрытый"))
        #expect(node.plainText.contains("Строка есть"))
        func anchors(_ node: DocumentNode) -> [String] {
            switch node {
            case .inline(.anchor(let id), _): [id]
            case .inline(_, let children), .block(_, _, let children): children.flatMap(anchors)
            default: []
            }
        }
        #expect(anchors(node).contains("d"))
    }

    @Test("Список определений: термин и определение — отдельными абзацами")
    func definitionList() async throws {
        let node = try await Self.parse("<dl><dt>Термин</dt><dd>Определение</dd><dt>Второй</dt><dd><p>Абзац</p></dd></dl>")
        let paragraphs = Self.blocks(node).filter { $0.kind == .paragraph }.map(\.text)
        #expect(paragraphs == ["Термин", "Определение", "Второй", "Абзац"])
    }

    @Test("Таблица: подпись над таблицей, абзацы в ячейке не слипаются")
    func tableCaptionAndCells() async throws {
        let node = try await Self.parse("""
        <table><caption>Таблица 1. Урожай</caption>
        <tr><td><p>первый</p>
        <p>второй</p></td><td>просто</td></tr></table>
        """)
        let blocks = Self.blocks(node)
        let caption = try #require(blocks.firstIndex { $0.text == "Таблица 1. Урожай" })
        let table = try #require(blocks.firstIndex { $0.kind == .table })
        #expect(caption < table)
        #expect(blocks.contains { $0.kind == .tableCell(header: false) && $0.text == "первый\u{2028}второй" })
        #expect(blocks.contains { $0.kind == .tableCell(header: false) && $0.text == "просто" })
    }

    @Test("Вложенный список без своего li и текст прямо в списке не теряются")
    func looseListContent() async throws {
        let node = try await Self.parse("<ul><li>раз</li><ul><li>вложенный</li></ul><li>два</li><p>сирота</p></ul>")
        let items = Self.blocks(node).filter { $0.kind == .listItem }.map(\.text)
        #expect(items == ["развложенный", "вложенный", "два", "сирота"])
    }

    @Test("Сущности HTML 4, ruby и надписи SVG")
    func entitiesRubySVG() async throws {
        #expect(Entities.decode("&alpha;&eacute;&minus;&lsaquo;&Omega;&nonsense;") == "αé−‹Ω&nonsense;")
        let node = try await Self.parse("""
        <p><ruby>漢<rt>кан</rt></ruby> и <ruby>字<rp>(</rp><rt>дзи</rt><rp>)</rp></ruby></p>
        <svg xmlns="http://www.w3.org/2000/svg"><title>подсказка</title><text>Название на титуле</text></svg>
        """)
        #expect(node.plainText.contains("漢(кан) и 字(дзи)"))
        #expect(node.plainText.contains("Название на титуле"))
        #expect(!node.plainText.contains("подсказка"))
    }

    @Test("Файл примечаний остаётся текстом; сноски обычной главы — по-прежнему вне потока")
    func notesChapter() async throws {
        let notes = Self.chapter("""
        <section epub:type="endnotes"><h1>Примечания</h1>
        <ol><li epub:type="endnote" id="n1"><p>Первое примечание.</p></li></ol>
        <aside epub:type="footnote" id="n2"><p>Второе примечание.</p></aside></section>
        """)
        let regular = Self.chapter("""
        <p>Текст<a epub:type="noteref" href="#f1">1</a>.</p><aside epub:type="footnote" id="f1"><p>Сноска главы.</p></aside>
        """)
        let document = try EPUBDocument(data: Self.epub(chapters: [notes, regular]))
        let notesText = try await document.content(of: document.spine[0]).plainText
        #expect(notesText.contains("Первое примечание.") && notesText.contains("Второе примечание."))
        let regularText = try await document.content(of: document.spine[1]).plainText
        #expect(regularText.contains("Текст"))
        #expect(!regularText.contains("Сноска главы."))
        #expect(await document.footnote("OEBPS/c1.xhtml#n2")?.plainText.contains("Второе примечание.") == true)
    }
}
