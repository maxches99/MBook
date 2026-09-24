import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookTypeset

@Suite("Поиск по книге")
struct SearchTests {
    @Test("Регистр и «ё» не важны")
    func foldsCaseAndYo() {
        let text = "Ещё раз: ЕЩЕ раз, а потом ещё."
        let hits = BookSearch.hits(in: text, query: "еще", spineIndex: 0)
        #expect(hits.map(\.characterOffset) == [0, 9, 26])
    }

    @Test("Совпадение подсвечено во фрагменте")
    func snippetHighlight() {
        let text = String(repeating: "слово ", count: 30) + "находка" + String(repeating: " слово", count: 30)
        let hit = try! #require(BookSearch.hits(in: text, query: "находка", spineIndex: 3).first)
        #expect(hit.spineIndex == 3)
        #expect(hit.snippet.hasPrefix("…"))
        #expect(hit.snippet.hasSuffix("…"))
        #expect((hit.snippet as NSString).substring(with: hit.highlight) == "находка")
        // Фрагмент начинается с целого слова, а не с обрывка.
        #expect(hit.snippet.dropFirst().hasPrefix("слово"))
    }

    @Test("Короткий запрос и лимит")
    func shortQueryAndLimit() {
        #expect(BookSearch.hits(in: "а а а", query: "а", spineIndex: 0).isEmpty)
        #expect(BookSearch.hits(in: "аб аб аб аб", query: "аб", spineIndex: 0, limit: 2).count == 2)
    }

    /// Главное свойство: смещение из поиска ведёт ровно на найденный текст
    /// в главе, сверстанной для показа — с переносами и картинками.
    @Test("Смещение совпадения указывает в строку вёрстки")
    func offsetsMatchTypesetChapter() async throws {
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info><book-title>Проба</book-title><lang>ru</lang></title-info></description>
        <body><section id="s1"><title><p>Глава</p></title>
        <p>Длинное предложение, которое обязательно получит переносы по словарю.</p>
        <image l:href="#pic.png"/>
        <p>После картинки идёт <emphasis>искомое</emphasis> слово, и ещё раз ИСКОМОЕ в конце.</p>
        </section></body>
        <binary id="pic.png" content-type="image/png">iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==</binary>
        </FictionBook>
        """
        let document = try FB2Document(data: Data(fb2.utf8))
        let settings = ReaderSettings()
        #expect(settings.hyphenation)

        var hits: [SearchHit] = []
        for await progress in await BookSearchService(document: document, settings: settings).search("искомое") {
            hits = progress.hits
        }
        #expect(hits.count == 2)

        let service = TypesetService(document: document, settings: settings, columnSize: CGSize(width: 300, height: 500))
        let chapter = try await service.chapter(at: 0)
        #expect(chapter.typeset.attributed.string.contains("\u{00AD}"))
        #expect(!chapter.images.isEmpty)

        let string = chapter.typeset.attributed.string as NSString
        for hit in hits {
            let start = chapter.typeset.index(forPlainOffset: hit.characterOffset)
            let end = chapter.typeset.index(forPlainOffset: hit.characterOffset + hit.length)
            let found = string.substring(with: NSRange(location: start, length: end - start))
                .replacingOccurrences(of: "\u{00AD}", with: "")
            #expect(found.lowercased() == "искомое")
        }
    }

    @Test("Картинка без ресурса не сдвигает текст")
    func missingImageKeepsLength() {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .image(ResourceRef("нет-такой"), alt: "подпись", intrinsicSize: nil),
            .block(.paragraph, attrs: NodeAttributes(), children: [.text("текст")]),
        ])
        var settings = ReaderSettings()
        settings.hyphenation = false
        let withSize = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500,
            imageSizes: ["нет-такой": CGSize(width: 10, height: 10)]
        ))
        let without = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500
        ))
        #expect(withSize.attributed.string == without.attributed.string)
    }
}

@Suite("Кто это: упоминания имени")
struct MentionTests {
    @Test("Основа имени: падежи находятся, короткие имена не режутся")
    func stem() {
        #expect(BookSearch.stem("Наташу") == "Наташ")
        #expect(BookSearch.stem("Болконский") == "Болконск")
        #expect(BookSearch.stem("Пьер") == "Пьер")
        #expect(BookSearch.stem("Анна") == "Анна", "короче пяти букв — как есть")
        #expect(BookSearch.stem("«Долохова»,") == "Долохов")
        #expect(BookSearch.stem("Андрей Болконский") == "Андрей Болконский")
    }

    @Test("Упоминание — с начала слова: «Анна» не находится в «Жанна»")
    func wordStart() {
        let text = "Жанна пришла. Потом Анна, за ней снова Анна."
        let hits = BookSearch.hits(in: text, query: "Анна", spineIndex: 0).filter(BookSearch.startsWord)
        #expect(hits.count == 2)
        #expect(hits.first?.characterOffset == (text as NSString).range(of: "Потом Анна").location + 6)
        let forms = BookSearch.hits(in: "Наташа, Наташу, Наташей", query: BookSearch.stem("Наташей"), spineIndex: 0)
        #expect(forms.count == 3)
    }
}
