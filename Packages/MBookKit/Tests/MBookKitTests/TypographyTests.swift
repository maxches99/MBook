import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import Testing
@testable import MBookTypeset

@Suite("Типографика")
struct TypographyTests {
    static func paragraphStyle(_ chapter: TypesetChapter, at index: Int) -> (indent: CGFloat, spacing: CGFloat) {
        let key = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)
        let style = chapter.attributed.attribute(key, at: index, effectiveRange: nil) as! CTParagraphStyle
        var indent: CGFloat = 0
        var spacing: CGFloat = 0
        CTParagraphStyleGetValueForSpecifier(style, .firstLineHeadIndent, MemoryLayout<CGFloat>.size, &indent)
        CTParagraphStyleGetValueForSpecifier(style, .paragraphSpacing, MemoryLayout<CGFloat>.size, &spacing)
        return (indent, spacing)
    }

    @Test("Красная строка и интервал читателя перекрывают книжные, заголовок не трогают")
    func paragraphOverrides() throws {
        let book = TypesetTests.chapter(paragraphs: 3)
        let paragraph = try #require(book.anchors["p1"])
        #expect(Self.paragraphStyle(book, at: paragraph).indent == CGFloat(1.2 * 19), "книжный отступ 1,2 кегля")

        var settings = ReaderSettings()
        settings.paragraphIndent = 2
        settings.paragraphSpacing = 0.5
        let own = TypesetTests.chapter(paragraphs: 3, settings: settings)
        let style = Self.paragraphStyle(own, at: try #require(own.anchors["p1"]))
        #expect(style.indent == 38)
        #expect(style.spacing == 9.5)
        #expect(Self.paragraphStyle(own, at: try #require(own.anchors["h1"])).indent == 0, "у заголовка отступа нет")

        // Смена отступа — другая разбивка: старый кэш страниц не годится.
        #expect(ReaderSettings().layoutSignature(columnSize: TypesetTests.columnSize)
            != settings.layoutSignature(columnSize: TypesetTests.columnSize))
    }

    static func quotes(hanging: Bool) -> (TypesetChapter, PageLayout) {
        var settings = ReaderSettings(hyphenation: false)
        settings.hangingPunctuation = hanging
        settings.paragraphIndent = 0
        // Много коротких слов с запятыми и кавычками: какие-то строки обязательно
        // начнутся с «ёлочки» и закончатся запятой.
        let text = (0..<60).map { _ in "«слово», ещё," }.joined(separator: " ")
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [.text(text)]),
        ])
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 400, columnHeight: 600, bookLanguage: "ru"
        ))
        let page = Paginator().paginate(chapter, columnSize: CGSize(width: 400, height: 600))[0]
        return (chapter, PageLayout(page: page, chapter: chapter, columnSize: CGSize(width: 400, height: 600)))
    }

    @Test("Висячая пунктуация: «ёлочки» уходят влево за край, запятые — вправо")
    func hanging() {
        let (chapter, plain) = Self.quotes(hanging: false)
        let (_, hung) = Self.quotes(hanging: true)
        let string = chapter.attributed.string as NSString
        #expect(plain.origins.allSatisfy { $0.x >= 0 })

        var leftHung = 0
        var rightHung = 0
        for (index, line) in hung.lines.enumerated() {
            let range = CTLineGetStringRange(line)
            if string.character(at: range.location) == 0x00AB {
                #expect(hung.origins[index].x < -2, "строка с «ёлочки» должна начинаться левее края")
                leftHung += 1
            }
            var last = range.location + range.length - 1
            while last > range.location, string.character(at: last) == 0x20 { last -= 1 }
            if string.character(at: last) == 0x2C, index < hung.lines.count - 1 {
                // Буквы перед запятой — по правому краю, сама запятая — за ним.
                let comma = hung.rects(for: NSRange(location: last, length: 1))[0]
                #expect(comma.maxX > 400.5, "запятая должна висеть за правым краем")
                #expect(abs(comma.minX - 400) < 1.5, "буква перед запятой — ровно по краю")
                rightHung += 1
            }
        }
        #expect(leftHung > 0)
        #expect(rightHung > 0)
        // Разбивка на строки не меняется.
        #expect(hung.lines.map { CTLineGetStringRange($0).location } == plain.lines.map { CTLineGetStringRange($0).location })
    }

    @Test("Свой шрифт: ставится, верстает, удаляется")
    func customFont() throws {
        let source = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Andale Mono.ttf")
        try #require(FileManager.default.fileExists(atPath: source.path))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fonts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = FontLibrary(directory: directory)

        let families = try library.install(from: source)
        #expect(families == ["Andale Mono"])
        #expect(library.families == ["Andale Mono"])
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Andale Mono.ttf").path))

        #expect(throws: FontLibrary.FontError.self) {
            let junk = directory.appendingPathComponent("junk.ttf")
            try Data("не шрифт".utf8).write(to: junk)
            try library.install(from: junk)
        }

        library.remove(family: "Andale Mono")
        #expect(library.families.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Andale Mono.ttf").path))
    }
}
