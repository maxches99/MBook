import Foundation
import Testing
@testable import MBookXML

@Suite("Терпимый разбор разметки")
struct MarkupTests {
    @Test("Незакрытые теги не ломают дерево")
    func unclosedTags() {
        let element = XMLReader.parse("<body><p>раз<p>два</body>")
        let body = element.firstChild(named: "body")
        #expect(body != nil)
        #expect(body?.descendants(named: "p").count == 2)
        #expect(body?.text.contains("раз") == true)
        #expect(body?.text.contains("два") == true)
    }

    @Test("Префиксы пространств имён отбрасываются")
    func namespaces() {
        let element = XMLReader.parse("<dc:title xml:lang=\"ru\">Заглавие</dc:title>")
        #expect(element.firstChild(named: "title")?.text == "Заглавие")
        #expect(element.firstChild(named: "title")?["lang"] == "ru")
    }

    @Test("Комментарии, CDATA и DOCTYPE пропускаются")
    func skippedConstructs() {
        let source = """
        <!DOCTYPE html PUBLIC "-//W3C//DTD" [ <!ENTITY x "y"> ]>
        <html><!-- комментарий --><body><p><![CDATA[сырой <текст>]]></p></body></html>
        """
        let element = XMLReader.parse(source)
        #expect(element.firstDescendant(named: "p")?.text == "сырой <текст>")
    }

    @Test("Сущности раскрываются, включая числовые и HTML-ные")
    func entities() {
        #expect(Entities.decode("a &amp; b &mdash; c &#1071; &#x42F; &nosuch;") == "a & b — c Я Я &nosuch;")
    }

    @Test("Одиночный < не считается тегом")
    func looseAngleBracket() {
        let element = XMLReader.parse("<p>5 < 7 и 9 > 3</p>")
        #expect(element.firstChild(named: "p")?.text.contains("5") == true)
    }
}
