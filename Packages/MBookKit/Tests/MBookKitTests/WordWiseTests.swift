import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import MBookLibrary
import Testing
@testable import MBookFormatFB2
@testable import MBookReader
@testable import MBookTypeset

@Suite("Подсказки над строкой (ADR-065)")
struct WordWiseTests {
    static let column = CGSize(width: 320, height: 520)

    // MARK: - Помощники

    /// Список частот для тестов: «частые» слова в голове, потом заполнитель до
    /// нужного ранга, и слово «mid» — на рубеже между A2 и B1.
    static func frequency(common: [String]) -> WordFrequency {
        var words = common
        words += (0..<(1999 - common.count)).map { "filler\($0)" }
        words.append("middling")  // ранг 2000: для A2 трудное, для B1 знакомое
        return WordFrequency(words: words)
    }

    static let common = ["the", "house", "was", "and", "run", "had", "not", "for", "a", "where", "knew", "nobody", "gone",
                         "stopped", "chapter", "paragraph", "they", "said", "with"]

    struct StubLemmatizer: WordLemmatizer {
        var map: [String: String] = [:]
        func lemmas(in text: String, at ranges: [NSRange], language: String) -> [String?] {
            let string = text as NSString
            return ranges.map { map[string.substring(with: $0).lowercased()] }
        }
    }

    static func planner(
        level: WordWiseLevel = .b1, density: WordWiseDensity = .normal, language: String = "en",
        map: [String: String] = [:]
    ) -> WordWisePlanner {
        WordWisePlanner(language: language, frequency: frequency(common: common), level: level, density: density,
                        lemmatizer: StubLemmatizer(map: map))
    }

    static func surfaces(_ candidates: [WordWiseCandidate]) -> [String] { candidates.map(\.surface) }

    static func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    // MARK: - Частотные списки

    @Test("Встроенные списки: по 10 000 слов на язык, частые слова впереди")
    func bundledLists() throws {
        for language in WordFrequency.supportedLanguages {
            let list = try #require(WordFrequency.bundled(for: language), "нет списка \(language)")
            #expect(list.count == WordFrequency.listSize)
        }
        let english = try #require(WordFrequency.bundled(for: "en-GB"))
        #expect(try #require(english.rank(of: "the")) < 20)
        #expect(try #require(english.rank(of: "The")) == english.rank(of: "the"), "регистр не важен")
        #expect(english.rank(of: "ephemeral") == nil, "редкого слова в списке нет")
        #expect(WordFrequency.bundled(for: "ja") == nil)
        #expect(WordFrequency.bundled(for: nil) == nil)
    }

    @Test("Язык без региона")
    func baseLanguage() {
        #expect(WordFrequency.baseLanguage("pt_BR") == "pt")
        #expect(WordFrequency.baseLanguage("en-GB") == "en")
        #expect(WordFrequency.baseLanguage("de") == "de")
        #expect(WordFrequency.baseLanguage("") == nil)
        #expect(WordFrequency.baseLanguage(nil) == nil)
        #expect(WordFrequency.isSupported("fr-CA"))
        #expect(!WordFrequency.isSupported("zh"))
    }

    // MARK: - Планировщик

    @Test("Трудное слово подсказывается, частое и короткое — нет; позиции точные")
    func plannerBasics() {
        let text = "The house was quiet, and a gossamer curtain moved. They said it was so."
        let plan = Self.planner().plan(text)
        #expect(Self.surfaces(plan) == ["quiet", "gossamer", "curtain", "moved"])
        let string = text as NSString
        for candidate in plan {
            #expect(string.substring(with: NSRange(location: candidate.plainOffset, length: candidate.plainLength)) == candidate.surface)
        }
    }

    @Test("Уровень читателя: слово между A2 и B1 подсказывается только на A2")
    func levels() {
        let text = "The house was middling and the gossamer curtain."
        #expect(Self.surfaces(Self.planner(level: .a2).plan(text)).contains("middling"))
        #expect(!Self.surfaces(Self.planner(level: .b1).plan(text)).contains("middling"))
        #expect(Self.surfaces(Self.planner(level: .c2).plan(text)).contains("gossamer"), "слова вне списка — трудные и на C2")
        // Чем выше уровень, тем меньше подсказок.
        let long = (0..<10).map { "middling gossamer" + String(repeating: "x", count: $0) }.joined(separator: " ")
        let counts = WordWiseLevel.allCases.map { Self.planner(level: $0, density: .dense).plan(long).count }
        #expect(counts == counts.sorted(by: >))
    }

    @Test("Плотность: чаще — больше слов и повторов, реже — одно слово раз на главу")
    func densities() {
        let paragraph = "The gossamer curtain moved and the house was still. "
        let text = String(repeating: paragraph, count: 60)  // ≈ 3 000 знаков
        let sparse = Self.planner(density: .sparse).plan(text)
        let normal = Self.planner(density: .normal).plan(text)
        let dense = Self.planner(density: .dense).plan(text)
        #expect(sparse.count == 4, "«gossamer», «curtain», «moved», «still» — по разу на главу")
        #expect(normal.count > sparse.count)
        #expect(dense.count > normal.count)
        // Повтор — не ближе, чем через положенное расстояние.
        for (a, b) in zip(dense, dense.dropFirst()) where a.lemma == b.lemma {
            #expect(b.plainOffset - a.plainOffset >= WordWiseDensity.dense.repeatDistance)
        }
        // Порог плотности двигает и границу знакомых слов.
        let edge = "middling"
        #expect(Self.planner(level: .b1, density: .sparse).plan(edge).isEmpty)
        #expect(Self.planner(level: .b1, density: .normal).plan(edge).isEmpty)
        #expect(Self.planner(level: .a2, density: .sparse).plan(edge).isEmpty, "A2 × 1,5 = 2250 — «middling» знакомо")
        #expect(!Self.planner(level: .a2, density: .normal).plan(edge).isEmpty)
    }

    @Test("Лемма: «ran» → «run», а run — частое слово, значит подсказки нет")
    func lemmaMakesWordFamiliar() {
        let text = "They ran with the gossamer, and the geese ran."
        let plan = Self.planner(map: ["ran": "run", "geese": "goose"]).plan(text)
        #expect(Self.surfaces(plan) == ["gossamer", "geese"])
        #expect(plan.last?.lemma == "goose", "подсказка — лемме, но над словом, как оно в тексте")
        #expect(plan.last?.key == "goose")
    }

    @Test("Знаю, выучено и словарик")
    func knowledge() {
        let text = "The gossamer curtain moved. A house was here."
        let base = Self.planner().plan(text)
        #expect(["gossamer", "curtain", "moved"].allSatisfy(Self.surfaces(base).contains))

        let known = Self.planner().plan(text, knowledge: .init(known: ["gossamer"]))
        #expect(!Self.surfaces(known).contains("gossamer"))
        #expect(Self.surfaces(known).contains("curtain"))

        let learned = Self.planner().plan(text, knowledge: .init(learned: ["curtain"]))
        #expect(!Self.surfaces(learned).contains("curtain"))

        // Слово из словарика, которое ещё учат, подсказывается, даже будучи частым и коротким.
        let learning = Self.planner().plan(text, knowledge: .init(learning: ["house"]))
        #expect(Self.surfaces(learning).contains("house"))
        let lemmaKnown = Self.planner(map: ["moved": "move"]).plan(text, knowledge: .init(known: ["move"]))
        #expect(!Self.surfaces(lemmaKnown).contains("moved"), "«знаю» — по лемме")
    }

    @Test("Имена не подсказываются: заглавная посреди предложения и в начале, если строчной нет")
    func names() {
        let text = "Then Zzyzx arrived. Zzyzx was gossamer. Nobody knew Quillon. Quillon left."
        let plan = Self.planner().plan(text)
        let words = Self.surfaces(plan)
        #expect(!words.contains("Zzyzx"))
        #expect(!words.contains("Quillon"))
        #expect(words.contains("gossamer"))
        #expect(words.contains("arrived"))
        // В немецком заглавные — существительные, отсеивать их нельзя.
        let german = Self.planner(language: "de").plan("Ich sah einen Zauberer.")
        #expect(Self.surfaces(german).contains("Zauberer"))
    }

    @Test("Аббревиатуры, апострофы и французские элизии")
    func tokens() {
        let english = Self.planner().plan("NASA said it wasn't gossamer. Rock'n'roll!")
        #expect(Self.surfaces(english) == ["gossamer"])
        let french = Self.planner(language: "fr").plan("Aujourd'hui l'ambiance de l'hôtel.")
        #expect(Self.surfaces(french) == ["ambiance", "hôtel"])
    }

    @Test("Системный лемматизатор: слово смотрится в предложении; глава в 300 тысяч знаков планируется без зависания")
    func systemLemmatizer() {
        let text = "The children were running through the gossamer fog, and the geese flew away."
        let string = text as NSString
        let words = ["children", "running", "geese", "flew"]
        let ranges = words.map { string.range(of: $0) }
        let lemmas = SystemLemmatizer().lemmas(in: text, at: ranges, language: "en")
        #expect(lemmas == ["child", "run", "goose", "fly"])
        // Русский и испанский тоже; немецкий, французский и португальский системе не даются — тогда nil.
        let russian = "Дети бежали по улицам."
        let ruRanges = ["бежали", "улицам"].map { (russian as NSString).range(of: $0) }
        #expect(SystemLemmatizer().lemmas(in: russian, at: ruRanges, language: "ru") == ["бежать", "улица"])

        let chunk = "The gossamer curtain moved slowly while nobody knew where the fishing boats had gone, and children were running. "
        let big = String(repeating: chunk, count: 300_000 / chunk.count)
        let planner = WordWisePlanner(
            language: "en", frequency: Self.frequency(common: Self.common), level: .b1, density: .dense
        )
        let started = Date()
        let plan = planner.plan(big)
        let elapsed = Date().timeIntervalSince(started)
        #expect(!plan.isEmpty)
        #expect(elapsed < 30, "план главы в 300 тыс. знаков занял \(elapsed) с")
    }

    // MARK: - Подсказки и вёрстка

    @Test("Короткая подсказка: первый вариант, без скобок, не длиннее предела")
    func shorten() {
        #expect(WordWiseLayout.shorten("дом, здание") == "дом")
        #expect(WordWiseLayout.shorten("  лёгкий (о ветре)  ") == "лёгкий")
        #expect(WordWiseLayout.shorten("тонкая паутинообразная ткань") == "тонкая…" || WordWiseLayout.shorten("тонкая паутинообразная ткань").hasSuffix("…"))
        #expect(WordWiseLayout.shorten("тонкая паутинообразная ткань").count <= WordWiseLayout.maxCharacters + 1)
        #expect(WordWiseController.hint(from: "Gossamer", source: "gossamer") == "", "то же слово — перевода нет")
        #expect(WordWiseController.hint(from: nil, source: "gossamer") == "")
        #expect(WordWiseController.hint(from: "паутина.", source: "gossamer") == "паутина")
    }

    static let sentence = "The gossamer curtain moved slowly while nobody knew where the fishing boats had gone. "

    static func node(paragraphs: Int) -> DocumentNode {
        .block(.section(id: nil), attrs: NodeAttributes(), children: (0..<paragraphs).map { _ in
            .block(.paragraph, attrs: NodeAttributes(), children: [.text(String(repeating: sentence, count: 3))])
        })
    }

    static func chapter(wordWise: Bool, settings: ReaderSettings = ReaderSettings(hyphenation: false), paragraphs: Int = 12) -> TypesetChapter {
        AttributedBuilder(settings: settings).build(.init(
            node: node(paragraphs: paragraphs), spineIndex: 0, columnWidth: column.width, columnHeight: column.height,
            bookLanguage: "en", wordWise: wordWise
        ))
    }

    static func hints(in chapter: TypesetChapter, word: String, limit: Int = 100) -> [WordHint] {
        let string = chapter.attributed.string as NSString
        var result: [WordHint] = []
        var range = NSRange(location: 0, length: string.length)
        while result.count < limit {
            let found = string.range(of: word, options: [], range: range)
            guard found.location != NSNotFound else { break }
            result.append(WordHint(range: found, text: "паутина", lemma: word, surface: word))
            range = NSRange(location: found.location + found.length, length: string.length - found.location - found.length)
        }
        return result
    }

    @Test("Вёрстка: место под подсказки — только при включённом режиме, интервал читателя уважается")
    func reserveOnlyWhenOn() {
        #expect(WordWiseLayout.lineHeightMultiple(1.4) == 1.6)
        #expect(WordWiseLayout.lineHeightMultiple(2.0) == 2.2)
        #expect(WordWiseLayout.lineHeightMultiple(1.0) == 1.6)
        let off = Self.chapter(wordWise: false)
        let on = Self.chapter(wordWise: true)
        // Текст и якоря те же — режим меняет только зазоры.
        #expect(on.plainString == off.plainString)
        #expect(on.length == off.length)
        let pagesOff = Paginator().paginate(off, columnSize: Self.column)
        let pagesOn = Paginator().paginate(on, columnSize: Self.column)
        #expect(pagesOn.count > pagesOff.count)
        // Пагинация не зависит от того, какие слова подсказываются: её просто не спрашивают.
        #expect(Paginator().paginate(Self.chapter(wordWise: true), columnSize: Self.column) == pagesOn)
        // Выключенный режим — ровно прежние страницы.
        #expect(Paginator().paginate(Self.chapter(wordWise: false), columnSize: Self.column) == pagesOff)
    }

    @Test("Каждая подсказка помещается в зазор: над каждой строкой страницы")
    func hintsFitInGap() throws {
        let chapter = Self.chapter(wordWise: true)
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        let layout = PageLayout(page: pages[0], chapter: chapter, columnSize: Self.column)
        // Подсказка над первым «gossamer» каждой строки, где оно есть.
        let hints = Self.hints(in: chapter, word: "gossamer").filter {
            NSLocationInRange($0.range.location, layout.visibleRange)
        }
        #expect(hints.count >= 3)
        let placements = layout.hintPlacements(hints, in: chapter)
        #expect(placements.count == hints.count, "в раскладке с зазором места хватает всем")
        for placement in placements {
            let rect = placement.textRect
            #expect(rect.minX >= 0 && rect.maxX <= Self.column.width)
            #expect(rect.maxY <= Self.column.height)
            // Ни одна строка страницы не задевает подсказку.
            for wordRect in layout.rects(for: placement.hint.range) {
                #expect(rect.minY >= wordRect.maxY - 0.5, "подсказка выше слова")
            }
            for index in 0..<layout.lineCount {
                let lineRange = CTLineGetStringRange(layout.lines[index])
                let rects = layout.rects(for: NSRange(location: lineRange.location, length: lineRange.length))
                for lineRect in rects { #expect(!lineRect.intersects(rect), "подсказка не налезает на текст") }
            }
        }
    }

    @Test("Без зазора между строками подсказки отбрасываются, а не налезают на текст")
    func noRoomNoHint() {
        // Плотная строка (интервал 1.0) — зазора нет, подсказки отбрасываются, а не налезают.
        let chapter = Self.chapter(wordWise: false, settings: ReaderSettings(lineHeightMultiple: 1.0, hyphenation: false))
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let hints = Self.hints(in: chapter, word: "gossamer").filter { NSLocationInRange($0.range.location, layout.visibleRange) }
        let placements = layout.hintPlacements(hints, in: chapter)
        #expect(placements.count < hints.count)
    }

    @Test("Подсказки не налезают друг на друга: побеждает левая")
    func overlapsDropped() throws {
        let chapter = Self.chapter(wordWise: true)
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let string = chapter.attributed.string as NSString
        let first = string.range(of: "gossamer")
        let second = string.range(of: "curtain")
        let long = "очень-очень длинная подсказка слов"
        let hints = [
            WordHint(range: first, text: long, lemma: "gossamer", surface: "gossamer"),
            WordHint(range: second, text: long, lemma: "curtain", surface: "curtain"),
        ]
        let placements = layout.hintPlacements(hints, in: chapter)
        #expect(placements.map(\.hint.surface) == ["gossamer"])
    }

    @Test("Отрисовка: подсказка появляется в зазоре над словом, больше нигде")
    func drawsInGap() throws {
        let chapter = Self.chapter(wordWise: true)
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let hint = try #require(Self.hints(in: chapter, word: "gossamer").first { NSLocationInRange($0.range.location, layout.visibleRange) })
        let placement = try #require(layout.hintPlacements([hint], in: chapter).first)

        func render(_ hints: [WordHint]) -> (inGap: Int, elsewhere: Int) {
            let context = CGContext(data: nil, width: Int(Self.column.width), height: Int(Self.column.height), bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: Self.column))
            PageRenderer().draw(layout: layout, chapter: chapter, in: context, theme: .light, images: [:], hints: hints)
            let image = context.makeImage()!
            let data = CFDataGetBytePtr(image.dataProvider!.data)!
            let gap = placement.textRect.insetBy(dx: -1, dy: 0)
            let margin = placement.textRect.insetBy(dx: -4, dy: -4)
            var inGap = 0
            var elsewhere = 0
            for y in 0..<image.height {
                for x in 0..<image.width where data[(image.height - 1 - y) * image.bytesPerRow + x * 4] < 200 {
                    let point = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)
                    if gap.contains(point) { inGap += 1 } else if !margin.contains(point) { elsewhere += 1 }
                }
            }
            return (inGap, elsewhere)
        }
        let without = render([])
        let with = render([hint])
        #expect(without.inGap == 0, "зазор над словом пуст")
        #expect(with.inGap > 15, "подсказка нарисована")
        #expect(with.elsewhere == without.elsewhere, "остальная страница не изменилась")
    }

    @Test("Попадание по подсказке: над словом — да, посреди текста — нет")
    func hitTest() throws {
        let chapter = Self.chapter(wordWise: true)
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let hint = try #require(Self.hints(in: chapter, word: "curtain").first { NSLocationInRange($0.range.location, layout.visibleRange) })
        let placement = try #require(layout.hintPlacements([hint], in: chapter).first)
        let centre = CGPoint(x: placement.textRect.midX, y: placement.textRect.midY)
        #expect(layout.hint(at: centre, among: [hint], in: chapter) == hint)
        let word = try #require(layout.rects(for: hint.range).first)
        #expect(layout.hint(at: CGPoint(x: word.midX, y: word.midY), among: [hint], in: chapter) == nil, "тап по самому слову — не по подсказке")
        #expect(layout.hint(at: CGPoint(x: 5, y: 5), among: [hint], in: chapter) == nil)
    }

    @Test("Слово по смещению читателя находится и в главе с переводом под абзацем")
    func rangeWithInterlinear() throws {
        let plain = Self.chapter(wordWise: true, paragraphs: 3)
        let builder = AttributedBuilder(settings: ReaderSettings(hyphenation: false))
        let input = AttributedBuilder.Input(
            node: Self.node(paragraphs: 3), spineIndex: 0, columnWidth: Self.column.width, columnHeight: Self.column.height,
            bookLanguage: "en", wordWise: true
        )
        let units = builder.translationUnits(input, granularity: .paragraph)
        var translated = input
        translated.interlinear = InterlinearInsert(
            layout: InterlinearLayout(targetLanguage: "ru"),
            translations: Dictionary(uniqueKeysWithValues: units.map { ($0, "Перевод абзаца") })
        )
        let withTranslation = builder.build(translated)
        #expect(!withTranslation.translationRanges.isEmpty)

        let text = plain.plainString as NSString
        var searched = NSRange(location: 0, length: text.length)
        var checked = 0
        while true {
            let found = text.range(of: "gossamer", options: [], range: searched)
            guard found.location != NSNotFound else { break }
            for typeset in [plain, withTranslation] {
                let range = try #require(typeset.typesetRange(plainOffset: found.location, plainLength: found.length))
                #expect((typeset.attributed.string as NSString).substring(with: range) == "gossamer")
                #expect(typeset.translationRange(containing: range.location) == nil)
            }
            checked += 1
            searched = NSRange(location: found.location + found.length, length: text.length - found.location - found.length)
        }
        #expect(checked == 9)
        #expect(plain.typesetRange(plainOffset: plain.plainLength, plainLength: 3) == nil)
    }

    @Test("Мягкий перенос внутри слова входит в его диапазон, а длина — в знаках читателя")
    func rangeWithSoftHyphens() throws {
        var settings = ReaderSettings()
        settings.hyphenation = true
        let chapter = Self.chapter(wordWise: true, settings: settings, paragraphs: 4)
        let text = chapter.plainString as NSString
        var found = text.range(of: "fishing")
        var checked = 0
        while found.location != NSNotFound {
            let range = try #require(chapter.range(forPlain: found))
            #expect(((chapter.attributed.string as NSString).substring(with: range)).replacingOccurrences(of: "\u{00AD}", with: "") == "fishing")
            checked += 1
            let next = found.location + found.length
            found = text.range(of: "fishing", options: [], range: NSRange(location: next, length: text.length - next))
        }
        #expect(checked > 0)
    }

    // MARK: - Сервис и кэш страниц

    static func book() throws -> Data {
        let sections = (0..<3).map { index in
            let paragraphs = (0..<25).map { _ in
                "<p>The rain had not stopped for a week. Nobody knew where the fishing boats had gone.</p>"
            }
            return "<section id=\"s\(index)\"><title><p>Chapter \(index)</p></title>\(paragraphs.joined())</section>"
        }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Word</book-title><lang>en</lang></title-info></description>
        <body>\(sections)</body></FictionBook>
        """.utf8)
    }

    @Test("Сервис: режим меняет страницы и кэш, приход подсказок ничего не перевёрстывает")
    func serviceLayoutAndCache() async throws {
        let cache = PaginationCache(root: Self.temporary("pc"))
        defer { try? FileManager.default.removeItem(at: cache.root) }
        let document = try FB2Document(data: Self.book())
        let make = { TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column, bookKey: "book", diskCache: cache) }
        let service = make()
        let plain = try await service.chapter(at: 1)
        #expect(await service.update(wordWise: true), "режим включили — макет другой")
        #expect(!(await service.update(wordWise: true)), "то же значение — ничего не меняется")
        let reserved = try await service.chapter(at: 1)
        #expect(!reserved.pagesFromCache, "у режима свой кэш страниц")
        #expect(reserved.pages.count > plain.pages.count)
        #expect(reserved.typeset.plainString == plain.typeset.plainString)

        // Второй сервис берёт страницы режима с диска, а обычные — свои.
        let second = make()
        await second.update(wordWise: true)
        let restored = try await second.chapter(at: 1)
        #expect(restored.pagesFromCache)
        #expect(restored.pages == reserved.pages)
        let third = make()
        let ordinary = try await third.chapter(at: 1)
        #expect(ordinary.pagesFromCache)
        #expect(ordinary.pages == plain.pages)

        // Выключили — прежние страницы.
        #expect(await service.update(wordWise: false))
        #expect(try await service.chapter(at: 1).pages == plain.pages)
    }

    // MARK: - Настройки, «знаю», кэш переводов

    @Test("Настройки: включён — на книгу, уровень и плотность — общие")
    func settingsPersistence() {
        let defaults = UserDefaults(suiteName: "wordwise-\(UUID().uuidString)")!
        let first = UUID()
        let second = UUID()
        #expect(WordWiseSettings.load(book: first, defaults: defaults) == WordWiseSettings())
        WordWiseSettings(isEnabled: true, level: .c1, density: .dense).save(book: first, defaults: defaults)
        #expect(WordWiseSettings.load(book: first, defaults: defaults) == WordWiseSettings(isEnabled: true, level: .c1, density: .dense))
        let other = WordWiseSettings.load(book: second, defaults: defaults)
        #expect(!other.isEnabled, "у другой книги режим выключен")
        #expect(other.level == .c1 && other.density == .dense, "а уровень и плотность — читателя")
    }

    @Test("«Знаю»: по языку, без регистра, навсегда")
    func knownStore() {
        let defaults = UserDefaults(suiteName: "wordwise-\(UUID().uuidString)")!
        let known = WordWiseKnown(defaults: defaults)
        known.insert("Gossamer", language: "en")
        known.insert("gift", language: "en")
        known.insert("Gift", language: "de")
        #expect(known.words(language: "en") == ["gossamer", "gift"])
        #expect(WordWiseKnown(defaults: defaults).words(language: "de") == ["gift"])
        known.remove("GIFT", language: "en")
        #expect(known.words(language: "en") == ["gossamer"])
        known.removeAll(language: "en")
        #expect(known.words(language: "en").isEmpty)
        #expect(known.words(language: "de") == ["gift"])
    }

    @Test("Кэш переводов: по паре языков, пустая строка тоже помнится")
    func translationCache() {
        let root = Self.temporary("ww")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = WordTranslationCache(root: root)
        #expect(cache.load(source: "en", target: "ru").isEmpty)
        cache.save(["gossamer": "паутина", "boats": ""], source: "en", target: "ru")
        #expect(cache.load(source: "en", target: "ru") == ["gossamer": "паутина", "boats": ""])
        #expect(cache.load(source: "en", target: "de").isEmpty)
        #expect(cache.load(source: "fr", target: "ru").isEmpty)
    }

    // MARK: - Контроллер

    @MainActor
    static func controller(
        book: UUID = UUID(), root: URL, defaults: UserDefaults, service: TypesetService, language: String? = "en",
        translate: @escaping InterlinearController.Translate
    ) -> WordWiseController {
        WordWiseController(
            bookID: book, sourceLanguage: language, service: service, broker: InterlinearBroker(),
            targetLanguage: "ru", cache: WordTranslationCache(root: root), defaults: defaults, translate: translate,
            lemmatizer: StubLemmatizer(),
            frequency: { _ in Self.frequency(common: Self.common) }
        )
    }

    @MainActor
    @Test("Контроллер: включение меняет вёрстку один раз, слова переводятся пакетами, подсказки — на странице")
    func controllerEndToEnd() async throws {
        let root = Self.temporary("ww")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "wordwise-\(UUID().uuidString)")!
        let document = try FB2Document(data: Self.book())
        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column)
        var requests: [[String]] = []
        let controller = Self.controller(root: root, defaults: defaults, service: service) { texts, source, target in
            requests.append(texts)
            #expect(source == "en")
            #expect(target == "ru")
            return Dictionary(uniqueKeysWithValues: texts.map { ($0, "перевод-" + $0) })
        }
        var layoutChanges = 0
        controller.onLayoutChanged = { layoutChanges += 1 }
        await controller.prepare(spine: 0)
        #expect(controller.status == .off)
        let plainPages = try await service.chapter(at: 0).pages.count

        await controller.update(WordWiseSettings(isEnabled: true, level: .b1, density: .dense))
        #expect(layoutChanges == 1)
        for _ in 0..<300 where controller.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.status == .ready)
        // Слова главы — rain, week, fishing, boats (общий кэш: повторы не переспрашиваются).
        let asked = Set(requests.flatMap { $0 })
        #expect(asked.isSuperset(of: ["rain", "week", "fishing", "boats"]))
        #expect(requests.flatMap { $0 }.count == asked.count, "слово переводится один раз")
        #expect((requests.first?.count ?? 0) <= WordWiseController.firstBatch)

        let chapter = try await service.chapter(at: 0)
        #expect(chapter.pages.count > plainPages, "зазор под подсказки увеличил число страниц")
        let hints = controller.hints(in: chapter.typeset, range: NSRange(location: 0, length: chapter.typeset.length))
        #expect(!hints.isEmpty)
        let string = chapter.typeset.attributed.string as NSString
        for hint in hints {
            #expect(hint.text == "перевод-" + hint.lemma)
            #expect(string.substring(with: hint.range).replacingOccurrences(of: "\u{00AD}", with: "").lowercased() == hint.surface.lowercased())
        }
        // Приход подсказок страницы не перевёрстывает: та же глава, те же страницы.
        let again = try await service.chapter(at: 0)
        #expect(again.pages == chapter.pages)

        // Смена уровня и плотности вёрстку не трогает.
        await controller.update(WordWiseSettings(isEnabled: true, level: .a2, density: .sparse))
        #expect(layoutChanges == 1)
        // Выключили — макет вернулся.
        await controller.update(WordWiseSettings(isEnabled: false, level: .a2, density: .sparse))
        #expect(layoutChanges == 2)
        #expect(try await service.chapter(at: 0).pages.count == plainPages)
        #expect(controller.hints(in: chapter.typeset, range: NSRange(location: 0, length: chapter.typeset.length)).isEmpty)
    }

    @MainActor
    @Test("Контроллер: перевод берётся с диска, второй раз переводчика не зовут; «знаю» скрывает слово навсегда")
    func controllerCachesAndKnows() async throws {
        let root = Self.temporary("ww")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "wordwise-\(UUID().uuidString)")!
        let document = try FB2Document(data: Self.book())
        let book = UUID()
        var calls = 0
        let translate: InterlinearController.Translate = { texts, _, _ in
            calls += 1
            return Dictionary(uniqueKeysWithValues: texts.map { ($0, "т-" + $0) })
        }
        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column)
        let controller = Self.controller(book: book, root: root, defaults: defaults, service: service, translate: translate)
        await controller.prepare(spine: 0)
        await controller.update(WordWiseSettings(isEnabled: true, level: .b1, density: .dense))
        for _ in 0..<300 where controller.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        let chapter = try await service.chapter(at: 0)
        let whole = NSRange(location: 0, length: chapter.typeset.length)
        let hints = controller.hints(in: chapter.typeset, range: whole)
        let rain = try #require(hints.first { $0.lemma == "rain" })

        controller.markKnown(rain)
        #expect(controller.isKnown(rain))
        #expect(!controller.hints(in: chapter.typeset, range: whole).contains { $0.lemma == "rain" }, "скрыто сразу")
        #expect(controller.knownCount == 1)

        // Новая читалка (другая книга!) — перевод с диска, «знаю» помнится.
        calls = 0
        let other = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column)
        let again = Self.controller(book: UUID(), root: root, defaults: defaults, service: other, translate: translate)
        await again.prepare(spine: 0)
        await again.update(WordWiseSettings(isEnabled: true, level: .b1, density: .dense))
        for _ in 0..<300 where again.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        #expect(calls == 0, "слова уже переведены — общий кэш пары языков")
        let secondChapter = try await other.chapter(at: 0)
        let secondHints = again.hints(in: secondChapter.typeset, range: NSRange(location: 0, length: secondChapter.typeset.length))
        #expect(!secondHints.isEmpty)
        #expect(!secondHints.contains { $0.lemma == "rain" }, "«знаю» — навсегда, в любой книге")

        // Забыть «знаю» — подсказка возвращается.
        again.resetKnown()
        for _ in 0..<200 where again.hints(in: secondChapter.typeset, range: NSRange(location: 0, length: secondChapter.typeset.length)).allSatisfy({ $0.lemma != "rain" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(again.knownCount == 0)
        #expect(again.hints(in: secondChapter.typeset, range: NSRange(location: 0, length: secondChapter.typeset.length)).contains { $0.lemma == "rain" })
    }

    @MainActor
    @Test("Контроллер: словарик — выученное не подсказывается, учимое подсказывается своим переводом")
    func controllerVocabulary() async throws {
        let root = Self.temporary("ww")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "wordwise-\(UUID().uuidString)")!
        let document = try FB2Document(data: Self.book())
        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column)
        let controller = Self.controller(root: root, defaults: defaults, service: service) { texts, _, _ in
            Dictionary(uniqueKeysWithValues: texts.map { ($0, "т-" + $0) })
        }
        var learned = VocabularyWord(term: "week", context: "a week", spineIndex: 0, characterOffset: 0, language: "en")
        learned.card = ReviewCard(repetitions: 5, interval: 30, due: Date(), lastReviewedAt: Date())
        var learning = VocabularyWord(term: "boats", context: "the boats", spineIndex: 0, characterOffset: 0, language: "en",
                                      translation: "лодки, шхуны")
        learning.card = ReviewCard(repetitions: 1, interval: 1, due: Date(), lastReviewedAt: Date())
        var common = VocabularyWord(term: "nobody", context: "nobody knew", spineIndex: 0, characterOffset: 0, language: "en",
                                    translation: "никто")
        common.card = ReviewCard(repetitions: 0, interval: 0, due: Date(), lastReviewedAt: Date())
        controller.setVocabulary([learned, learning, common])
        await controller.prepare(spine: 0)
        await controller.update(WordWiseSettings(isEnabled: true, level: .b1, density: .dense))
        for _ in 0..<300 where controller.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        let chapter = try await service.chapter(at: 0)
        let hints = controller.hints(in: chapter.typeset, range: NSRange(location: 0, length: chapter.typeset.length))
        #expect(!hints.contains { $0.lemma == "week" }, "выучено — подсказки нет")
        #expect(hints.contains { $0.lemma == "rain" })
        // Слово, которое учат, подсказывается своим переводом из словарика — и частое тоже.
        #expect(hints.first { $0.lemma == "boats" }?.text == "лодки")
        #expect(hints.first { $0.surface == "Nobody" || $0.surface == "nobody" }?.text == "никто")
    }

    @MainActor
    @Test("Контроллер: книга на языке читателя, язык без списка — режим не включается")
    func controllerUnavailable() async throws {
        let root = Self.temporary("ww")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "wordwise-\(UUID().uuidString)")!
        let document = try FB2Document(data: Self.book())
        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column)
        let same = Self.controller(root: root, defaults: defaults, service: service, language: "ru-RU") { _, _, _ in [:] }
        await same.update(WordWiseSettings(isEnabled: true))
        #expect(!same.isActive)
        #expect(same.status == .sameLanguage)
        #expect(!(await service.update(wordWise: false)), "макет остался прежним — зазора не резервировали")

        let unsupported = WordWiseController(
            bookID: UUID(), sourceLanguage: "ja", service: service, broker: InterlinearBroker(), targetLanguage: "ru",
            cache: WordTranslationCache(root: root), defaults: defaults, translate: { _, _, _ in [:] },
            lemmatizer: StubLemmatizer(), frequency: { _ in nil }
        )
        await unsupported.update(WordWiseSettings(isEnabled: true))
        #expect(!unsupported.isActive)
        #expect(unsupported.status == .unsupportedLanguage)
    }

    @MainActor
    @Test("Контроллер: без переводчика — понятная ошибка, без зависания")
    func controllerFailure() async throws {
        let root = Self.temporary("ww")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "wordwise-\(UUID().uuidString)")!
        let service = TypesetService(document: try FB2Document(data: Self.book()), settings: ReaderSettings(), columnSize: Self.column)
        let controller = Self.controller(root: root, defaults: defaults, service: service) { _, _, _ in throw InterlinearError.unavailable }
        await controller.prepare(spine: 0)
        await controller.update(WordWiseSettings(isEnabled: true, density: .dense))
        for _ in 0..<300 {
            if case .failed = controller.status { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed(let message) = controller.status else {
            Issue.record("ожидалась ошибка, статус: \(controller.status)")
            return
        }
        #expect(!message.isEmpty)
    }

    @MainActor
    @Test("Очередь переводчика: работы другой пары не теряются после разбора первой")
    func brokerReschedules() async throws {
        let broker = InterlinearBroker()
        broker.attach()
        async let first = broker.translate(["a"], from: "en", to: "ru")
        try await Task.sleep(for: .milliseconds(20))
        async let second = broker.translate(["b"], from: "de", to: "ru")
        try await Task.sleep(for: .milliseconds(20))
        // Хост разбирает пару, на которую его настроили последней (de → ru).
        let pair = try #require(broker.pair)
        let job = try #require(broker.takeJob(for: pair))
        broker.finish(job, with: ["b": "б"])
        #expect(try await second == ["b": "б"])
        // Работа en → ru осталась в очереди; хост говорит, что закончил, — пара переключается на неё.
        broker.drainFinished()
        #expect(broker.pair == InterlinearBroker.Pair(source: "en", target: "ru"))
        let restPair = try #require(broker.pair)
        let rest = try #require(broker.takeJob(for: restPair))
        broker.finish(rest, with: ["a": "а"])
        #expect(try await first == ["a": "а"])
    }
}

extension TypesetChapter {
    /// Короткое имя для теста: слово читателя → диапазон в строке вёрстки.
    fileprivate func range(forPlain plain: NSRange) -> NSRange? {
        typesetRange(plainOffset: plain.location, plainLength: plain.length)
    }
}
