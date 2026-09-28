import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookSpeech
@testable import MBookTypeset

@Suite("Перевод под абзацем (ADR-050)")
struct InterlinearTests {
    static let column = CGSize(width: 320, height: 520)

    /// Глава: заголовок, абзацы с якорем посреди текста, картинка и код — их не переводят.
    static let node: DocumentNode = .block(.section(id: "s"), attrs: NodeAttributes(id: "s"), children: [
        .block(.heading(level: 1), attrs: NodeAttributes(id: "h"), children: [.text("Глава первая")]),
        .block(.paragraph, attrs: NodeAttributes(id: "p0"), children: [
            .text("Прошло уже больше месяца с тех пор, как он вернулся. Дождь не прекращался ни на день! "),
            .inline(.anchor(id: "mid"), children: []),
            .text("Никто не знал, куда девались рыболовецкие шхуны."),
        ]),
        .image(ResourceRef("pic.png"), alt: "картинка", intrinsicSize: nil),
        .block(.codeBlock, attrs: NodeAttributes(), children: [.text("let x = 1")]),
        .block(.paragraph, attrs: NodeAttributes(id: "p1"), children: [
            .text("Второй абзац, довольно длинный, чтобы переносы встали в нескольких местах. Ещё одно предложение."),
        ]),
        .block(.paragraph, attrs: NodeAttributes(id: "p2"), children: [.text("Третий абзац.")]),
    ])

    static func input(_ interlinear: InterlinearInsert? = nil) -> AttributedBuilder.Input {
        .init(node: node, spineIndex: 0, columnWidth: column.width, columnHeight: column.height,
              bookLanguage: "ru", interlinear: interlinear)
    }

    static var builder: AttributedBuilder { AttributedBuilder(settings: ReaderSettings()) }

    /// «Перевод» — исходник наоборот с пометкой: легко узнать, длина другая.
    static func fakeTranslation(_ text: String) -> String { "[en] " + String(text.reversed()) }

    static func translated(_ granularity: TranslationGranularity, hidden: Set<String> = []) -> (plain: TypesetChapter, typeset: TypesetChapter, units: [String]) {
        let units = builder.translationUnits(input(), granularity: granularity)
        let insert = InterlinearInsert(
            layout: InterlinearLayout(targetLanguage: "en", granularity: granularity),
            translations: Dictionary(uniqueKeysWithValues: units.map { ($0, fakeTranslation($0)) }),
            hidden: hidden
        )
        return (builder.build(input()), builder.build(input(insert)), units)
    }

    // MARK: - Куски для перевода

    @Test("Куски — абзацы без мягких переносов; картинка и код не переводятся")
    func paragraphUnits() {
        let units = Self.builder.translationUnits(Self.input(), granularity: .paragraph)
        #expect(units.count == 4)
        #expect(units.first == "Глава первая")
        #expect(units.contains("Третий абзац."))
        #expect(!units.contains { $0.contains("\u{00AD}") || $0.contains("let x") || $0.contains("\u{FFFC}") })
    }

    @Test("Куски — предложения, без пробелов по краям")
    func sentenceUnits() {
        let units = Self.builder.translationUnits(Self.input(), granularity: .sentence)
        #expect(units.contains("Прошло уже больше месяца с тех пор, как он вернулся."))
        #expect(units.contains("Дождь не прекращался ни на день!"))
        #expect(units.contains("Никто не знал, куда девались рыболовецкие шхуны."))
        #expect(units.allSatisfy { $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) })
    }

    // MARK: - Вставка и смещения

    @Test("После абзаца: перевод отдельным абзацем, текст читателя тот же", arguments: [TranslationGranularity.paragraph, .sentence])
    func insertionKeepsReaderText(granularity: TranslationGranularity) {
        let (plain, typeset, units) = Self.translated(granularity)
        #expect(!typeset.translationRanges.isEmpty)
        #expect(typeset.length > plain.length)
        // Для читателя вставок нет: тот же текст, та же длина.
        #expect(typeset.plainString == plain.plainString)
        #expect(typeset.plainLength == plain.plainLength)
        // Каждый перевод на месте и помечен своим исходником.
        let string = typeset.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "")
        for unit in units { #expect(string.contains(Self.fakeTranslation(unit))) }
        for range in typeset.translationRanges {
            #expect(typeset.translationSource(at: range.location) != nil)
        }
    }

    @Test("Смещения читателя туда и обратно — те же, что без перевода", arguments: [TranslationGranularity.paragraph, .sentence])
    func offsetsRoundTrip(granularity: TranslationGranularity) {
        let (plain, typeset, _) = Self.translated(granularity)
        let reader = plain.plainString as NSString
        for offset in 0..<plain.plainLength {
            let index = typeset.index(forPlainOffset: offset)
            #expect(typeset.plainOffset(for: index) == offset)
            // Под позицией — тот же знак оригинала, не перевод.
            #expect(typeset.translationRange(containing: index) == nil)
            #expect((typeset.attributed.string as NSString).character(at: index) == reader.character(at: offset))
        }
        #expect(typeset.index(forPlainOffset: plain.plainLength) == typeset.length)
    }

    @Test("Позиция внутри перевода — это начало следующего куска оригинала")
    func offsetInsideTranslation() {
        let (_, typeset, _) = Self.translated(.paragraph)
        let range = typeset.translationRanges[0]
        let before = typeset.plainOffset(for: range.location)
        #expect(typeset.plainOffset(for: range.location + range.length / 2) == before)
        #expect(typeset.plainOffset(for: range.location + range.length) == before)
        // Обратно — после перевода: страница начинается с оригинала.
        #expect(typeset.index(forPlainOffset: before) == range.location + range.length)
    }

    @Test("Якоря — на тех же местах оригинала, в том числе посреди абзаца", arguments: [TranslationGranularity.paragraph, .sentence])
    func anchorsFollowText(granularity: TranslationGranularity) {
        let (plain, typeset, _) = Self.translated(granularity)
        #expect(Set(typeset.anchors.keys) == Set(plain.anchors.keys))
        for (id, index) in plain.anchors {
            let moved = typeset.anchors[id]!
            #expect(typeset.plainOffset(for: moved) == plain.plainOffset(for: index), "якорь \(id)")
            #expect(typeset.translationRange(containing: moved) == nil, "якорь \(id) не в переводе")
        }
    }

    @Test("Цитата по смещениям читателя берёт только оригинал")
    func quoteSpansTranslation() {
        let (plain, typeset, _) = Self.translated(.paragraph)
        // От середины первого абзаца до середины второго — через перевод между ними.
        let start = 20
        let end = plain.plainOffset(for: plain.anchors["p1"]!) + 10
        let original = plain.plainText(in: NSRange(location: plain.index(forPlainOffset: start),
                                                   length: plain.index(forPlainOffset: end) - plain.index(forPlainOffset: start)))
        let from = typeset.index(forPlainOffset: start)
        let to = typeset.index(forPlainOffset: end)
        let range = NSRange(location: from, length: to - from)
        #expect(typeset.plainText(in: range) == original)
        #expect(typeset.displayText(in: range).contains("[en]"))
        // Подсветка цитаты обходит перевод.
        let pieces = typeset.originalPieces(of: range)
        #expect(pieces.count >= 2)
        #expect(pieces.allSatisfy { typeset.translationRanges(intersecting: $0).isEmpty })
        #expect(!typeset.isTranslation(range))
    }

    @Test("Выделение в переводе: только копирование, текст — как нарисован")
    func selectionInsideTranslation() {
        let (_, typeset, units) = Self.translated(.paragraph)
        let range = typeset.translationRanges[1]
        let inner = NSRange(location: range.location + 1, length: 8)
        #expect(typeset.isTranslation(inner))
        #expect(typeset.plainText(in: inner).isEmpty)
        #expect(!typeset.displayText(in: inner).isEmpty)
        #expect(units.contains(typeset.translationSource(at: inner.location)!))
    }

    @Test("Скрытый перевод — значок «⋯», тапом показать снова")
    func hiddenTranslation() {
        let units = Self.builder.translationUnits(Self.input(), granularity: .paragraph)
        let hiddenUnit = units[1]
        let (plain, typeset, _) = Self.translated(.paragraph, hidden: [hiddenUnit])
        let string = typeset.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "")
        #expect(!string.contains(Self.fakeTranslation(hiddenUnit)))
        #expect(string.contains(Self.fakeTranslation(units[2])))
        #expect(typeset.plainString == plain.plainString)
        var markers: [String] = []
        typeset.attributed.enumerateAttribute(translationCollapsedAttributeName, in: NSRange(location: 0, length: typeset.length)) { value, range, _ in
            if value != nil, let source = typeset.translationSource(at: range.location) { markers.append(source) }
        }
        #expect(markers == [hiddenUnit])

        // Значок находится на странице по точке.
        let pages = Paginator().paginate(typeset, columnSize: Self.column)
        let page = pages.first { page in typeset.translationRanges(intersecting: page.range).contains { NSLocationInRange($0.location, page.range) } }!
        let layout = PageLayout(page: page, chapter: typeset, columnSize: Self.column)
        let marker = typeset.translationRanges.first { typeset.attributed.attribute(translationCollapsedAttributeName, at: $0.location, effectiveRange: nil) != nil }!
        let rect = layout.rects(for: marker).last!
        #expect(layout.collapsedTranslation(at: CGPoint(x: rect.midX, y: rect.midY), in: typeset) == hiddenUnit)
        // Отпечаток другой — кэш страниц не перепутает вёрстку со скрытым абзацем и без.
        #expect(typeset.interlinearFingerprint != Self.translated(.paragraph).typeset.interlinearFingerprint)
    }

    @Test("Пагинация: страницы покрывают главу с переводом без дыр")
    func pagination() {
        let (_, typeset, _) = Self.translated(.paragraph)
        let pages = Paginator().paginate(typeset, columnSize: Self.column)
        var expected = 0
        for page in pages {
            #expect(page.range.location == expected)
            expected = page.range.location + page.range.length
        }
        #expect(expected == typeset.length)
    }

    @Test("Вслух читается только оригинал")
    func speechSkipsTranslation() {
        for granularity in TranslationGranularity.allCases {
            let (plain, typeset, _) = Self.translated(granularity)
            let spoken = SentenceSplitter.sentences(in: typeset).map(\.text)
            #expect(!spoken.isEmpty)
            #expect(!spoken.contains { $0.contains("[en]") })
            #expect(spoken == SentenceSplitter.sentences(in: plain).map(\.text))
        }
    }

    // MARK: - Кэш страниц

    @Test("Кэш страниц: другой отпечаток вставок — промах")
    func fingerprintInCache() {
        let pages = [PageBox(spineIndex: 0, range: NSRange(location: 0, length: 10), pageInChapter: 0, contentHeight: 100)]
        let data = PaginationCache.encode(pages, chapterLength: 10, fingerprint: 7)
        #expect(PaginationCache.decode(data, spineIndex: 0, chapterLength: 10, fingerprint: 7) == pages)
        #expect(PaginationCache.decode(data, spineIndex: 0, chapterLength: 10, fingerprint: 0) == nil)
    }

    static func book() throws -> FB2Document {
        let sections = (0..<3).map { index in
            let paragraphs = (0..<25).map {
                "<p>Chapter \(index), paragraph \($0). The rain had not stopped for a week. Nobody knew where the fishing boats had gone.</p>"
            }
            return "<section id=\"s\(index)\"><title><p>Chapter \(index)</p></title>\(paragraphs.joined())</section>"
        }.joined()
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Frank</book-title><lang>en</lang></title-info></description>
        <body>\(sections)</body></FictionBook>
        """
        return try FB2Document(data: Data(fb2.utf8))
    }

    static func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    @Test("Сервис: перевод главы перевёрстывает её, у режима свой кэш страниц")
    func serviceAppliesTranslations() async throws {
        let cache = PaginationCache(root: Self.temporary("pc"))
        defer { try? FileManager.default.removeItem(at: cache.root) }
        let document = try Self.book()
        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column,
                                     bookKey: "book", diskCache: cache)
        let original = try await service.chapter(at: 1)
        await service.update(interlinear: InterlinearLayout(targetLanguage: "ru"))
        let pending = try await service.chapter(at: 1)
        // Перевода ещё нет: вёрстка та же, но страницы не взяты из кэша обычного режима.
        #expect(pending.typeset.length == original.typeset.length)
        #expect(!pending.pagesFromCache)

        let units = try await service.translationUnits(at: 1, granularity: .paragraph)
        #expect(units.count == 26)
        await service.setTranslations(Dictionary(uniqueKeysWithValues: units.map { ($0, "Перевод: " + $0) }), hidden: [], forChapter: 1)
        let translated = try await service.chapter(at: 1)
        #expect(translated.typeset.translationRanges.count == 26)
        #expect(translated.pages.count > original.pages.count)
        #expect(translated.typeset.plainString == original.typeset.plainString)

        // Второй сервис с тем же переводом берёт страницы с диска.
        let second = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column,
                                    bookKey: "book", diskCache: cache)
        await second.update(interlinear: InterlinearLayout(targetLanguage: "ru"))
        await second.setTranslations(Dictionary(uniqueKeysWithValues: units.map { ($0, "Перевод: " + $0) }), hidden: [], forChapter: 1)
        let restored = try await second.chapter(at: 1)
        #expect(restored.pagesFromCache)
        #expect(restored.pages == translated.pages)
    }

    // MARK: - Контроллер

    @MainActor
    @Test("Контроллер: переводит главу порциями, кладёт на диск, второй раз не спрашивает")
    func controllerCachesOnDisk() async throws {
        let root = Self.temporary("il")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "interlinear-\(UUID().uuidString)")!
        let document = try Self.book()
        let book = UUID()
        var calls = 0
        var batches: [Int] = []
        let translate: InterlinearController.Translate = { texts, source, target in
            calls += 1
            batches.append(texts.count)
            #expect(source == "en")
            #expect(target == "ru")
            return Dictionary(uniqueKeysWithValues: texts.map { ($0, "Перевод: " + $0) })
        }

        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column)
        let controller = InterlinearController(bookID: book, bookKey: "k", sourceLanguage: "en", service: service,
                                               cache: InterlinearCache(root: root), defaults: defaults, translate: translate)
        var updated: [Int] = []
        controller.onChapterUpdated = { updated.append($0) }
        await controller.prepare(spine: 0)
        // Включение запускает перевод главы и следующей за ней — в фоне.
        await controller.update(InterlinearSettings(isEnabled: true, targetLanguage: "ru"))
        for _ in 0..<200 where batches.reduce(0, +) < 52 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.status == .ready)
        #expect(Array(batches.prefix(2)) == [InterlinearController.firstBatch, 26 - InterlinearController.firstBatch])
        #expect(batches.reduce(0, +) == 52)
        // На страницу — первая порция и готовая глава.
        #expect(updated.filter { $0 == 0 }.count == 2)
        let chapter = try await service.chapter(at: 0)
        #expect(chapter.typeset.translationRanges.count == 26)

        // Настройки книги сохранены; новый контроллер берёт перевод с диска.
        #expect(InterlinearSettings.load(book: book, defaults: defaults).isEnabled)
        let before = calls
        let again = InterlinearController(bookID: book, bookKey: "k", sourceLanguage: "en",
                                          service: TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column),
                                          cache: InterlinearCache(root: root), defaults: defaults, translate: translate)
        await again.prepare(spine: 0)
        await again.ensure(0)
        #expect(calls == before)
        #expect(again.status == .ready)

        // Скрыть абзац — запоминается в кэше.
        let unit = try await service.translationUnits(at: 0, granularity: .paragraph)[3]
        await again.toggleHidden(unit, spine: 0)
        #expect(InterlinearCache(root: root).load(
            InterlinearCache.Key(book: "k", source: "en", target: "ru", granularity: .paragraph), spineIndex: 0
        )?.hidden == [unit])
    }

    @MainActor
    @Test("Книга на языке перевода — режим не включается")
    func sameLanguage() async throws {
        let defaults = UserDefaults(suiteName: "interlinear-\(UUID().uuidString)")!
        let service = TypesetService(document: try Self.book(), settings: ReaderSettings(), columnSize: Self.column)
        let controller = InterlinearController(bookID: UUID(), bookKey: "k", sourceLanguage: "en-GB", service: service,
                                               cache: InterlinearCache(root: Self.temporary("il")), defaults: defaults,
                                               translate: { _, _, _ in [:] })
        await controller.update(InterlinearSettings(isEnabled: true, targetLanguage: "en"))
        #expect(!controller.isActive)
        #expect(controller.status == .sameLanguage)
    }

    @MainActor
    @Test("Читалка: перевод пришёл — место чтения, цитата и поиск по оригиналу на месте")
    func readerKeepsPlace() async throws {
        let document = try Self.book()
        let root = Self.temporary("reader")
        defer { try? FileManager.default.removeItem(at: root) }
        let record = BookRecord(title: "Frank", authors: [], language: "en", format: .fb2, fileName: "frank.fb2",
                                fileSize: 0, contentHash: "interlinear-\(UUID().uuidString)", hasCover: false,
                                locator: ReadingLocator(spineIndex: 1, characterOffset: 0))
        defer {
            PaginationCache().removeAll(book: record.contentHash)
            InterlinearCache().removeAll(book: record.contentHash)
            UserDefaults.standard.removeObject(forKey: "interlinear.book.\(record.id.uuidString)")
        }
        let model = ReaderViewModel(record: record, document: document, store: LibraryStore(root: root), settings: ReaderSettings())
        model.interlinear.useTranslator { texts, _, _ in
            Dictionary(uniqueKeysWithValues: texts.map { ($0, "Перевод абзаца: " + $0) })
        }
        await model.prepare(columnSize: Self.column)
        await model.goToNextPage()
        await model.goToNextPage()
        let anchor = try #require(model.handoffLocator)
        let pageText = try #require(model.currentPage.map { model.chapter!.typeset.plainText(in: $0.range) })
        let quoteStart = anchor.characterOffset + 5
        let quote = try #require(model.addHighlight(
            range: NSRange(location: model.chapter!.typeset.index(forPlainOffset: quoteStart), length: 30), color: .green
        ))

        await model.interlinear.update(InterlinearSettings(isEnabled: true, targetLanguage: "ru"))
        for _ in 0..<200 where model.interlinear.status != .ready { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.interlinear.status == .ready)
        let typeset = try #require(model.chapter?.typeset)
        #expect(!typeset.translationRanges.isEmpty)

        // Место — то же смещение оригинала, и оно на экране.
        #expect(model.handoffLocator?.characterOffset == anchor.characterOffset)
        let page = try #require(model.currentPage)
        #expect(NSLocationInRange(typeset.index(forPlainOffset: anchor.characterOffset), page.range))
        // Страницы легли иначе, но то, с чего читатель начинал экран, — на экране.
        #expect(typeset.plainText(in: page.range).contains(String(pageText.prefix(20))))

        // Цитата подсвечивает тот же текст.
        let shown = try #require(model.chapterHighlights.first { $0.highlight.id == quote.id })
        #expect(typeset.plainText(in: shown.range) == quote.text || TextNormalizer.normalize(typeset.plainText(in: shown.range)) == quote.text)

        // Поиск по оригиналу попадает в оригинал, не в перевод.
        var hits: [SearchHit] = []
        for await progress in await model.search.search("fishing") {
            hits = progress.hits
            if progress.isFinished { break }
        }
        let hit = try #require(hits.first { $0.spineIndex == 1 })
        await model.go(to: hit)
        let found = try #require(model.highlight)
        #expect(model.chapter!.typeset.plainText(in: found).lowercased() == "fishing")
        #expect(model.chapter!.typeset.translationRange(containing: found.location) == nil)
        model.close()
    }
}
