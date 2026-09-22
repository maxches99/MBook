import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookTypeset

@Suite("Закладки и цитаты")
struct AnnotationTests {
    @Test("Аннотации сохраняются рядом с книгой и читаются обратно")
    func persistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lib-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let book = UUID()

        #expect(await store.annotations(for: book) == BookAnnotations())
        // ISO-8601 в JSON хранит дату с точностью до секунды — берём целые секунды.
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let annotations = BookAnnotations(
            bookmarks: [Bookmark(spineIndex: 2, characterOffset: 140, preview: "Начало страницы", createdAt: date)],
            highlights: [Highlight(spineIndex: 3, startOffset: 10, endOffset: 25, text: "цитата",
                                   color: .green, note: "мысль", createdAt: date)]
        )
        try await store.save(annotations, for: book)
        #expect(await store.annotations(for: book) == annotations)
    }

    @Test("Экспорт в Markdown: цитаты по главам, заметки, закладки")
    func markdownExport() {
        let annotations = BookAnnotations(
            bookmarks: [Bookmark(spineIndex: 1, characterOffset: 0, preview: "Первые слова", note: "вернуться")],
            highlights: [
                Highlight(spineIndex: 2, startOffset: 50, endOffset: 60, text: "Вторая цитата"),
                Highlight(spineIndex: 2, startOffset: 5, endOffset: 15, text: "Первая цитата", note: "важно"),
            ]
        )
        let markdown = AnnotationExporter.markdown(
            title: "Книга", authors: ["Автор"], annotations: annotations,
            chapterTitle: { "Глава \($0)" }
        )
        #expect(markdown.hasPrefix("# Книга\n_Автор_"))
        #expect(markdown.contains("### Глава 2\n\n> Первая цитата\n\nЗаметка: важно\n\n> Вторая цитата"))
        #expect(markdown.contains("- **Глава 1** — Первые слова _(вернуться)_"))
    }

    static func chapter(fontSize: Double) -> TypesetChapter {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: (0..<12).map { index in
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("Абзац \(index). Достаточно длинный текст, чтобы переносы по словарю появились в разных местах. "),
            ])
        })
        return AttributedBuilder(settings: ReaderSettings(fontSize: fontSize)).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500, bookLanguage: "ru"
        ))
    }

    /// Цитата хранит смещения без мягких переносов: при другом кегле переносы
    /// встают в другие места, а цитата обязана указывать на тот же текст.
    @Test("Цитата переживает смену кегля")
    func highlightSurvivesRelayout() {
        let small = Self.chapter(fontSize: 15)
        let large = Self.chapter(fontSize: 27)
        let plainSmall = small.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "") as NSString
        let target = plainSmall.range(of: "переносы по словарю появились")

        // Выделение на мелком кегле — в координатах строки вёрстки (с переносами).
        let bounds = small.indices(forPlainOffsets: [target.location, target.location + target.length])
        let selection = NSRange(location: bounds[0], length: bounds[1] - bounds[0])
        let start = small.plainOffset(for: selection.location)
        let end = small.plainOffset(for: selection.location + selection.length)

        let mapped = large.indices(forPlainOffsets: [start, end])
        let text = large.plainText(in: NSRange(location: mapped[0], length: mapped[1] - mapped[0]))
        #expect(text == "переносы по словарю появились")
        #expect(large.attributed.string.contains("\u{00AD}"))
    }

    @Test("Пакетный перевод смещений совпадает с поштучным")
    func batchedOffsets() {
        let chapter = Self.chapter(fontSize: 19)
        let offsets = [900, 0, 37, 512, chapter.plainLength]
        #expect(chapter.indices(forPlainOffsets: offsets) == offsets.map { chapter.index(forPlainOffset: $0) })
    }

    @Test("Пересечение цитат учитывает главу и границы")
    func overlap() {
        let highlight = Highlight(spineIndex: 1, startOffset: 10, endOffset: 20, text: "x")
        #expect(highlight.overlaps(spineIndex: 1, start: 15, end: 30))
        #expect(!highlight.overlaps(spineIndex: 1, start: 20, end: 30))
        #expect(!highlight.overlaps(spineIndex: 2, start: 12, end: 14))
    }

    @Test("Слово под пальцем и позиция между символами")
    func wordHitTesting() throws {
        var settings = ReaderSettings()
        settings.hyphenation = false
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [.text("Мороз и солнце; день чудесный!")])
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500
        ))
        let page = Paginator().paginate(chapter, columnSize: CGSize(width: 300, height: 500))[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: CGSize(width: 300, height: 500))
        let string = chapter.attributed.string as NSString
        let target = string.range(of: "солнце")
        let rect = try #require(layout.rects(for: target).first)

        let word = try #require(layout.wordRange(at: CGPoint(x: rect.midX, y: rect.midY), in: chapter))
        #expect(string.substring(with: word) == "солнце")
        // Точка ниже текста прижимается к ближайшей строке.
        #expect(layout.stringIndex(at: CGPoint(x: rect.minX + 1, y: -100)) != nil)
    }

    @Test("Слово с мягкими переносами и дефисом выделяется целиком")
    func wordWithSoftHyphens() throws {
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [
            .text("— Послушай, Жан-Себастьян, достопримечательность."),
        ])
        let chapter = AttributedBuilder(settings: ReaderSettings()).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500, bookLanguage: "ru"
        ))
        #expect(chapter.attributed.string.contains("\u{00AD}"))
        let page = Paginator().paginate(chapter, columnSize: CGSize(width: 300, height: 500))[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: CGSize(width: 300, height: 500))
        for word in ["Послушай", "Жан-Себастьян", "достопримечательность"] {
            let plain = chapter.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "") as NSString
            let target = plain.range(of: word)
            let bounds = chapter.indices(forPlainOffsets: [target.location + target.length - 2])
            let rect = try #require(layout.rects(for: NSRange(location: bounds[0], length: 1)).first)
            let found = try #require(layout.wordRange(at: CGPoint(x: rect.midX, y: rect.midY), in: chapter))
            #expect(chapter.plainText(in: found) == word)
        }
    }
}
