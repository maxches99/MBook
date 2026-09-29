import CoreGraphics
import Foundation
import Testing
@testable import MBookOCR

@Suite("Распознавание: язык, сборка текста, кэш")
struct OCRTextTests {
    /// Строка страницы по её верху и левому краю в долях сверху вниз (как её видит читатель).
    static func line(_ text: String, top: Double, left: Double = 0.1, right: Double = 0.9, height: Double = 0.02) -> RecognizedLine {
        RecognizedLine(text: text, box: CGRect(x: left, y: 1 - top - height, width: right - left, height: height))
    }

    // MARK: - Язык

    @Test("Язык книги — первым, английский следом; без языка — русский, английский, украинский")
    func languages() {
        #expect(OCRLanguages.languages(forBookLanguage: nil) == ["ru-RU", "en-US", "uk-UA"])
        #expect(OCRLanguages.languages(forBookLanguage: "") == ["ru-RU", "en-US", "uk-UA"])
        #expect(OCRLanguages.languages(forBookLanguage: "ru") == ["ru-RU", "en-US"])
        #expect(OCRLanguages.languages(forBookLanguage: "uk-UA") == ["uk-UA", "en-US"])
        #expect(OCRLanguages.languages(forBookLanguage: "ukr") == ["uk-UA", "en-US"])
        #expect(OCRLanguages.languages(forBookLanguage: "en_GB") == ["en-US"])
        #expect(OCRLanguages.languages(forBookLanguage: "de") == ["de-DE", "en-US"])
        // Язык, которого нет в списке, — как без языка.
        #expect(OCRLanguages.languages(forBookLanguage: "tlh") == ["ru-RU", "en-US", "uk-UA"])
    }

    @Test("Языки, которых распознаватель не знает, отбрасываются")
    func supportedFilter() {
        #expect(OCRLanguages.languages(forBookLanguage: "ru", supported: ["en-US", "fr-FR"]) == ["en-US"])
        #expect(OCRLanguages.languages(forBookLanguage: "ru", supported: ["ru-RU", "en-US"]) == ["ru-RU", "en-US"])
        #expect(OCRLanguages.languages(forBookLanguage: nil, supported: []).isEmpty)
    }

    // MARK: - Сборка текста

    @Test("Строки одного абзаца склеиваются пробелом, переносы слов — без дефиса")
    func joinsLinesAndHyphens() {
        let page = OCRTextAssembler.assemble([
            Self.line("Она долго шла по ули-", top: 0.10),
            Self.line("це и думала о том, что", top: 0.125),
            Self.line("будет дальше.", top: 0.15, right: 0.4),
        ])
        #expect(page.text == "Она долго шла по улице и думала о том, что будет дальше.")
        #expect(page.lines.count == 3)
        // Диапазон строки — ровно её кусок текста, без убранного дефиса.
        let text = page.text as NSString
        #expect(text.substring(with: NSRange(location: page.lines[0].start, length: page.lines[0].length)) == "Она долго шла по ули")
        #expect(text.substring(with: NSRange(location: page.lines[2].start, length: page.lines[2].length)) == "будет дальше.")
    }

    @Test("Дефис перед заглавной буквой остаётся, пробела нет: составное имя, не перенос")
    func keepsHyphenBeforeCapital() {
        let page = OCRTextAssembler.assemble([
            Self.line("Мы поехали в Санкт-", top: 0.10),
            Self.line("Петербург вместе.", top: 0.125, right: 0.5),
        ])
        #expect(page.text == "Мы поехали в Санкт-Петербург вместе.")
    }

    @Test("Абзацы: красная строка, просвет и короткая последняя строка")
    func paragraphs() {
        let page = OCRTextAssembler.assemble([
            Self.line("Первый абзац начинается здесь и идёт", top: 0.10),
            Self.line("до конца строки, потом кончается.", top: 0.125, right: 0.5),
            // Короткая строка на точке — конец абзаца, следующий начнётся с красной строки.
            Self.line("Второй абзац с красной строкой,", top: 0.15, left: 0.14),
            Self.line("который продолжается.", top: 0.175, right: 0.5),
            // Просвет больше строки.
            Self.line("Третий после просвета", top: 0.25),
        ])
        #expect(page.text == """
        Первый абзац начинается здесь и идёт до конца строки, потом кончается.
        Второй абзац с красной строкой, который продолжается.
        Третий после просвета
        """)
    }

    @Test("Две колонки читаются одна за другой, заголовок через обе — раньше них")
    func twoColumns() {
        var lines = [Self.line("ГЛАВА ПЕРВАЯ", top: 0.05, left: 0.2, right: 0.8)]
        for row in 0..<5 {
            lines.append(Self.line("левая \(row)", top: 0.10 + Double(row) * 0.025, left: 0.08, right: 0.46))
            lines.append(Self.line("правая \(row)", top: 0.10 + Double(row) * 0.025, left: 0.54, right: 0.92))
        }
        // Порядок на входе — как выдал распознаватель, не по чтению.
        let page = OCRTextAssembler.assemble(lines.shuffled())
        #expect(page.text.hasPrefix("ГЛАВА ПЕРВАЯ\nлевая 0 левая 1 левая 2 левая 3 левая 4"))
        #expect(page.text.hasSuffix("правая 0 правая 1 правая 2 правая 3 правая 4"))
    }

    @Test("Пустые строки отбрасываются, рамка переводится в левый верхний угол")
    func boxes() {
        let page = OCRTextAssembler.assemble([
            RecognizedLine(text: "  ", box: CGRect(x: 0.1, y: 0.5, width: 0.1, height: 0.02)),
            RecognizedLine(text: "Строка", box: CGRect(x: 0.1, y: 0.7, width: 0.3, height: 0.02)),
        ], languages: ["ru-RU"])
        #expect(page.text == "Строка")
        #expect(page.languages == ["ru-RU"])
        let line = page.lines[0]
        #expect(abs(line.y - 0.28) < 1e-9)
        #expect(abs(line.x - 0.1) < 1e-9)
        #expect(OCRTextAssembler.assemble([]).isEmpty)
    }

    @Test("Рамки найденного: вхождение задевает только свои строки")
    func matchRects() {
        let page = OCRTextAssembler.assemble([
            Self.line("Наташа вошла в комнату.", top: 0.10),
            Self.line("Потом вышел Пьер.", top: 0.30),
            Self.line("Наташу никто не видел.", top: 0.50),
        ])
        let found = page.rects(matching: "наташ")
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0.count == 1 })
        #expect(abs(found[0][0].minY - 0.10) < 1e-9)
        #expect(abs(found[1][0].minY - 0.50) < 1e-9)
        #expect(page.rects(matching: "  ").isEmpty)
    }

    // MARK: - Кэш

    static func makeStore() -> OCRPageStore {
        OCRPageStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("mbook-ocr-\(UUID().uuidString)"))
    }

    @Test("Страница пишется по хешу и номеру и читается обратно; отпечаток растёт с числом страниц")
    func storeRoundTrip() throws {
        let store = Self.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        #expect(store.page(hash: "abc", index: 0) == nil)
        #expect(store.stamp(hash: "abc") == "")

        let page = OCRPage(text: "Привет, мир", lines: [.init(start: 0, length: 11, x: 0.1, y: 0.2, width: 0.5, height: 0.03)], languages: ["ru-RU"])
        try store.write(page, hash: "abc", index: 3)
        try store.write(OCRPage(text: ""), hash: "abc", index: 5)
        #expect(store.page(hash: "abc", index: 3) == page)
        #expect(store.text(hash: "abc", index: 5) == "")
        #expect(store.donePages(hash: "abc") == [3, 5])
        #expect(store.stamp(hash: "abc") == "+ocr2")
        // Другая книга — другая папка.
        #expect(store.donePages(hash: "other").isEmpty)
        #expect(store.size() > 0)
    }

    @Test("Хеш не выводит за пределы кэша; чужие книги и старые версии вычищаются")
    func pruneAndSafety() throws {
        let store = Self.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        try store.write(OCRPage(text: "a"), hash: "../../escape", index: 0)
        #expect(store.directory(hash: "../../escape").path.hasPrefix(store.root.path))
        try store.write(OCRPage(text: "x"), hash: "keep", index: 0)
        try store.write(OCRPage(text: "y"), hash: "drop", index: 0)
        try FileManager.default.createDirectory(at: store.root.appendingPathComponent("v0/old"), withIntermediateDirectories: true)
        store.prune(keeping: ["keep"])
        #expect(store.doneCount(hash: "keep") == 1)
        #expect(store.doneCount(hash: "drop") == 0)
        #expect(!FileManager.default.fileExists(atPath: store.root.appendingPathComponent("v0").path))
    }

    @Test("Сведения о книге: сколько страниц нужно распознать")
    func meta() throws {
        let store = Self.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        #expect(store.meta(hash: "abc") == nil)
        let meta = OCRPageStore.Meta(pagesNeeded: 40, pageCount: 42, languages: ["ru-RU"])
        try store.writeMeta(meta, hash: "abc")
        #expect(store.meta(hash: "abc") == meta)
        // meta.json — не страница.
        #expect(store.doneCount(hash: "abc") == 0)
    }
}
