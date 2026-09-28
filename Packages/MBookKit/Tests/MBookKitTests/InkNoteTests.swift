import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookTypeset

@Suite("Рукописные заметки")
struct InkNoteTests {
    /// Сверстанная глава и раскладки всех её страниц — как их видит `PageView`.
    struct Screen {
        let chapter: TypesetChapter
        let layouts: [PageLayout]
        let size: CGSize
    }

    static func screen(fontSize: Double, width: CGFloat, height: CGFloat = 500) -> Screen {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: (0..<14).map { index in
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("Абзац \(index). Достаточно длинный текст, чтобы переносы по словарю появились в разных местах, а строки легли иначе. "),
            ])
        })
        let chapter = AttributedBuilder(settings: ReaderSettings(fontSize: fontSize)).build(.init(
            node: node, spineIndex: 0, columnWidth: Double(width), columnHeight: Double(height), bookLanguage: "ru"
        ))
        let size = CGSize(width: width, height: height)
        let layouts = Paginator().paginate(chapter, columnSize: size).map { PageLayout(page: $0, chapter: chapter, columnSize: size) }
        return Screen(chapter: chapter, layouts: layouts, size: size)
    }

    /// Где стоит фраза: страница и прямоугольник первой строки с ней.
    static func find(_ phrase: String, occurrence: Int = 0, in screen: Screen) throws -> (page: Int, range: NSRange, rect: CGRect) {
        let plain = screen.chapter.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "") as NSString
        var search = NSRange(location: 0, length: plain.length)
        var found = NSRange(location: NSNotFound, length: 0)
        for _ in 0...occurrence {
            found = plain.range(of: phrase, options: [], range: search)
            try #require(found.location != NSNotFound)
            search = NSRange(location: found.location + found.length, length: plain.length - found.location - found.length)
        }
        let bounds = screen.chapter.indices(forPlainOffsets: [found.location, found.location + found.length])
        let range = NSRange(location: bounds[0], length: bounds[1] - bounds[0])
        let page = try #require(screen.layouts.firstIndex { NSLocationInRange(range.location, $0.visibleRange) })
        let rect = try #require(screen.layouts[page].rects(for: range).first)
        return (page, range, rect)
    }

    /// Якорь в смещениях без переносов → диапазон строки вёрстки другой вёрстки.
    static func remap(_ anchor: InkAnchor, from old: TypesetChapter, to new: TypesetChapter) -> NSRange {
        let start = old.plainOffset(for: anchor.range.location)
        let end = old.plainOffset(for: anchor.range.location + anchor.range.length)
        let mapped = new.indices(forPlainOffsets: [start, end])
        return NSRange(location: mapped[0], length: mapped[1] - mapped[0])
    }

    /// Заметка на новой вёрстке: страница и рамка. Страница ровно одна.
    static func place(_ placement: InkPlacement, _ range: NSRange, in screen: Screen) -> (page: Int, frame: InkFrame)? {
        let found = screen.layouts.enumerated().compactMap { index, layout in
            layout.inkFrame(for: placement, anchor: range).map { (index, $0) }
        }
        #expect(found.count <= 1, "заметка встала на две страницы")
        return found.first
    }

    @Test("Привязка и обратный расчёт на той же вёрстке дают ту же рамку")
    func roundTrip() throws {
        let screen = Self.screen(fontSize: 17, width: 320)
        let word = try Self.find("словарю", in: screen)
        let layout = screen.layouts[word.page]
        let cases = [
            word.rect.insetBy(dx: -4, dy: -6),                                  // обводка слова
            CGRect(x: -38, y: word.rect.minY - 10, width: 30, height: 44),      // левое поле
            CGRect(x: 330, y: word.rect.minY, width: 24, height: 20),           // правое поле
            CGRect(x: word.rect.minX, y: word.rect.maxY + 2, width: 80, height: 12), // над строкой
        ]
        for bounds in cases {
            let anchor = try #require(layout.inkAnchor(for: bounds, in: screen.chapter))
            let frame = try #require(layout.inkFrame(for: anchor.placement, anchor: anchor.range))
            #expect(abs(frame.scale - 1) < 0.001)
            #expect(abs(frame.rect.minX - bounds.minX) < 0.5 && abs(frame.rect.maxY - bounds.maxY) < 0.5,
                    "рамка \(frame.rect) вместо \(bounds)")
            #expect(abs(frame.rect.width - bounds.width) < 0.5 && abs(frame.rect.height - bounds.height) < 0.5)
        }
        let over = try #require(layout.inkAnchor(for: cases[0], in: screen.chapter))
        #expect(over.placement.side == .text)
        #expect(screen.chapter.plainText(in: over.range).contains("словар"))
        #expect(layout.inkAnchor(for: cases[1], in: screen.chapter)?.placement.side == .left)
        #expect(layout.inkAnchor(for: cases[2], in: screen.chapter)?.placement.side == .right)
    }

    @Test("Заметка над словом переезжает за ним при смене кегля и ширины и масштабируется")
    func followsTextAfterRelayout() throws {
        let small = Self.screen(fontSize: 15, width: 300)
        let word = try Self.find("словарю", occurrence: 3, in: small)
        let bounds = word.rect.insetBy(dx: -3, dy: -5)
        let anchor = try #require(small.layouts[word.page].inkAnchor(for: bounds, in: small.chapter))

        for (fontSize, width) in [(26.0, 300.0), (20.0, 460.0), (12.0, 220.0)] {
            let large = Self.screen(fontSize: fontSize, width: CGFloat(width))
            let range = Self.remap(anchor, from: small.chapter, to: large.chapter)
            let placed = try #require(Self.place(anchor.placement, range, in: large))
            let target = try Self.find("словарю", occurrence: 3, in: large)
            #expect(placed.page == target.page, "заметка на другой странице, чем её слово")
            // Рамка по-прежнему закрывает слово: то же слово, на той же строке.
            #expect(placed.frame.rect.contains(CGPoint(x: target.rect.midX, y: target.rect.midY)),
                    "\(placed.frame.rect) не закрывает \(target.rect) при кегле \(fontSize)")
            // Масштаб — по высоте строки: крупнее кегль — крупнее рисунок.
            let expected = target.rect.height / word.rect.height
            #expect(abs(placed.frame.scale - min(max(expected, 0.5), 2)) < 0.05)
        }
    }

    @Test("Заметка на полях держится своего поля и строки")
    func marginNoteAfterRelayout() throws {
        let small = Self.screen(fontSize: 15, width: 300)
        let word = try Self.find("Абзац 6", in: small)
        let layout = small.layouts[word.page]
        let bounds = CGRect(x: -34, y: word.rect.minY - 4, width: 28, height: 26)
        let anchor = try #require(layout.inkAnchor(for: bounds, in: small.chapter))
        #expect(anchor.placement.side == .left)
        #expect(small.chapter.plainText(in: anchor.range).hasPrefix("Абзац 6"))

        let wide = Self.screen(fontSize: 22, width: 480)
        let range = Self.remap(anchor, from: small.chapter, to: wide.chapter)
        let placed = try #require(Self.place(anchor.placement, range, in: wide))
        let target = try Self.find("Абзац 6", in: wide)
        #expect(placed.page == target.page)
        // Зазор до колонки — та же доля ширины, рисунок целиком в поле.
        #expect(abs(placed.frame.rect.maxX - (-6.0 / 300 * 480)) < 0.5)
        #expect(placed.frame.rect.maxX < 0)
        // По вертикали — у своей строки.
        #expect(placed.frame.rect.minY < target.rect.maxY && placed.frame.rect.maxY > target.rect.minY)
    }

    @Test("Текст ушёл на другую страницу — заметка вместе с ним")
    func movesToAnotherPage() throws {
        let small = Self.screen(fontSize: 14, width: 320)
        let word = try Self.find("Абзац 5", in: small)
        #expect(word.page == 0)
        let anchor = try #require(small.layouts[0].inkAnchor(for: word.rect.insetBy(dx: -2, dy: -2), in: small.chapter))

        let large = Self.screen(fontSize: 30, width: 320)
        let target = try Self.find("Абзац 5", in: large)
        #expect(target.page > 0)
        let range = Self.remap(anchor, from: small.chapter, to: large.chapter)
        #expect(large.layouts[0].inkFrame(for: anchor.placement, anchor: range) == nil)
        let placed = try #require(Self.place(anchor.placement, range, in: large))
        #expect(placed.page == target.page)
    }

    @Test("Подчёркивание и обводка становятся цитатой, росчерк — нет")
    func marksBecomeHighlights() throws {
        var settings = ReaderSettings(fontSize: 18)
        settings.hyphenation = false
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [
            .text("Мороз и солнце; день чудесный! Ещё ты дремлешь, друг прелестный — пора, красавица, проснись."),
        ])
        let chapter = AttributedBuilder(settings: settings).build(.init(node: node, spineIndex: 0, columnWidth: 320, columnHeight: 500))
        let size = CGSize(width: 320, height: 500)
        let layout = PageLayout(page: Paginator().paginate(chapter, columnSize: size)[0], chapter: chapter, columnSize: size)
        let string = chapter.attributed.string as NSString
        let phrase = string.range(of: "день чудесный")
        let rect = try #require(layout.rects(for: phrase).first)

        // Подчёркивание чуть неровное и чуть короче слов — края прилипают к словам.
        let underline = stride(from: rect.minX + 4, through: rect.maxX - 4, by: 6).enumerated().map { index, x in
            CGPoint(x: x, y: rect.minY - 1 + (index % 2 == 0 ? 0.8 : -0.8))
        }
        let marked = try #require(layout.inkMarkRange(points: underline, in: chapter))
        #expect(string.substring(with: marked) == "день чудесный")

        // Обводка вокруг одного слова.
        let word = string.range(of: "солнце")
        let box = try #require(layout.rects(for: word).first).insetBy(dx: -5, dy: -4)
        let loop = stride(from: 0.0, through: 2 * Double.pi * 1.02, by: 0.2).map {
            CGPoint(x: box.midX + box.width / 2 * CGFloat(cos($0)), y: box.midY + box.height / 2 * CGFloat(sin($0)))
        }
        let circled = try #require(layout.inkMarkRange(points: loop, in: chapter))
        #expect(string.substring(with: circled) == "солнце")

        // Зигзаг поверх строки и короткое тире — это запись, не пометка.
        let zigzag = (0..<12).map { CGPoint(x: rect.minX + CGFloat($0) * 8, y: rect.midY + ($0 % 2 == 0 ? 9 : -9)) }
        #expect(layout.inkMarkRange(points: zigzag, in: chapter) == nil)
        let dash = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.minX + 12, y: rect.minY)]
        #expect(layout.inkMarkRange(points: dash, in: chapter) == nil)
    }

    static func ink(_ id: UUID = UUID(), bytes: [UInt8] = [1, 2, 3], modified: Date? = nil) -> InkNote {
        var note = InkNote(
            id: id, spineIndex: 2, startOffset: 40, endOffset: 47, text: "словарю",
            placement: InkPlacement(side: .text, x: -0.2, dy: -0.3, lineHeight: 21, width: 60, height: 28),
            drawing: Data(bytes), createdAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        note.modifiedAt = modified
        return note
    }

    @Test("Заметки хранятся рядом с аннотациями и сливаются с метками удаления")
    func persistenceAndMerge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let book = UUID()
        let note = Self.ink()
        try await store.save(BookAnnotations(inks: [note]), for: book)
        #expect(await store.annotations(for: book).inks == [note])

        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        let edited = Self.ink(note.id, bytes: [1, 2, 3, 4], modified: t0 + 60)
        let a = BookAnnotations(inks: [note, Self.ink()])
        let b = BookAnnotations(inks: [edited])
        let merged = BookAnnotations.merged(a, b)
        #expect(merged.inks.count == 2)
        #expect(merged.inks.first { $0.id == note.id }?.drawing == edited.drawing)
        #expect(BookAnnotations.merged(b, a) == merged)

        var erased = merged
        erased.removeInks([note.id], at: t0 + 120)
        #expect(!BookAnnotations.merged(erased, a).inks.contains { $0.id == note.id }, "стёртая заметка вернулась")

        let markdown = AnnotationExporter.markdown(title: "Книга", authors: [], annotations: merged, chapterTitle: { "Глава \($0)" })
        #expect(markdown.contains("## Рукописные заметки\n\n- **Глава 2** — «словарю»"))
    }

    @Test("Цвет чернил → цвет цитаты")
    func inkColor() {
        #expect(HighlightColor.nearest(hue: 0.14, saturation: 0.9, brightness: 1) == .yellow)
        #expect(HighlightColor.nearest(hue: 0.33, saturation: 0.8, brightness: 0.8) == .green)
        #expect(HighlightColor.nearest(hue: 0.6, saturation: 0.8, brightness: 0.9) == .blue)
        #expect(HighlightColor.nearest(hue: 0.95, saturation: 0.7, brightness: 0.9) == .pink)
        #expect(HighlightColor.nearest(hue: 0, saturation: 0, brightness: 0) == nil)
    }
}
