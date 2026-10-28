import CoreGraphics
import Foundation
import Testing
@testable import MBookFormats

/// Синтетическая книга для оглавления (ADR-113): страницы из строк с позициями, кеглем и
/// жирностью — как их отдают PDFKit и Vision, но без файла.
enum TOCFixture {
    static let size = CGSize(width: 400, height: 600)
    static let body = 10.0

    struct Line {
        var text: String
        var y: Double
        var x: Double = 40
        var size: Double = TOCFixture.body
        var bold = false
        var width: Double?
    }

    static func line(_ line: Line) -> ReflowLine {
        let width = line.width ?? min(Double(line.text.count) * line.size * 0.5, 320)
        return ReflowLine(line.text, rect: CGRect(x: line.x, y: line.y, width: width, height: line.size * 1.2), size: line.size, bold: line.bold)
    }

    static func page(_ index: Int, _ lines: [Line]) -> ReflowPage {
        ReflowPage(index: index, size: size, lines: lines.map(line))
    }

    /// Абзац прозы: полные строки основным кеглем, с `top` вниз.
    static func prose(from top: Double, count: Int, seed: Int) -> [Line] {
        let words = ["вечер", "дорога", "окно", "свет", "ветер", "дом", "река", "город", "поле", "небо", "слово", "письмо"]
        return (0..<count).map { row in
            let text = (0..<9).map { words[(seed * 7 + row * 3 + $0) % words.count] }.joined(separator: " ")
            return Line(text: text, y: top + Double(row) * 13, width: 320)
        }
    }

    /// Номер страницы внизу по центру.
    static func folio(_ text: String) -> Line { Line(text: text, y: 570, x: 195, width: 12) }
}

@Suite("Оглавление по тексту: печатные номера")
struct PrintedPagesTests {
    @Test func labels() {
        #expect(PrintedLabel.parse("120") == .arabic(120))
        #expect(PrintedLabel.parse("xiv") == .roman(14))
        #expect(PrintedLabel.parse("XIV") == .roman(14))
        #expect(PrintedLabel.parse("ХIV") == .roman(14))  // русская «Х» от распознавания
        #expect(PrintedLabel.parse("Xiv") == nil)
        #expect(PrintedLabel.parse("mix") == nil)  // 1009 — не предисловие
        #expect(PrintedLabel.parse("слово") == nil)
        #expect(PrintedLabel.parse("0") == nil)
        #expect(PrintedLabel.roman(14).description == "xiv")
    }

    @Test func folios() {
        let page = TOCFixture.page(5, TOCFixture.prose(from: 60, count: 30, seed: 1) + [TOCFixture.folio("— 12 —")])
        #expect(FolioDetector.label(on: page, pageCount: 300) == .arabic(12))
        let header = TOCFixture.page(6, [.init(text: "14 ГЛАВА ПЕРВАЯ", y: 20, x: 40, width: 150)] + TOCFixture.prose(from: 60, count: 30, seed: 2))
        #expect(FolioDetector.label(on: header, pageCount: 300) == .arabic(14))
        let roman = TOCFixture.page(3, TOCFixture.prose(from: 60, count: 30, seed: 3) + [TOCFixture.folio("vii")])
        #expect(FolioDetector.label(on: roman, pageCount: 300) == .roman(7))
        let none = TOCFixture.page(7, TOCFixture.prose(from: 60, count: 30, seed: 4))
        #expect(FolioDetector.label(on: none, pageCount: 300) == nil)
        // Число в строке прозы посреди страницы — не номер.
        let middle = TOCFixture.page(8, [.init(text: "В 1812 году", y: 300)])
        #expect(FolioDetector.label(on: middle, pageCount: 300) == nil)
    }

    @Test func constantOffset() {
        // Обложка, форзац, титул: печатная 1 — шестая страница файла (индекс 5).
        let observations = (7..<100).map { PrintedPageMap.Observation(page: $0, label: .arabic($0 - 5 + 1)) }
        let map = PrintedPageMap(observations: observations, pageCount: 120)
        #expect(map.segments.count == 1)
        #expect(map.page(for: .arabic(120 - 100)) == 24)
        #expect(map.page(for: .arabic(3)) == 7)
        #expect(map.page(for: .arabic(1)) == 5)  // до первого наблюдения — продолжение
        #expect(map.label(forPage: 24) == .arabic(20))
        #expect(map.label(forPage: 2) == nil)  // до печатной 1
    }

    @Test func insertAndRomanPreface() {
        var observations: [PrintedPageMap.Observation] = []
        // Предисловие v…xii на страницах файла 4…11.
        for page in 4...11 { observations.append(.init(page: page, label: .roman(page + 1))) }
        // Текст 1…60 на страницах 14…73, затем вклейка 4 страницы без номеров, дальше 61… на 78….
        for page in 14...73 { observations.append(.init(page: page, label: .arabic(page - 13))) }
        for page in 78...200 { observations.append(.init(page: page, label: .arabic(page - 17))) }
        // Шум: номер сноски «3» в углу страницы 100 и «1812» в колонтитуле.
        observations.append(.init(page: 100, label: .arabic(3)))
        observations.append(.init(page: 150, label: .arabic(1812)))
        let map = PrintedPageMap(observations: observations, pageCount: 210)
        #expect(map.segments.filter(\.roman).count == 1)
        #expect(map.segments.filter { !$0.roman }.map(\.offset) == [13, 17])
        #expect(map.page(for: .roman(8)) == 7)
        #expect(map.page(for: .arabic(30)) == 43)
        #expect(map.page(for: .arabic(120)) == 137)
        #expect(map.page(for: .arabic(61)) == 78)
        #expect(map.label(forPage: 137) == .arabic(120))
        #expect(map.label(forPage: 7) == .roman(8))
    }

    @Test func chapterStartWithoutFolio() {
        // У первой страницы главы номера нет; смещение после вклейки — правое.
        var observations: [PrintedPageMap.Observation] = []
        for page in 10...40 { observations.append(.init(page: page, label: .arabic(page - 9))) }
        for page in 46...90 { observations.append(.init(page: page, label: .arabic(page - 13))) }
        let map = PrintedPageMap(observations: observations, pageCount: 100)
        // Печатная 32 — страница 45 (без номера, начало главы), не 41 (вклейка).
        #expect(map.page(for: .arabic(32)) == 45)
    }
}

@Suite("Оглавление по тексту: страница «Содержание»")
struct ContentsPageTests {
    static func parsed(_ text: String) -> String? {
        ContentsPageParser.parseLine(text).map { "\($0.title)|\($0.label)" }
    }

    @Test func lines() {
        #expect(Self.parsed("Глава 1. Начало ........ 15") == "Глава 1. Начало|15")
        #expect(Self.parsed("Предисловие ..... v") == "Предисловие|v")
        #expect(Self.parsed("Chapter 12 ....... 205") == "Chapter 12|205")
        #expect(Self.parsed("Часть вторая 87") == "Часть вторая|87")
        #expect(ContentsPageParser.parseLine("Глава 12") == nil)  // номер главы, не страница
        #expect(ContentsPageParser.parseLine("Chapter IV") == nil)
        #expect(ContentsPageParser.parseLine("Пётр I") == nil)
        #expect(ContentsPageParser.parseLine("Пушкин 12, 45") == nil)  // указатель
        #expect(ContentsPageParser.parseLine("12") == nil)
        #expect(ContentsPageParser.isContentsTitle("СОДЕРЖАНИЕ"))
        #expect(ContentsPageParser.isContentsTitle("Contents"))
        #expect(!ContentsPageParser.isContentsTitle("Содержание главы"))
    }

    static func contentsPage(_ index: Int) -> ReflowPage {
        TOCFixture.page(index, [
            .init(text: "СОДЕРЖАНИЕ", y: 60, x: 150, size: 14, bold: true),
            .init(text: "Предисловие ........ v", y: 100, width: 320),
            .init(text: "ЧАСТЬ ПЕРВАЯ", y: 125, width: 100),
            .init(text: "Глава 1. Утро", y: 145, x: 55, width: 120),
            .init(text: "3", y: 145, x: 345, width: 8),  // номер отдельным куском у правого края
            .init(text: "Глава 2. Дорога через лес, которая оказалась", y: 165, x: 55, width: 300),
            .init(text: "длиннее, чем казалось ........ 18", y: 178, x: 55, width: 290),
            .init(text: "Глава 3. Река .......... 41", y: 198, x: 55, width: 300),
            .init(text: "ЧАСТЬ ВТОРАЯ", y: 223, width: 100),
            .init(text: "Глава 4. Город .......... 66", y: 243, x: 55, width: 300),
            .init(text: "Глава 5. Письмо ......... 50", y: 263, x: 55, width: 300),  // опечатка разбора: не по порядку
            .init(text: "Глава 6. Вечер .......... 97", y: 283, x: 55, width: 300),
            TOCFixture.folio("5"),
        ])
    }

    @Test func parsesPage() throws {
        let pages = [TOCFixture.page(0, TOCFixture.prose(from: 60, count: 30, seed: 0)), Self.contentsPage(5)]
        let found = try #require(ContentsPageParser.find(pages: pages, pageCount: 200))
        #expect(found.pages == [5])
        let titles = found.entries.map(\.title)
        #expect(titles == ["Предисловие", "ЧАСТЬ ПЕРВАЯ", "Глава 1. Утро", "Глава 2. Дорога через лес, которая оказалась длиннее, чем казалось",
                           "Глава 3. Река", "ЧАСТЬ ВТОРАЯ", "Глава 4. Город", "Глава 6. Вечер"])
        #expect(found.entries.map(\.label) == [.roman(5), .arabic(3), .arabic(3), .arabic(18), .arabic(41), .arabic(66), .arabic(66), .arabic(97)])
        #expect(found.entries.map(\.level) == [0, 0, 1, 1, 1, 0, 1, 1])
    }

    @Test func continuesOnNextPage() throws {
        let first = TOCFixture.page(3, [.init(text: "Оглавление", y: 60, x: 160, size: 14)]
            + (1...20).map { .init(text: "Глава \($0). Название \($0) ........ \($0 * 10)", y: 90 + Double($0) * 20, width: 300) })
        let second = TOCFixture.page(4, (21...30).map { .init(text: "Глава \($0). Название \($0) ........ \($0 * 10)", y: 60 + Double($0 - 20) * 20, width: 300) })
        let found = try #require(ContentsPageParser.find(pages: [first, second], pageCount: 400))
        #expect(found.pages == [3, 4])
        #expect(found.entries.count == 30)
        #expect(found.entries.last?.label == .arabic(300))
    }

    @Test func tableIsNotContents() {
        // Таблица в середине книги без заголовка «Содержание» — не содержание.
        let table = TOCFixture.page(150, (0..<10).map { .init(text: "Строка таблицы \($0) ....... \($0 + 5)", y: 100 + Double($0) * 20, width: 300) })
        #expect(ContentsPageParser.find(pages: [table], pageCount: 400) == nil)
    }
}

@Suite("Оглавление по тексту: заголовки на страницах")
struct HeadingDetectorTests {
    /// Книга: у каждой главы — «Глава N» крупно со спуском и название, дальше проза; на
    /// остальных страницах — колонтитул, проза и номер.
    static func book(chapters: [(page: Int, title: String)], pageCount: Int, offset: Int = 4) -> [ReflowPage] {
        let starts = Dictionary(uniqueKeysWithValues: chapters.enumerated().map { ($0.element.page, ($0.offset + 1, $0.element.title)) })
        return (0..<pageCount).map { index in
            var lines: [TOCFixture.Line] = []
            if let (number, title) = starts[index] {
                lines.append(.init(text: "Глава \(number)", y: 150, x: 170, size: 16, bold: true, width: 70))
                lines.append(.init(text: title, y: 175, x: 140, size: 14, bold: true, width: 130))
                lines += TOCFixture.prose(from: 220, count: 24, seed: index)
            } else {
                lines.append(.init(text: "Война и мир", y: 20, x: 160, size: 8, width: 60))
                lines += TOCFixture.prose(from: 60, count: 36, seed: index)
                if index > offset { lines.append(TOCFixture.folio(String(index - offset))) }
            }
            return TOCFixture.page(index, lines)
        }
    }

    @Test func chaptersByLayout() {
        let pages = Self.book(chapters: [(6, "Утро"), (14, "Дорога"), (25, "Река"), (33, "Город")], pageCount: 40)
        let found = HeadingDetector.candidates(pages: pages)
        #expect(found.map(\.page) == [6, 14, 25, 33])
        #expect(found.map(\.title) == ["Глава 1. Утро", "Глава 2. Дорога", "Глава 3. Река", "Глава 4. Город"])
        #expect(Set(found.map(\.level)) == [0])
    }

    @Test func proseIsNotHeading() {
        // Короткая последняя строка абзаца и строка после просвета основным кеглем — не заголовки.
        var lines = TOCFixture.prose(from: 60, count: 10, seed: 1)
        lines.append(.init(text: "и всё.", y: 60 + 10 * 13, width: 30))
        lines += TOCFixture.prose(from: 60 + 14 * 13, count: 10, seed: 2)
        let page = TOCFixture.page(0, lines)
        #expect(HeadingDetector.candidates(pages: [page]).isEmpty)
    }

    @Test func romanAndParts() {
        var pages: [ReflowPage] = []
        let marks: [Int: TOCFixture.Line] = [
            2: .init(text: "ЧАСТЬ ПЕРВАЯ", y: 200, x: 140, size: 18, bold: true, width: 120),
            3: .init(text: "I", y: 150, x: 195, size: 16, width: 10),
            8: .init(text: "II", y: 150, x: 193, size: 16, width: 14),
            12: .init(text: "ЧАСТЬ ВТОРАЯ", y: 200, x: 140, size: 18, bold: true, width: 120),
            13: .init(text: "III", y: 150, x: 190, size: 16, width: 20),
        ]
        for index in 0..<16 {
            var lines = [TOCFixture.Line]()
            if let mark = marks[index] {
                lines.append(mark)
                if index != 2, index != 12 { lines += TOCFixture.prose(from: 200, count: 26, seed: index) }
            } else {
                lines += TOCFixture.prose(from: 60, count: 36, seed: index)
            }
            pages.append(TOCFixture.page(index, lines))
        }
        let found = HeadingDetector.candidates(pages: pages)
        #expect(found.map(\.title) == ["ЧАСТЬ ПЕРВАЯ", "I", "II", "ЧАСТЬ ВТОРАЯ", "III"])
        #expect(found.map(\.level) == [0, 1, 1, 0, 1])
    }
}

@Suite("Оглавление по тексту: сборка и правки")
struct AutoTOCBuilderTests {
    /// Скан-книга: обложка и титул (0–3), содержание на странице 4 с печатными номерами,
    /// печатная 1 — страница 5; вклейка из двух страниц без номеров после печатной 20.
    static func book() -> [ReflowPage] {
        let chapters: [(printed: Int, title: String)] = [(3, "Утро"), (12, "Дорога"), (24, "Река"), (31, "Город")]
        func file(_ printed: Int) -> Int { printed <= 20 ? printed + 4 : printed + 6 }
        let starts = Dictionary(uniqueKeysWithValues: chapters.enumerated().map { (file($0.element.printed), ($0.offset + 1, $0.element.title)) })
        var pages: [ReflowPage] = []
        for index in 0..<42 {
            var lines: [TOCFixture.Line] = []
            if index == 4 {
                lines.append(.init(text: "Содержание", y: 60, x: 160, size: 14))
                for (number, chapter) in chapters.enumerated() {
                    lines.append(.init(text: "Глава \(number + 1). \(chapter.title) ........ \(chapter.printed)", y: 100 + Double(number) * 20, width: 300))
                }
            } else if index < 4 || index == 25 || index == 26 {
                lines.append(.init(text: index == 1 ? "ВОЙНА И МИР" : "Иллюстрация", y: 280, x: 150, size: 12, width: 100))
            } else if let (number, title) = starts[index] {
                // Начало главы: номера страницы нет.
                lines.append(.init(text: "Глава \(number)", y: 150, x: 170, size: 16, bold: true, width: 70))
                lines.append(.init(text: title, y: 175, x: 170, size: 14, bold: true, width: 70))
                lines += TOCFixture.prose(from: 220, count: 24, seed: index)
            } else {
                lines += TOCFixture.prose(from: 60, count: 36, seed: index)
                let printed = index <= 24 ? index - 4 : index - 6
                lines.append(TOCFixture.folio(String(printed)))
            }
            pages.append(TOCFixture.page(index, lines))
        }
        return pages
    }

    @Test func contentsMappedAndVerified() {
        let toc = AutoTOCBuilder.build(pages: Self.book(), pageCount: 42)
        #expect(toc.source == .contents)
        #expect(toc.contentsPages == [4])
        #expect(toc.entries.map(\.title) == ["Глава 1. Утро", "Глава 2. Дорога", "Глава 3. Река", "Глава 4. Город"])
        #expect(toc.entries.map(\.page) == [7, 16, 30, 37])
        #expect(toc.entries.allSatisfy { $0.verified })
        #expect(toc.entries.map(\.printed) == [.arabic(3), .arabic(12), .arabic(24), .arabic(31)])
        // «стр. 120» → страница файла, с учётом вклейки.
        #expect(toc.map.page(for: .arabic(10)) == 14)
        #expect(toc.map.page(for: .arabic(28)) == 34)
    }

    @Test func onlyFrontRecognized() {
        // У скана распознаны только первые страницы: содержание есть, заголовков глав ещё нет.
        let pages = Self.book().filter { $0.index < 12 }
        let toc = AutoTOCBuilder.build(pages: pages, pageCount: 42)
        #expect(toc.source == .contents)
        #expect(toc.entries.first?.page == 7)
        #expect(toc.entries.first?.verified == true)
        // Дальше — по колонтитулам начала (смещение 4), без вклейки: печатная 24 → 28.
        #expect(toc.entries.map(\.page) == [7, 16, 28, 35])
        #expect(toc.entries.dropFirst().allSatisfy { !$0.verified })
        let wanted = AutoTOCBuilder.verificationPages(for: toc, have: Set(pages.map(\.index)))
        #expect(wanted.contains(16) && wanted.contains(28) && wanted.contains(30))
        // Распознали проверочные страницы — пункты встали на места.
        let more = Self.book().filter { $0.index < 12 || wanted.contains($0.index) }
        let rebuilt = AutoTOCBuilder.build(pages: more, pageCount: 42)
        #expect(rebuilt.entries.map(\.page) == [7, 16, 30, 37])
    }

    @Test func headingsWithoutContents() {
        let pages = HeadingDetectorTests.book(chapters: [(6, "Утро"), (14, "Дорога"), (25, "Река")], pageCount: 30)
        let toc = AutoTOCBuilder.build(pages: pages, pageCount: 30)
        #expect(toc.source == .headings)
        #expect(toc.entries.map(\.page) == [6, 14, 25])
        #expect(toc.entries.map(\.printed) == [.arabic(2), .arabic(10), .arabic(21)])
    }

    @Test func nothingFound() {
        let pages = (0..<10).map { TOCFixture.page($0, TOCFixture.prose(from: 60, count: 36, seed: $0)) }
        let toc = AutoTOCBuilder.build(pages: pages, pageCount: 10)
        #expect(toc.source == .none)
        #expect(toc.entries.isEmpty)
    }

    @Test func editsSurviveRebuild() throws {
        let pages = Self.book().filter { $0.index < 12 }
        var toc = AutoTOCBuilder.build(pages: pages, pageCount: 42)
        let first = toc.entries[0].id
        toc.rename(first, to: "Утро в деревне")
        toc.remove(toc.entries[1].id)
        let added = toc.add(title: "Вклейка", page: 25)
        #expect(toc.isEdited)
        #expect(added.printed == .arabic(21))
        #expect(toc.entries.map(\.title) == ["Утро в деревне", "Вклейка", "Глава 3. Река", "Глава 4. Город"])
        let fresh = AutoTOCBuilder.build(pages: Self.book(), pageCount: 42).keepingEdits(of: toc)
        #expect(fresh.entries.map(\.title) == ["Утро в деревне", "Вклейка", "Глава 3. Река", "Глава 4. Город"])
        #expect(fresh.entries.map(\.page) == [7, 25, 30, 37])
        #expect(fresh.entries[0].id == first)
        #expect(fresh.entries[0].autoTitle == "Глава 1. Утро")
        // Переименовали обратно — правки нет.
        var back = fresh
        back.rename(first, to: "Глава 1. Утро")
        #expect(back.entries[0].autoTitle == nil)
        // Файл: записали и прочитали то же.
        let decoded = try #require(AutoTOC.decode(try fresh.encoded()))
        #expect(decoded.entries == fresh.entries)
        #expect(decoded.map == fresh.map)
    }

    @Test func djvuWordsToLines() {
        let words: [(text: String, rect: CGRect)] = [
            ("Глава", CGRect(x: 0.4, y: 0.2, width: 0.08, height: 0.03)),
            ("1", CGRect(x: 0.49, y: 0.205, width: 0.02, height: 0.03)),
            ("текст", CGRect(x: 0.1, y: 0.3, width: 0.1, height: 0.015)),
            ("идёт", CGRect(x: 0.21, y: 0.301, width: 0.08, height: 0.015)),
        ]
        let lines = TOCText.lines(words: words, pageSize: CGSize(width: 400, height: 600))
        #expect(lines.map(\.text) == ["Глава 1", "текст идёт"])
        #expect(lines[0].size > lines[1].size)
    }
}
