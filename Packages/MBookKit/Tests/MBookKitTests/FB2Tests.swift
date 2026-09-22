import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2

@Suite("FB2")
struct FB2Tests {
    static func sample(encodingName: String = "utf-8") -> String {
        """
        <?xml version="1.0" encoding="\(encodingName)"?>
        <FictionBook xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info>
        <book-title>Тестовая книга</book-title>
        <author><first-name>Иван</first-name><last-name>Петров</last-name></author>
        <lang>ru</lang>
        <sequence name="Серия" number="2"/>
        </title-info></description>
        <body>
        <section id="s1"><title><p>Глава первая</p></title>
        <p>Первый абзац с <emphasis>курсивом</emphasis> и <strong>жирным</strong>.</p>
        <empty-line/>
        <p>Второй абзац<a l:href="#n1" type="note">[1]</a>.</p>
        </section>
        <section id="s2"><title><p>Глава вторая</p></title>
        <poem><stanza><v>Мороз и солнце; день чудесный!</v><v>Ещё ты дремлешь, друг прелестный —</v></stanza></poem>
        </section>
        </body>
        <body name="notes"><section id="n1"><p>Это сноска.</p></section></body>
        </FictionBook>
        """
    }

    @Test("Метаданные, главы и оглавление")
    func parsing() async throws {
        let document = try FB2Document(data: Data(Self.sample().utf8))
        #expect(document.metadata.title == "Тестовая книга")
        #expect(document.metadata.authors == ["Иван Петров"])
        #expect(document.metadata.series == "Серия")
        #expect(document.metadata.seriesIndex == 2)
        #expect(document.spine.count == 2)
        #expect(document.toc.map(\.title) == ["Глава первая", "Глава вторая"])
        #expect(document.footnotes["n1"]?.plainText.contains("Это сноска") == true)
    }

    @Test("Структура главы: заголовок, абзацы, стихи")
    func chapterStructure() async throws {
        let document = try FB2Document(data: Data(Self.sample().utf8))
        let first = try await document.content(of: document.spine[0])
        #expect(first.plainText.contains("Первый абзац с курсивом"))

        let second = try await document.content(of: document.spine[1])
        #expect(second.plainText.contains("Мороз и солнце"))
        #expect(Self.containsVerse(second))
    }

    static func containsVerse(_ node: DocumentNode) -> Bool {
        switch node {
        case .block(.verse, _, _): return true
        case .block(_, _, let children), .inline(_, let children): return children.contains(where: containsVerse)
        default: return false
        }
    }

    @Test("windows-1251 без BOM читается по декларации")
    func cp1251() throws {
        let text = Self.sample(encodingName: "windows-1251")
        let data = text.data(using: FB2Encoding.windows1251)
        let document = try FB2Document(data: try #require(data))
        #expect(document.metadata.title == "Тестовая книга")
    }

    @Test("Соврамшая декларация не мешает: utf-8 внутри, cp1251 в заголовке")
    func lyingDeclaration() throws {
        // Объявлено windows-1251, на деле utf-8: декодируем как объявлено, но
        // книга всё равно должна открыться и не уронить парсер.
        let document = try FB2Document(data: Data(Self.sample(encodingName: "windows-1251").utf8))
        #expect(!document.spine.isEmpty)
    }
}
