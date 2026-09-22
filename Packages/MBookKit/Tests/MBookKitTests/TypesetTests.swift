import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookTypeset

@Suite("Вёрстка и пагинация")
struct TypesetTests {
    static let columnSize = CGSize(width: 320, height: 520)

    static func chapter(paragraphs: Int = 40, settings: ReaderSettings = ReaderSettings()) -> TypesetChapter {
        var children: [DocumentNode] = [
            .block(.heading(level: 1), attrs: NodeAttributes(id: "h1"), children: [.text("Заголовок главы")]),
        ]
        for index in 0..<paragraphs {
            var style = ComputedStyle()
            style.firstLineIndent = 1.2
            children.append(.block(
                .paragraph,
                attrs: NodeAttributes(id: "p\(index)", style: style),
                children: [.text("Абзац номер \(index). " + String(repeating: "Довольно длинное предложение для проверки переносов и разрывов. ", count: 3))]
            ))
        }
        let node = DocumentNode.block(.section(id: "s1"), attrs: NodeAttributes(id: "s1"), children: children)
        return AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0,
            columnWidth: columnSize.width, columnHeight: columnSize.height,
            bookLanguage: "ru"
        ))
    }

    @Test("Страницы покрывают главу без дыр и пересечений")
    func coverage() {
        let chapter = Self.chapter()
        let pages = Paginator().paginate(chapter, columnSize: Self.columnSize)
        #expect(pages.count > 1)

        var expected = 0
        for page in pages {
            #expect(page.range.location == expected)
            #expect(page.range.length > 0)
            expected = page.range.location + page.range.length
        }
        #expect(expected == chapter.length)
    }

    @Test("Повторный прогон даёт тот же результат")
    func deterministic() {
        let chapter = Self.chapter()
        let first = Paginator().paginate(chapter, columnSize: Self.columnSize)
        let second = Paginator().paginate(chapter, columnSize: Self.columnSize)
        #expect(first == second)
    }

    @Test("Заголовок не остаётся последней строкой страницы")
    func keepWithNext() {
        let chapter = Self.chapter()
        let pages = Paginator().paginate(chapter, columnSize: Self.columnSize)
        let headingBreaks = chapter.breaks.filter(\.keepWithNext)
        #expect(!headingBreaks.isEmpty)
        for page in pages.dropLast() {
            let end = page.range.location + page.range.length
            // Разрыв не должен приходиться ровно на конец блока с keepWithNext.
            #expect(!headingBreaks.contains { $0.end == end })
        }
    }

    @Test("Мягкие переносы не попадают в смещения позиции")
    func plainOffsets() {
        var settings = ReaderSettings()
        settings.hyphenation = true
        let chapter = Self.chapter(paragraphs: 3, settings: settings)
        #expect(chapter.plainLength <= chapter.length)
        #expect(chapter.plainOffset(for: chapter.index(forPlainOffset: 50)) == 50)
        #expect(!chapter.attributed.string.isEmpty)
    }

    @Test("Смена кегля меняет разбивку, но не содержимое")
    func resizing() {
        let small = Self.chapter(settings: ReaderSettings(fontSize: 15))
        let large = Self.chapter(settings: ReaderSettings(fontSize: 26))
        let smallPages = Paginator().paginate(small, columnSize: Self.columnSize)
        let largePages = Paginator().paginate(large, columnSize: Self.columnSize)
        #expect(largePages.count > smallPages.count)
        #expect(small.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "")
            == large.attributed.string.replacingOccurrences(of: "\u{00AD}", with: ""))
    }

    @Test("Якоря блоков ведут внутрь текста")
    func anchors() {
        let chapter = Self.chapter(paragraphs: 5)
        #expect(chapter.anchors["p3"] != nil)
        let offset = try! #require(chapter.anchors["p3"])
        #expect(chapter.attributed.string.dropFirst(offset).hasPrefix("Абзац номер 3"))
    }

    @Test("Ключ кэша пагинации меняется вместе с настройками")
    func layoutSignature() {
        let base = ReaderSettings()
        var other = base
        other.fontSize += 1
        #expect(base.layoutSignature(columnSize: Self.columnSize) != other.layoutSignature(columnSize: Self.columnSize))
    }
}

@Suite("Переносы")
struct HyphenationTests {
    private func build(hyphenation: Bool, language: String?) -> TypesetChapter {
        var settings = ReaderSettings()
        settings.hyphenation = hyphenation
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [
            .text("Этот файл лежит внутри приложения и добавляется в библиотеку одной кнопкой."),
        ])
        return AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 320, columnHeight: 520, bookLanguage: language
        ))
    }

    @Test("Мягкие переносы появляются в тексте, когда включены")
    func inserted() {
        let on = build(hyphenation: true, language: "ru")
        let off = build(hyphenation: false, language: "ru")
        #expect(on.attributed.string.contains("\u{00AD}"))
        #expect(!off.attributed.string.contains("\u{00AD}"))
    }
}

@Suite("Пробелы вокруг инлайнов")
struct InlineSpacingTests {
    @Test("Пробел между текстом и курсивом не теряется")
    func spacesArePreserved() {
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [
            .text("Абзац с "),
            .inline(.emphasis, children: [.text("курсивом")]),
            .text(", "),
            .inline(.strong, children: [.text("полужирным")]),
            .text(" и ссылкой."),
        ])
        var settings = ReaderSettings()
        settings.hyphenation = false
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 320, columnHeight: 520
        ))
        #expect(chapter.attributed.string.hasPrefix("Абзац с курсивом, полужирным и ссылкой."))
    }

    @Test("Ведущий пробел абзаца выбрасывается")
    func leadingSpaceDropped() {
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [.text("\n   Начало абзаца")])
        var settings = ReaderSettings()
        settings.hyphenation = false
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 320, columnHeight: 520
        ))
        #expect(chapter.attributed.string.hasPrefix("Начало"))
    }
}
