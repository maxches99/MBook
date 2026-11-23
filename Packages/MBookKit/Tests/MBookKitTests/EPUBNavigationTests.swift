import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
@testable import MBookReader
@testable import MBookXML

/// Оглавление и ссылки EPUB из дикой природы: пункты-разделы без ссылки, файлы вне spine,
/// NCX без `spine/@toc`, короткие ссылки-цифры, которые не сноски.
@Suite("EPUB: оглавление и ссылки")
struct EPUBNavigationTests {
    /// Книга с главами `c1.xhtml`… в spine; `manifest` и `files` — дополнительно,
    /// `spineAttributes` — атрибуты `<spine>`.
    static func book(chapters: Int, manifest: String = "", spineAttributes: String = "", spineExtra: String = "", files: [String: String] = [:]) throws -> EPUBDocument {
        let ids = (1...chapters).map { "c\($0)" }
        let items = ids.map { #"<item id="\#($0)" href="\#($0).xhtml" media-type="application/xhtml+xml"/>"# }.joined()
        let order = ids.map { #"<itemref idref="\#($0)"/>"# }.joined()
        let opf = """
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">x</dc:identifier><dc:title>Проба</dc:title></metadata>
        <manifest>\(items)\(manifest)</manifest>
        <spine\(spineAttributes)>\(order)\(spineExtra)</spine>
        </package>
        """
        var zip = ZIPWriter()
        zip.add("mimetype", Data("application/epub+zip".utf8))
        zip.add("META-INF/container.xml", Data(EPUBRobustnessTests.container.utf8))
        zip.add("OEBPS/content.opf", Data(opf.utf8))
        for (index, id) in ids.enumerated() {
            zip.add("OEBPS/\(id).xhtml", EPUBRobustnessTests.chapter("<h1 id=\"h\(index + 1)\">Глава \(index + 1)</h1><p>Текст.</p>"))
        }
        for (path, text) in files { zip.add(path, Data(text.utf8)) }
        return try EPUBDocument(data: zip.finish())
    }

    static let navItem = #"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#

    static func nav(_ list: String) -> String {
        EPUBRobustnessTests.page(#"<nav epub:type="toc"><ol>\#(list)</ol></nav>"#)
    }

    /// Оглавление строкой: «уровень:название→глава» через « | ».
    static func outline(_ entries: [TOCEntry]) -> String {
        func walk(_ entries: [TOCEntry]) -> [String] {
            entries.flatMap { ["\($0.level):\($0.title)→\($0.spineIndex)"] + walk($0.children) }
        }
        return walk(entries).joined(separator: " | ")
    }

    @Test("Пункт nav без ссылки — раздел со своим названием, ведёт на первую вложенную главу")
    func spanSection() throws {
        let document = try Self.book(chapters: 3, manifest: Self.navItem, files: ["OEBPS/nav.xhtml": Self.nav("""
        <li><a href="c1.xhtml">Предисловие</a></li>
        <li><span>Часть первая</span><ol><li><a href="c2.xhtml">Глава 1</a></li><li><a href="c3.xhtml#h3">Глава 2</a></li></ol></li>
        """)])
        #expect(Self.outline(document.toc) == "0:Предисловие→0 | 0:Часть первая→1 | 1:Глава 1→1 | 1:Глава 2→2")
        #expect(document.toc[1].anchor == nil)
        #expect(document.toc[1].children[1].anchor == "h3")
    }

    @Test("Пункт на файл вне spine не уносит вложенные главы; вложенный список ul тоже читается")
    func outsideSpine() throws {
        let document = try Self.book(chapters: 2, manifest: Self.navItem, files: ["OEBPS/nav.xhtml": Self.nav("""
        <li><a href="part1.xhtml">Часть первая</a><ul><li><a href="c1.xhtml">Глава 1</a></li><li><a href="c2.xhtml">Глава 2</a></li></ul></li>
        <li><a href="colophon.xhtml">Выходные данные</a></li>
        """)])
        #expect(Self.outline(document.toc) == "0:Часть первая→0 | 1:Глава 1→0 | 1:Глава 2→1")
    }

    @Test("NCX без spine/@toc находится по типу в манифесте; navPoint вне spine поднимает детей")
    func ncxWithoutTocAttribute() throws {
        let ncx = """
        <?xml version="1.0"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap>
        <navPoint id="p0"><navLabel><text>Часть</text></navLabel><content src="part.xhtml"/>
          <navPoint id="p1"><navLabel><text>Начало</text></navLabel><content src="c1.xhtml"/></navPoint>
          <navPoint id="p2"><navLabel><text>Продолжение</text></navLabel><content src="c2.xhtml#h2"/></navPoint>
        </navPoint>
        </navMap></ncx>
        """
        let document = try Self.book(chapters: 2, manifest: #"<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>"#,
                                     files: ["OEBPS/toc.ncx": ncx])
        #expect(Self.outline(document.toc) == "0:Часть→0 | 1:Начало→0 | 1:Продолжение→1")
    }

    @Test("SVG-страница в spine — глава: картинка или текст из неё, а не пропуск")
    func svgPage() async throws {
        let svg = """
        <?xml version="1.0"?>
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 600 800">
        <image width="600" height="800" xlink:href="images/plate.jpg"/></svg>
        """
        let text = #"<svg xmlns="http://www.w3.org/2000/svg"><text x="10" y="20">Титул книги</text></svg>"#
        let document = try Self.book(
            chapters: 1,
            manifest: #"<item id="s1" href="plate.svg" media-type="image/svg+xml"/><item id="s2" href="title.svg" media-type="image/svg+xml"/>"#
                + #"<item id="img" href="images/plate.jpg" media-type="image/jpeg"/>"#,
            spineExtra: #"<itemref idref="s1"/><itemref idref="s2"/>"#,
            files: ["OEBPS/plate.svg": svg, "OEBPS/title.svg": text, "OEBPS/images/plate.jpg": "jpg"]
        )
        #expect(document.spine.count == 3)
        func hasImage(_ node: DocumentNode) -> Bool {
            switch node {
            case .image: return true
            case .block(_, _, let children), .inline(_, let children): return children.contains(where: hasImage)
            default: return false
            }
        }
        #expect(hasImage(try await document.content(of: document.spine[1])))
        #expect(try await document.content(of: document.spine[2]).plainText.contains("Титул книги"))
    }

    @Test("Ссылки-цифры: сноска — по разметке и якорю, страница и глава — переход")
    func shortNumericLinks() {
        func kind(_ html: String) -> String {
            let root = XMLReader.parse("<html><body><p>\(html)</p></body></html>")
            let node = XHTMLNodeBuilder.build(root.firstDescendant(named: "body")!, filePath: "OEBPS/c1.xhtml", styles: .empty)
            func find(_ node: DocumentNode) -> String? {
                switch node {
                case .inline(.footnote, _): return "note"
                case .inline(.link, _): return "link"
                case .inline(_, let children), .block(_, _, let children): return children.lazy.compactMap(find).first
                default: return nil
                }
            }
            return find(node) ?? "none"
        }
        // Сноски, как их размечают конвертеры.
        #expect(kind(##"текст<a href="notes.xhtml#n1">1</a>"##) == "note")
        #expect(kind(##"текст<sup><a href="#fn2">2</a></sup>"##) == "note")
        #expect(kind(##"текст<a href="#x"><sup>3</sup></a>"##) == "note")
        #expect(kind(##"текст<a href="c9.xhtml#id12">[12]</a>"##) == "note")
        #expect(kind(##"текст<a href="#a7">*</a>"##) == "note")
        #expect(kind(##"текст<a href="#ftn3">3</a>"##) == "note")
        // Не сноски: страница, глава, год.
        #expect(kind(##"см. стр. <a href="c2.xhtml#page_12">12</a>"##) == "link")
        #expect(kind(##"см. главу <a href="c3.xhtml#chapter1">1</a>"##) == "link")
        #expect(kind(##"в <a href="c3.xhtml#y">1812</a> году"##) == "link")
        #expect(kind(##"<a href="c2.xhtml#ch2">гл. 2</a>"##) == "link")
    }
}

/// Сведения о книге из OPF: роли создателей, аннотация с HTML, обложка по имени, шрифты.
@Suite("EPUB: сведения о книге")
struct EPUBMetadataTests {
    static func metadata(_ inner: String) -> MarkupElement {
        XMLReader.parse(#"<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">"# + inner + "</metadata></package>")
            .firstDescendant(named: "metadata")!
    }

    @Test("Авторы — без переводчика и художника: opf:role EPUB 2 и refines EPUB 3")
    func creatorRoles() {
        let epub2 = Self.metadata("""
        <dc:creator opf:role="aut">Лев Толстой</dc:creator><dc:creator opf:role="trl">Луиза Мод</dc:creator>
        <dc:creator opf:role="ill">Иван Иванов</dc:creator><dc:creator>Соавтор</dc:creator>
        """)
        #expect(EPUBMetadata.authors(epub2) == ["Лев Толстой", "Соавтор"])
        let epub3 = Self.metadata("""
        <dc:creator id="c1">Фёдор Достоевский</dc:creator><dc:creator id="c2">Констанс Гарнетт</dc:creator>
        <meta refines="#c1" property="role" scheme="marc:relators">aut</meta>
        <meta refines="#c2" property="role" scheme="marc:relators">trl</meta>
        """)
        #expect(EPUBMetadata.authors(epub3) == ["Фёдор Достоевский"])
        // Одни редакторы — лучше они, чем пустое место.
        #expect(EPUBMetadata.authors(Self.metadata(#"<dc:creator opf:role="edt">Редактор</dc:creator>"#)) == ["Редактор"])
    }

    @Test("Аннотация: экранированный HTML Calibre и разметка — текстом по абзацам")
    func annotationHTML() {
        let escaped = Self.metadata("<dc:description>&lt;p&gt;Первый &lt;b&gt;абзац&lt;/b&gt;.&lt;/p&gt;&lt;p&gt;Второй&lt;br/&gt;строкой.&lt;/p&gt;</dc:description>")
        #expect(EPUBMetadata.parse(escaped, isDRMProtected: false).annotation == "Первый абзац.\nВторой\nстрокой.")
        let markup = Self.metadata("<dc:description><p>Раз</p><div>Два <i>три</i></div></dc:description>")
        #expect(EPUBMetadata.parse(markup, isDRMProtected: false).annotation == "Раз\nДва три")
        let plain = Self.metadata("<dc:description>  Просто текст, 2 &lt; 3.  </dc:description>")
        #expect(EPUBMetadata.parse(plain, isDRMProtected: false).annotation == "Просто текст, 2 < 3.")
    }

    @Test("Обложка по имени — одна и та же: короткое имя раньше длинного")
    func coverByName() {
        let manifest: [String: (href: String, type: String, properties: String)] = [
            "a": ("OEBPS/images/cover-thumb.jpg", "image/jpeg", ""),
            "b": ("OEBPS/images/cover.jpg", "image/jpeg", ""),
            "c": ("OEBPS/images/back-cover-large.jpg", "image/jpeg", ""),
        ]
        #expect(EPUBMetadata.coverHref(metadata: nil, manifest: manifest, baseDirectory: "OEBPS") == "OEBPS/images/cover.jpg")
    }

    @Test("@font-face: TTF среди вариантов src выбирается раньше WOFF")
    func fontFaceSource() {
        let sheet = StyleSheet(css: """
        @font-face { font-family: "Lit"; src: url("../fonts/Lit.woff2") format("woff2"), url(../fonts/Lit.ttf) format("truetype") }
        @font-face { font-family: Only; src: local(Only), url('../fonts/Only.woff') }
        """, directory: "OEBPS/css")
        #expect(sheet.fontFaces.map(\.path) == ["OEBPS/fonts/Lit.ttf", "OEBPS/fonts/Only.woff"])
    }
}

/// Книга-макет в WebKit: только файлы книги, наружу ни запросов, ни переходов.
@Suite("EPUB: сеть у книг-макетов")
struct FixedLayoutNetworkTests {
    @Test("Политика схемы: ресурсы только из книги и data:, скрипты и запросы запрещены")
    func policy() {
        let policy = FixedLayoutSchemeHandler.contentSecurityPolicy
        #expect(policy.contains("default-src mbook-fxl: data: blob:"))
        #expect(policy.contains("script-src 'none'"))
        #expect(policy.contains("connect-src 'none'"))
        #expect(!policy.contains("https"))
    }

    // Обработчик схемы WebKit — на главном потоке, как и его протокол.
    @Test("Переход — только внутри книги") @MainActor
    func navigation() {
        #expect(FixedLayoutSchemeHandler.allowsNavigation(to: FixedLayoutSchemeHandler.url(for: "OEBPS/p2.xhtml")))
        #expect(!FixedLayoutSchemeHandler.allowsNavigation(to: URL(string: "https://example.com/")))
        #expect(!FixedLayoutSchemeHandler.allowsNavigation(to: URL(string: "file:///etc/hosts")))
        #expect(!FixedLayoutSchemeHandler.allowsNavigation(to: nil))
    }
}
