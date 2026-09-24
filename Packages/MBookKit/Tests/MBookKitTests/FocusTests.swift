import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import Testing
@testable import MBookTypeset

@Suite("Фокус: опорные буквы и линейка")
struct FocusTests {
    static func build(_ text: String, settings: ReaderSettings) -> TypesetChapter {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [.text(text)]),
        ])
        return AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 400, columnHeight: 600, bookLanguage: "ru"
        ))
    }

    static func isBold(_ chapter: TypesetChapter, at index: Int) -> Bool {
        let key = NSAttributedString.Key(kCTFontAttributeName as String)
        let font = chapter.attributed.attribute(key, at: index, effectiveRange: nil) as! CTFont
        return CTFontGetSymbolicTraits(font).contains(.traitBold)
    }

    @Test("Опорные буквы: начало слова жирное, текст и позиции те же")
    func bionic() {
        let text = "Мороз и солнце, день чудесный"
        let plain = Self.build(text, settings: ReaderSettings(hyphenation: false))
        var settings = ReaderSettings(hyphenation: false)
        settings.bionic = true
        let bold = Self.build(text, settings: settings)
        #expect(bold.attributed.string == plain.attributed.string)

        // «Мороз» — 5 букв: жирные первые две.
        #expect(Self.isBold(bold, at: 0))
        #expect(Self.isBold(bold, at: 1))
        #expect(!Self.isBold(bold, at: 2))
        // «и» — одна буква: не трогаем.
        let conjunction = (bold.attributed.string as NSString).range(of: " и ").location + 1
        #expect(!Self.isBold(bold, at: conjunction))
        #expect(!Self.isBold(plain, at: 0))
        #expect(settings.layoutSignature(columnSize: .init(width: 400, height: 600))
            != ReaderSettings(hyphenation: false).layoutSignature(columnSize: .init(width: 400, height: 600)))
    }

    @Test("Опорные буквы с переносами: слово с мягким переносом — одно слово")
    func bionicWithHyphens() {
        var settings = ReaderSettings()
        settings.bionic = true
        let chapter = Self.build("Достопримечательность", settings: settings)
        let string = chapter.attributed.string as NSString
        // 21 буква → 9 жирных; мягкие переносы внутри не считаются буквами.
        var boldLetters = 0
        for index in 0..<string.length where string.character(at: index) != 0x00AD && string.character(at: index) != 0x0A {
            if Self.isBold(chapter, at: index) { boldLetters += 1 }
        }
        #expect(boldLetters == 9)
    }

    @Test("Строка линейки раскладывается по колонкам разворота")
    func localFocus() {
        let counts = [20, 18]
        #expect(PageRendererFocus.local(0, counts) == .init(column: 0, line: 0))
        #expect(PageRendererFocus.local(19, counts) == .init(column: 0, line: 19))
        #expect(PageRendererFocus.local(20, counts) == .init(column: 1, line: 0))
        #expect(PageRendererFocus.local(-1, counts) == .init(column: 1, line: 17), "-1 — последняя строка экрана")
        #expect(PageRendererFocus.local(500, counts) == .init(column: 1, line: 17))
        #expect(PageRendererFocus.local(nil, counts) == nil)
    }

    @Test("Линейка приглушает остальные строки")
    func dimming() throws {
        let chapter = Self.build(String(repeating: "Строка текста для проверки линейки. ", count: 30), settings: ReaderSettings(hyphenation: false))
        let size = CGSize(width: 400, height: 600)
        let page = Paginator().paginate(chapter, columnSize: size)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: size)
        func ink(focus: Int?) -> (first: Int, second: Int) {
            let context = CGContext(data: nil, width: 400, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            PageRenderer().draw(layout: layout, chapter: chapter, in: context, theme: .light, images: [:], focusLine: focus)
            let image = context.makeImage()!
            let data = CFDataGetBytePtr(image.dataProvider!.data)!
            func darkPixels(inLine line: Int) -> Int {
                let rect = layout.rects(for: NSRange(location: CTLineGetStringRange(layout.lines[line]).location, length: 10))[0]
                var count = 0
                for y in Int(rect.minY)..<Int(rect.maxY) {
                    for x in Int(rect.minX)..<Int(rect.maxX) {
                        let row = image.height - 1 - y
                        if data[row * image.bytesPerRow + x * 4] < 100 { count += 1 }
                    }
                }
                return count
            }
            return (darkPixels(inLine: 0), darkPixels(inLine: 1))
        }
        let none = ink(focus: nil)
        let focused = ink(focus: 0)
        #expect(focused.first == none.first, "строка линейки — как без линейки")
        #expect(focused.second < none.second / 4, "соседняя строка должна поблёкнуть")
    }
}

/// Тонкая обёртка для теста: та же функция, что у страниц iPhone и Mac.
enum PageRendererFocus {
    struct Focus: Equatable { let column: Int; let line: Int }
    static func local(_ line: Int?, _ counts: [Int]) -> Focus? {
        PageFocus.local(line, lineCounts: counts).map { Focus(column: $0.column, line: $0.line) }
    }
}
