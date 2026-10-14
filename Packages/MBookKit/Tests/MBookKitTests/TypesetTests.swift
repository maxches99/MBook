import CoreGraphics
import CoreText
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

    @Test("Перевод позиций двоичным поиском совпадает с проходом по главе")
    func plainOffsetsMatchScan() {
        var settings = ReaderSettings()
        settings.hyphenation = true
        let chapter = Self.chapter(paragraphs: 12, settings: settings)
        let string = chapter.attributed.string as NSString
        #expect(chapter.softHyphenPositions.count > 20, "в главе должны быть переносы")

        // Эталон — прежняя реализация: посимвольный проход.
        func scanPlain(_ index: Int) -> Int {
            (0..<min(index, string.length)).filter { string.character(at: $0) != 0x00AD }.count
        }
        func scanIndex(_ offset: Int) -> Int {
            var index = 0, plain = 0
            while index < string.length, plain < offset {
                if string.character(at: index) != 0x00AD { plain += 1 }
                index += 1
            }
            // Переносы вплотную перед символом — ещё до него.
            while index < string.length, string.character(at: index) == 0x00AD { index += 1 }
            return index
        }
        for index in stride(from: 0, through: string.length, by: 7) {
            #expect(chapter.plainOffset(for: index) == scanPlain(index))
        }
        for position in chapter.softHyphenPositions.prefix(30) {
            for index in [position - 1, position, position + 1] where index >= 0 {
                #expect(chapter.plainOffset(for: index) == scanPlain(index))
            }
        }
        let plainLength = scanPlain(string.length)
        #expect(chapter.plainLength == plainLength)
        for offset in stride(from: 0, through: plainLength + 5, by: 5) {
            #expect(chapter.index(forPlainOffset: offset) == scanIndex(offset))
        }
        #expect(chapter.indices(forPlainOffsets: [40, 0, 300]) == [scanIndex(40), 0, scanIndex(300)])
    }

    @Test("Страница, начатая после переноса, открывается сама, а не предыдущая")
    func pageAfterHyphenBreak() {
        var settings = ReaderSettings()
        settings.hyphenation = true
        let chapter = Self.chapter(paragraphs: 60, settings: settings)
        let pages = Paginator().paginate(chapter, columnSize: Self.columnSize)
        let string = chapter.attributed.string as NSString
        let broken = pages.enumerated().filter { _, page in
            page.range.location > 0 && string.character(at: page.range.location - 1) == 0x00AD
        }
        #expect(!broken.isEmpty, "нужна страница, разорванная на переносе")
        for (index, page) in broken {
            // Так сохраняется и восстанавливается место чтения.
            let saved = chapter.plainOffset(for: page.range.location)
            let restored = chapter.index(forPlainOffset: saved)
            #expect(Paginator.pageIndex(for: restored, in: pages) == index)
        }
    }

    @Test("Наверху страницы нет одинокой последней строки абзаца", arguments: [480.0, 520.0, 560.0, 600.0])
    func noWidows(height: Double) {
        // Абзацы разной длины: так разрыв рано или поздно попадает на предпоследнюю строку.
        var children: [DocumentNode] = []
        for index in 0..<60 {
            let words = 18 + (index * 37) % 70
            children.append(.block(.paragraph, attrs: NodeAttributes(), children: [
                .text((0..<words).map { "слово\($0 % 7)" }.joined(separator: " ") + "."),
            ]))
        }
        let column = CGSize(width: 320, height: height)
        let chapter = AttributedBuilder(settings: ReaderSettings()).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: children), spineIndex: 0,
            columnWidth: column.width, columnHeight: column.height, bookLanguage: "ru"
        ))
        let pages = Paginator().paginate(chapter, columnSize: column)
        let framesetter = CTFramesetterCreateWithAttributedString(chapter.attributed)
        let path = CGPath(rect: CGRect(origin: .zero, size: column), transform: nil)
        func lineStarts(_ page: PageBox) -> [Int] {
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: page.range.location, length: page.range.length), path, nil)
            return ((CTFrameGetLines(frame) as? [CTLine]) ?? []).map { Int(CTLineGetStringRange($0).location) }
        }

        var pulledBack = 0
        for index in pages.indices.dropFirst() {
            let page = pages[index]
            guard let paragraph = chapter.breaks.first(where: { $0.location < page.range.location && $0.end > page.range.location })
            else { continue }
            let here = lineStarts(page).filter { $0 < paragraph.end }.count
            let before = lineStarts(pages[index - 1]).filter { $0 >= paragraph.location }.count
            #expect(!(here == 1 && before >= 3), "страница \(index): одинокая строка, а на прошлой \(before) строк абзаца")
            if here == 2 { pulledBack += 1 }
        }
        #expect(pulledBack > 0, "правило ни разу не понадобилось — тест ничего не проверяет")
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
        // Переносы Ляна (ADR-105) ставят мягкие дефисы и в «Абзац».
        #expect(chapter.attributed.string.dropFirst(offset).replacingOccurrences(of: "\u{00AD}", with: "").hasPrefix("Абзац номер 3"))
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
