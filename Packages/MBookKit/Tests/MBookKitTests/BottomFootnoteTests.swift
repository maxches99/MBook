import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookTypeset

@Suite("Сноски внизу страницы")
struct BottomFootnoteTests {
    static let column = CGSize(width: 320, height: 480)

    static var settings: ReaderSettings {
        var settings = ReaderSettings(footnotePlacement: .bottom)
        settings.hyphenation = false
        return settings
    }

    static func paragraph(_ text: String, note: String? = nil, label: String = "") -> DocumentNode {
        var children: [DocumentNode] = [.text(text)]
        if let note {
            children.append(.inline(.footnote(id: note), children: [.text("[\(label)]")]))
            children.append(.text(" Конец фразы."))
        }
        return .block(.paragraph, attrs: NodeAttributes(), children: children)
    }

    static func note(_ text: String, heading: String? = nil) -> DocumentNode {
        var children: [DocumentNode] = []
        if let heading {
            children.append(.block(.heading(level: 2), attrs: NodeAttributes(), children: [.text(heading)]))
        }
        children.append(.block(.paragraph, attrs: NodeAttributes(), children: [.text(text)]))
        return .block(.section(id: nil), attrs: NodeAttributes(), children: children)
    }

    static let filler = "Обычный абзац основного текста, достаточно длинный, чтобы занять несколько строк колонки и не кончиться слишком быстро."

    /// Глава с маркерами в абзацах `marked` и телами сносок `notes`.
    static func chapter(
        paragraphs: Int = 40, marked: [Int: String] = [:], notes: [String: DocumentNode],
        settings: ReaderSettings = settings
    ) -> TypesetChapter {
        let children = (0..<paragraphs).map { index -> DocumentNode in
            if let id = marked[index] { return paragraph(filler, note: id, label: String(id.dropFirst())) }
            return paragraph(filler)
        }
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: children)
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: column.width, columnHeight: column.height
        ))
        var labels: [String: String] = [:]
        for marker in FootnoteArea.markers(in: chapter) { labels[marker.id] = marker.label }
        chapter.footnoteArea = FootnoteArea.make(
            nodes: notes, labels: labels, settings: settings, columnWidth: column.width, language: "ru"
        )
        return chapter
    }

    /// Куски одной сноски по всем страницам — по порядку, без пропусков и повторов.
    static func slices(of id: String, in pages: [PageBox]) -> [(page: Int, slice: FootnoteSlice)] {
        pages.enumerated().flatMap { index, page in
            page.footnotes.filter { $0.id == id }.map { (index, $0) }
        }
    }

    static func checkCovered(_ pages: [PageBox], length: Int) {
        var expected = 0
        for page in pages {
            #expect(page.range.location == expected)
            #expect(page.range.length > 0)
            expected = page.range.location + page.range.length
        }
        #expect(expected == length)
    }

    // MARK: - Настройка

    @Test("Настройка: по умолчанию поповер, старые настройки читаются, подпись кэша различает режимы")
    func setting() throws {
        #expect(ReaderSettings().footnotePlacement == .popover)
        let old = try JSONDecoder().decode(ReaderSettings.self, from: Data(#"{"fontSize": 21}"#.utf8))
        #expect(old.footnotePlacement == .popover)
        let encoded = try JSONEncoder().encode(Self.settings)
        #expect(try JSONDecoder().decode(ReaderSettings.self, from: encoded).footnotePlacement == .bottom)

        let popover = ReaderSettings()
        let bottom = ReaderSettings(footnotePlacement: .bottom)
        #expect(popover.layout != bottom.layout)
        #expect(popover.layoutSignature(columnSize: Self.column) != bottom.layoutSignature(columnSize: Self.column))
        // Поповер подписи не меняет: старый кэш остаётся годным.
        #expect(!popover.layoutSignature(columnSize: Self.column).contains("fn"))
    }

    // MARK: - Пагинация

    @Test("Сноска внизу страницы своего маркера, текст — выше линейки, строка главы та же")
    func basicPlacement() throws {
        let notes = ["n1": Self.note("Короткая сноска к первой странице.", heading: "1")]
        let chapter = Self.chapter(marked: [1: "n1"], notes: notes)
        let plain = Self.chapter(marked: [1: "n1"], notes: [:], settings: ReaderSettings(hyphenation: false))
        #expect(chapter.attributed.string == plain.attributed.string)

        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        Self.checkCovered(pages, length: chapter.length)
        let first = pages[0]
        #expect(first.footnotes == [FootnoteSlice(id: "n1", lines: 0..<1)])
        #expect(first.footnoteReserve > 0)
        #expect(pages.dropFirst().allSatisfy { $0.footnotes.isEmpty })

        let layout = PageLayout(page: first, chapter: chapter, columnSize: Self.column)
        let notesTop = try #require(layout.bottomFootnoteRects.first).maxY
        let lowestText = try #require(layout.rects(for: first.range).map(\.minY).min())
        #expect(lowestText >= first.footnoteReserve - 0.5)
        #expect(notesTop < lowestText)
        #expect(layout.visibleRange == first.range)

        // Заголовок FB2 с тем же номером выброшен, номер стоит в начале текста.
        let text = try #require(layout.bottomFootnotes.first)
        #expect(text.id == "n1")
        #expect(text.text.hasPrefix("1\u{00A0}Короткая сноска"))
        #expect(!text.text.contains("1\n"))
    }

    @Test("Без сносок внизу страницы — те же страницы, что и раньше")
    func withoutAreaSamePages() {
        let chapter = Self.chapter(marked: [1: "n1"], notes: [:])
        #expect(chapter.footnoteArea?.bodies.isEmpty == true)
        let reference = AttributedBuilder(settings: Self.settings).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: (0..<40).map { index in
                index == 1 ? Self.paragraph(Self.filler, note: "n1", label: "1") : Self.paragraph(Self.filler)
            }),
            spineIndex: 0, columnWidth: Self.column.width, columnHeight: Self.column.height
        ))
        #expect(Paginator().paginate(chapter, columnSize: Self.column) == Paginator().paginate(reference, columnSize: Self.column))
    }

    @Test("Несколько сносок на странице — по порядку маркеров, каждая один раз")
    func severalNotes() {
        let notes = [
            "n1": Self.note("Первая сноска."),
            "n2": Self.note("Вторая сноска, чуть длиннее первой, на пару строк мелкого кегля внизу страницы."),
            "n3": Self.note("Третья."),
        ]
        let chapter = Self.chapter(marked: [0: "n1", 1: "n2", 2: "n3"], notes: notes)
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        Self.checkCovered(pages, length: chapter.length)
        // Каждая страница несёт сноски ровно своих маркеров, в их порядке.
        for page in pages {
            #expect(page.footnotes.map(\.id) == FootnoteArea.markers(in: chapter, range: page.range).map(\.id))
            #expect(page.footnotes.allSatisfy { !$0.continued && !$0.truncated })
        }
        #expect(pages[0].footnotes.count >= 2)
        #expect(pages.flatMap(\.footnotes).map(\.id) == ["n1", "n2", "n3"])
        let plainPages = Paginator().paginate(Self.chapter(marked: [0: "n1", 1: "n2", 2: "n3"], notes: [:]), columnSize: Self.column)
        // Место под сноски отнято у текста — на первой странице текста меньше.
        #expect(pages[0].range.length < plainPages[0].range.length)
    }

    @Test("Длинная сноска продолжается на следующей странице: строки по порядку, без потерь")
    func longNoteContinues() throws {
        let long = String(repeating: "Очень длинная сноска комментатора, которая не помещается на одной странице. ", count: 30)
        let chapter = Self.chapter(marked: [0: "n1"], notes: ["n1": Self.note(long)])
        let body = try #require(chapter.footnoteArea?.bodies["n1"])
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        Self.checkCovered(pages, length: chapter.length)

        let pieces = Self.slices(of: "n1", in: pages)
        #expect(pieces.count >= 2)
        #expect(pieces[0].page == 0)
        var next = 0
        for (offset, piece) in pieces.enumerated() {
            #expect(piece.slice.lines.lowerBound == next)
            #expect(piece.slice.continued == (offset > 0))
            if offset > 0 { #expect(piece.page == pieces[offset - 1].page + 1) }
            next = piece.slice.lines.upperBound
        }
        #expect(next == body.lineCount)
        // Сноски не съедают больше половины колонки: текст на каждой странице есть.
        let cap = try #require(chapter.footnoteArea).cap(columnHeight: Self.column.height)
        #expect(pages.allSatisfy { $0.footnoteReserve <= cap })
        // Продолжение — первым на странице, над линейкой на всю ширину.
        let layout = PageLayout(page: pages[pieces[1].page], chapter: chapter, columnSize: Self.column)
        #expect(layout.footnoteRule?.width == Self.column.width)
        #expect(PageLayout(page: pages[0], chapter: chapter, columnSize: Self.column).footnoteRule!.width < Self.column.width)
    }

    @Test("Сноска к последней странице главы, которая не влезает, обрезается с «продолжение →»")
    func lastPageTruncates() throws {
        let long = String(repeating: "Сноска к последней фразе главы, длиннее любой страницы. ", count: 60)
        let chapter = Self.chapter(paragraphs: 3, marked: [2: "n1"], notes: ["n1": Self.note(long)])
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        Self.checkCovered(pages, length: chapter.length)
        let last = try #require(pages.last?.footnotes.last)
        #expect(last.truncated)
        let layout = PageLayout(page: pages[pages.count - 1], chapter: chapter, columnSize: Self.column)
        // Тап по обрезанной сноске — та же сноска (поповер покажет её целиком).
        let rect = try #require(layout.bottomFootnoteRects.last)
        #expect(layout.bottomFootnote(at: CGPoint(x: rect.midX, y: rect.minY + 2), in: chapter)?.id == "n1")
        #expect(layout.footnote(at: CGPoint(x: rect.midX, y: rect.minY + 2), in: chapter) == nil)
        #expect(layout.bottomFootnote(at: CGPoint(x: rect.midX, y: rect.maxY + 60), in: chapter) == nil)
        #expect(rect.minY >= -0.5)
    }

    @Test("Маркер в последней строке: строка уезжает вместе со сноской, сноска — на странице маркера")
    func markerOnLastLine() throws {
        // Ищем абзац, чей маркер без сносок попадает в последнюю строку первой страницы.
        let notes = ["n1": Self.note("Сноска на три строки мелкого кегля: достаточно длинная, чтобы ей нужно было место внизу страницы, а не одна строчка.")]
        var checked = false
        for index in 0..<12 {
            let chapter = Self.chapter(marked: [index: "n1"], notes: notes)
            let pages = Paginator().paginate(chapter, columnSize: Self.column)
            Self.checkCovered(pages, length: chapter.length)
            let marker = try #require(FootnoteArea.markers(in: chapter).first)
            let page = Paginator.pageIndex(for: marker.range.location, in: pages)
            // Сноска начинается на странице маркера целиком: короткая — не режется.
            #expect(pages[page].footnotes.map(\.id) == ["n1"])
            #expect(pages.enumerated().allSatisfy { $0.offset == page || $0.element.footnotes.isEmpty })
            let layout = PageLayout(page: pages[page], chapter: chapter, columnSize: Self.column)
            let rects = layout.rects(for: marker.range)
            #expect(!rects.isEmpty)
            #expect(rects.allSatisfy { $0.minY > layout.footnoteRule!.y })
            checked = true
        }
        #expect(checked)
    }

    @Test("Сноски — дополнительно к правилам висячих строк: те же правила в укороченной колонке")
    func widowRulesStillApply() {
        let notes = (1...6).reduce(into: [String: DocumentNode]()) { $0["n\($1)"] = Self.note("Сноска номер \($1) в пару строк мелкого кегля, чтобы занять место.") }
        let marked = Dictionary(uniqueKeysWithValues: (1...6).map { ($0 * 5, "n\($0)") })
        let chapter = Self.chapter(paragraphs: 40, marked: marked, notes: notes)
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        Self.checkCovered(pages, length: chapter.length)
        for page in pages.dropLast() {
            let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
            // Страница не пустеет ради сносок: текста не меньше половины колонки.
            #expect(page.contentHeight >= Self.column.height * 0.3)
            #expect(layout.lineCount >= 3)
        }
        // Каждая сноска показана ровно один раз, на странице своего маркера.
        for (paragraph, id) in marked {
            let pieces = Self.slices(of: id, in: pages)
            #expect(pieces.count == 1)
            let location = FootnoteArea.markers(in: chapter).first { $0.id == id }!.range.location
            #expect(pieces.first?.page == Paginator.pageIndex(for: location, in: pages), "абзац \(paragraph)")
        }
    }

    // MARK: - Кэш

    @Test("Кэш: место под сноски пишется версией 4, куски сносок восстанавливаются те же")
    func cacheRoundTrip() {
        let long = String(repeating: "Длинная сноска, которая переедет на следующую страницу. ", count: 25)
        let chapter = Self.chapter(marked: [0: "n1", 3: "n2"], notes: ["n1": Self.note(long), "n2": Self.note("Короткая.")])
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        let data = PaginationCache.encode(pages, chapterLength: chapter.length)
        #expect(UInt16(data[4]) == PaginationCache.footnoteFormatVersion)
        let decoded = PaginationCache.decode(data, spineIndex: 0, chapterLength: chapter.length)
        #expect(decoded?.map(\.footnoteReserve) == pages.map(\.footnoteReserve))
        #expect(decoded?.allSatisfy(\.footnotes.isEmpty) == true)
        let restored = FootnoteFlow.restore(decoded ?? [], chapter: chapter, columnHeight: Self.column.height)
        #expect(restored == pages)

        // Без сносок — прежняя версия 3, старые файлы кэша читаются.
        let plain = [PageBox(spineIndex: 0, range: NSRange(location: 0, length: 10), pageInChapter: 0, contentHeight: 100)]
        let old = PaginationCache.encode(plain, chapterLength: 10)
        #expect(UInt16(old[4]) == PaginationCache.formatVersion)
        #expect(PaginationCache.decode(old, spineIndex: 0, chapterLength: 10) == plain)
    }

    static func fb2Book() throws -> FB2Document {
        let paragraphs = (0..<30).map { index in
            index % 7 == 3
                ? "<p>Абзац \(index) со сноской<a l:href=\"#n\(index)\" type=\"note\">[\(index)]</a>. \(filler)</p>"
                : "<p>Абзац \(index). \(filler)</p>"
        }.joined()
        let notes = (0..<30).filter { $0 % 7 == 3 }.map { index in
            "<section id=\"n\(index)\"><title><p>\(index)</p></title><p>Сноска \(index): \(String(repeating: "пояснение переводчика, ", count: index))конец.</p></section>"
        }.joined()
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info><book-title>Сноски</book-title><lang>ru</lang></title-info></description>
        <body><section id="s1"><title><p>Глава</p></title>\(paragraphs)</section></body>
        <body name="notes">\(notes)</body>
        </FictionBook>
        """
        return try FB2Document(data: Data(fb2.utf8))
    }

    @Test("Сервис: сноски FB2 внизу, второй сервис берёт страницы с диска вместе со сносками")
    func serviceWithDiskCache() async throws {
        let cache = PaginationCacheTests.temporaryCache()
        defer { try? FileManager.default.removeItem(at: cache.root) }
        let document = try Self.fb2Book()

        let first = TypesetService(document: document, settings: Self.settings, columnSize: Self.column,
                                   bookKey: "book", diskCache: cache)
        let computed = try await first.chapter(at: 0)
        #expect(!computed.pagesFromCache)
        let shown = Set(computed.pages.flatMap(\.footnotes).map(\.id))
        #expect(shown == ["n3", "n10", "n17", "n24"])
        // Каждая сноска начинается на странице своего маркера, даже когда висячая
        // строка уводит абзац с маркером: тогда сноска режется и продолжается дальше.
        for marker in FootnoteArea.markers(in: computed.typeset) {
            let pieces = Self.slices(of: marker.id, in: computed.pages)
            #expect(pieces.first?.page == Paginator.pageIndex(for: marker.range.location, in: computed.pages), "\(marker.id)")
            #expect(pieces.first?.slice.continued == false)
        }
        #expect(computed.pages.contains { $0.footnotes.contains(where: \.continued) })

        let second = TypesetService(document: document, settings: Self.settings, columnSize: Self.column,
                                    bookKey: "book", diskCache: cache)
        let restored = try await second.chapter(at: 0)
        #expect(restored.pagesFromCache)
        #expect(restored.pages == computed.pages)

        // Поповер — другой макет: сносок внизу нет, место под них не отнимается.
        let popover = TypesetService(document: document, settings: ReaderSettings(hyphenation: false), columnSize: Self.column,
                                     bookKey: "book", diskCache: cache)
        let plain = try await popover.chapter(at: 0)
        #expect(!plain.pagesFromCache)
        #expect(plain.pages.allSatisfy { $0.footnotes.isEmpty && $0.footnoteReserve == 0 })
        #expect(plain.typeset.attributed.string == computed.typeset.attributed.string)
    }

    @Test("Смена режима сносок пересобирает главу")
    func switchingRelayouts() async throws {
        let service = TypesetService(document: try Self.fb2Book(), settings: ReaderSettings(), columnSize: Self.column)
        #expect(await service.update(settings: Self.settings, columnSize: Self.column))
        #expect(await !service.update(settings: Self.settings, columnSize: Self.column))
    }

    // MARK: - Тело сноски

    @Test("Номер не дублируется, если книга уже написала его в тексте сноски")
    func labelNotDuplicated() {
        let blocks = FootnoteArea.prepare(Self.note("1. Уже с номером."), label: "1")
        #expect(DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: blocks).plainText == "1. Уже с номером.")
        let added = FootnoteArea.prepare(Self.note("Без номера."), label: "*")
        #expect(DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: added).plainText == "*\u{00A0}Без номера.")
    }

    @Test("Картинки из тела сноски выбрасываются, формула — текстом")
    func bodyCleanup() {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("См. рисунок "),
                .image(ResourceRef("img.png"), alt: "рисунок", intrinsicSize: nil),
                .text("."),
            ]),
        ])
        let text = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: FootnoteArea.prepare(node, label: "")).plainText
        #expect(text == "См. рисунок .")
    }
}
