import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
import MBookXML

@Suite("EPUB")
struct EPUBTests {
    /// Собираем настоящий EPUB штатным zip: свой читатель должен разбирать
    /// то, что делают реальные упаковщики, а не то, что удобно тесту.
    static func makeEPUB() throws -> Data {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("OEBPS"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func write(_ contents: String, _ path: String) throws {
            try Data(contents.utf8).write(to: directory.appendingPathComponent(path))
        }

        try write("application/epub+zip", "mimetype")
        try write("""
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """, "META-INF/container.xml")

        try write("""
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Тестовый EPUB</dc:title>
            <dc:creator>Анна Сидорова</dc:creator>
            <dc:language>ru</dc:language>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="c1"/><itemref idref="c2"/></spine>
        </package>
        """, "OEBPS/content.opf")

        try write("""
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body><nav epub:type="toc"><ol>
          <li><a href="ch1.xhtml">Первая</a></li>
          <li><a href="text/ch2.xhtml#mark">Вторая</a></li>
        </ol></nav></body></html>
        """, "OEBPS/nav.xhtml")

        try write("""
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
        <h1>Первая глава</h1>
        <p style="text-align: center">Абзац по центру</p>
        <p>Обычный абзац с <em>курсивом</em>.</p>
        <blockquote class="epigraph"><p>Эпиграф</p></blockquote>
        <ul><li>раз</li><li>два</li></ul>
        </body></html>
        """, "OEBPS/ch1.xhtml")

        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("OEBPS/text"), withIntermediateDirectories: true)
        try write("""
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
        <h2 id="mark">Вторая глава</h2>
        <p>Текст второй главы</p>
        <p><a href="../ch1.xhtml">назад</a></p>
        </body></html>
        """, "OEBPS/text/ch2.xhtml")

        let archiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("book-\(UUID().uuidString).epub")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = directory
        process.arguments = ["-q", "-X", "-r", archiveURL.path, "."]
        try process.run()
        process.waitUntilExit()
        let data = try Data(contentsOf: archiveURL)
        try? FileManager.default.removeItem(at: archiveURL)
        return data
    }

    @Test("Метаданные, spine и оглавление из nav")
    func parsing() async throws {
        let document = try EPUBDocument(data: try Self.makeEPUB())
        #expect(document.metadata.title == "Тестовый EPUB")
        #expect(document.metadata.authors == ["Анна Сидорова"])
        #expect(document.spine.count == 2)
        #expect(document.toc.map(\.title) == ["Первая", "Вторая"])
        #expect(document.toc[1].anchor == "mark")
    }

    @Test("Разбор XHTML: заголовки, списки, эпиграф, инлайновый стиль")
    func chapterStructure() async throws {
        let document = try EPUBDocument(data: try Self.makeEPUB())
        let chapter = try await document.content(of: document.spine[0])
        let text = chapter.plainText
        #expect(text.contains("Первая глава"))
        #expect(text.contains("Обычный абзац с курсивом"))
        #expect(text.contains("раз"))
        #expect(Self.find(chapter) { if case .block(.epigraph, _, _) = $0 { true } else { false } })
        #expect(Self.find(chapter) { if case .block(.heading(1), _, _) = $0 { true } else { false } })
        #expect(Self.find(chapter) { node in
            if case .block(.paragraph, let attrs, _) = node { attrs.style.alignment == .center } else { false }
        })
    }

    @Test("Относительные пути разрешаются от каталога главы")
    func relativeLinks() async throws {
        let document = try EPUBDocument(data: try Self.makeEPUB())
        let chapter = try await document.content(of: document.spine[1])
        #expect(Self.find(chapter) { node in
            if case .inline(.link(.internalAnchor(let target)), _) = node { target == "OEBPS/ch1.xhtml" } else { false }
        })
    }

    @Test("Пути EPUB: точки и percent-encoding")
    func pathResolution() {
        #expect(EPUBPath.resolve("../images/a.png", relativeTo: "OEBPS/text") == "OEBPS/images/a.png")
        #expect(EPUBPath.resolve("ch1.xhtml#frag", relativeTo: "OEBPS") == "OEBPS/ch1.xhtml")
        #expect(EPUBPath.resolve("%D0%B0.xhtml", relativeTo: "") == "а.xhtml")
    }

    static func find(_ node: DocumentNode, where predicate: (DocumentNode) -> Bool) -> Bool {
        if predicate(node) { return true }
        switch node {
        case .block(_, _, let children), .inline(_, let children):
            return children.contains { find($0, where: predicate) }
        default:
            return false
        }
    }
}

@Suite("Самодельная разметка (ficbook и подобные)")
struct HomebrewMarkupTests {
    static func chapter(_ body: String) -> DocumentNode {
        let root = MBookXML.XMLReader.parse("<html><body>\(body)</body></html>")
        return XHTMLNodeBuilder.build(root.firstDescendant(named: "body")!, filePath: "ch.xhtml")
    }

    static func paragraphs(_ node: DocumentNode) -> [String] {
        var result: [String] = []
        func walk(_ node: DocumentNode) {
            switch node {
            case .block(.paragraph, _, let children):
                result.append(children.map(\.plainText).joined())
            case .block(_, _, let children), .inline(_, let children):
                children.forEach(walk)
            default: break
            }
        }
        walk(node)
        return result
    }

    @Test("Двойной <br> — граница абзаца, ведущие &nbsp; выбрасываются")
    func doubleBreakSplitsParagraphs() {
        let node = Self.chapter("""
        <div>
            &nbsp;&nbsp;&nbsp;Первый абзац с <i>курсивом</i>.<br />
        <br />
        &nbsp;&nbsp;&nbsp;Второй абзац.<br/>
        <br/>
        </div>
        """)
        #expect(Self.paragraphs(node) == ["Первый абзац с курсивом.", "Второй абзац."])
    }

    @Test("Одиночный <br> остаётся переводом строки внутри абзаца")
    func singleBreakStaysInline() {
        let node = Self.chapter("<p>Строка один<br/>строка два</p>")
        #expect(Self.paragraphs(node) == ["Строка один\u{2028}строка два"])
    }

    @Test("align=\"center\" центрирует абзац")
    func legacyAlignAttribute() {
        let node = Self.chapter("<p align=\"center\" style=\"margin: 0;\">***</p>")
        #expect(EPUBTests.find(node) { node in
            if case .block(.paragraph, let attrs, _) = node { attrs.style.alignment == .center } else { false }
        })
    }
}
