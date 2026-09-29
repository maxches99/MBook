import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing
@testable import MBookOCR

/// Источник страниц без файла: номер страницы зашит в ширину картинки, чтобы
/// «распознаватель» знал, какую страницу ему показали.
final class FakeScan: ScanPageSource, @unchecked Sendable {
    let pageCount: Int
    let native: Set<Int>
    private let lock = NSLock()
    private var _sides: [Int] = []

    init(pages: Int, native: Set<Int> = []) {
        pageCount = pages
        self.native = native
    }

    /// Какой `maxSide` просили при рисовании — по порядку.
    var sides: [Int] { lock.withLock { _sides } }

    func hasNativeText(page: Int) -> Bool { native.contains(page) }

    func renderPage(_ index: Int, maxSide: Int) -> CGImage? {
        lock.withLock { _sides.append(maxSide) }
        let context = CGContext(data: nil, width: index + 1, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        return context?.makeImage()
    }
}

/// «Распознаёт» страницу как «страница N»; по просьбе падает на отдельных страницах и
/// зовёт колбэк после каждой.
final class FakeRecognizer: PageRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var _seen: [Int] = []
    var failing: Set<Int> = []
    var after: (@Sendable (Int) -> Void)?

    struct Failure: Error {}

    var seen: [Int] { lock.withLock { _seen } }

    func recognize(_ image: CGImage, languages: [String]) throws -> [RecognizedLine] {
        let page = image.width - 1
        lock.withLock { _seen.append(page) }
        after?(page)
        if failing.contains(page) { throw Failure() }
        return [RecognizedLine(text: "страница \(page)", box: CGRect(x: 0.1, y: 0.5, width: 0.5, height: 0.02))]
    }
}

@Suite("Распознавание: очередь страниц, память, возобновление", .serialized)
struct OCRRunnerTests {
    static func runner(_ recognizer: FakeRecognizer, store: OCRPageStore, budget: OCRMemoryBudget = OCRMemoryBudget(available: { nil }, isCool: { true })) -> OCRRunner {
        var runner = OCRRunner(recognizer: recognizer, store: store, budget: budget)
        runner.waitInterval = .milliseconds(1)
        runner.waitAttempts = 2
        return runner
    }

    @Test("Страницы с текстовым слоем пропускаются, остальные пишутся в кэш по порядку, прогресс растёт")
    func recognizesOnlyBarePages() async {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let recognizer = FakeRecognizer()
        let source = FakeScan(pages: 6, native: [1, 4])
        let box = ProgressLog()
        let outcome = await Self.runner(recognizer, store: store).run(source: source, hash: "h", languages: ["ru-RU"]) { box.add($0) }
        #expect(outcome == .finished(failed: 0))
        #expect(recognizer.seen == [0, 2, 3, 5])
        #expect(store.donePages(hash: "h") == [0, 2, 3, 5])
        #expect(store.text(hash: "h", index: 3) == "страница 3")
        #expect(store.page(hash: "h", index: 3)?.languages == ["ru-RU"])
        #expect(store.meta(hash: "h") == .init(pagesNeeded: 4, pageCount: 6, languages: ["ru-RU"]))
        let steps = box.values
        #expect(steps.first == OCRRunner.Progress(done: 0, total: 4))
        #expect(steps.last == OCRRunner.Progress(done: 4, total: 4))
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0.done <= $1.done })
    }

    @Test("Остановка между страницами и возобновление: распознанное не считается заново")
    func resumes() async {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let source = FakeScan(pages: 8)
        let first = FakeRecognizer()
        let task = Task { () -> OCRRunner.Outcome in
            // Отменяем изнутри на третьей странице — она доводится до конца.
            let box = TaskBox()
            first.after = { page in if page == 2 { box.cancel() } }
            let inner = Task { await Self.runner(first, store: store).run(source: source, hash: "h", languages: []) }
            box.task = inner
            return await inner.value
        }
        #expect(await task.value == .interrupted)
        #expect(store.donePages(hash: "h") == [0, 1, 2])

        let second = FakeRecognizer()
        let outcome = await Self.runner(second, store: store).run(source: source, hash: "h", languages: [])
        #expect(outcome == .finished(failed: 0))
        #expect(second.seen == [3, 4, 5, 6, 7])
        #expect(store.doneCount(hash: "h") == 8)
    }

    @Test("Страница, которая не распозналась, не пишется и не мешает остальным; в следующий раз — снова")
    func failedPageRetried() async {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let source = FakeScan(pages: 4)
        let broken = FakeRecognizer()
        broken.failing = [2]
        let outcome = await Self.runner(broken, store: store).run(source: source, hash: "h", languages: [])
        #expect(outcome == .finished(failed: 1))
        #expect(store.donePages(hash: "h") == [0, 1, 3])

        let fixed = FakeRecognizer()
        #expect(await Self.runner(fixed, store: store).run(source: source, hash: "h", languages: []) == .finished(failed: 0))
        #expect(fixed.seen == [2])
    }

    @Test("Память: хватает — полный размер, в обрез — меньше, нет — ждём и сдаёмся, ничего не рисуя")
    func memoryBudget() async {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let plenty = OCRMemoryBudget(available: { 1 << 30 }, isCool: { true })
        let tight = OCRMemoryBudget(available: { 200 << 20 }, isCool: { true })
        let starved = OCRMemoryBudget(available: { 20 << 20 }, isCool: { true })
        #expect(plenty.decide() == .full(maxSide: 2400))
        #expect(tight.decide() == .reduced(maxSide: 1500))
        #expect(starved.decide() == .wait)
        #expect(OCRMemoryBudget(available: { nil }, isCool: { true }).decide() == .full(maxSide: 2400))
        // Устройство перегрелось — как нехватка памяти.
        #expect(OCRMemoryBudget(available: { 1 << 30 }, isCool: { false }).decide() == .wait)

        let source = FakeScan(pages: 2)
        let recognizer = FakeRecognizer()
        #expect(await Self.runner(recognizer, store: store, budget: tight).run(source: source, hash: "a", languages: []) == .finished(failed: 0))
        #expect(source.sides == [1500, 1500])

        let hungrySource = FakeScan(pages: 2)
        let hungry = FakeRecognizer()
        #expect(await Self.runner(hungry, store: store, budget: starved).run(source: hungrySource, hash: "b", languages: []) == .lowMemory)
        #expect(hungrySource.sides.isEmpty)
        #expect(hungry.seen.isEmpty)
        #expect(store.donePages(hash: "b").isEmpty)
    }

    @Test("Память освободилась пока ждали — работа идёт дальше")
    func memoryReturns() async {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let calls = Counter()
        let budget = OCRMemoryBudget(available: { calls.next() < 2 ? 10 << 20 : 1 << 30 }, isCool: { true })
        let recognizer = FakeRecognizer()
        let outcome = await Self.runner(recognizer, store: store, budget: budget).run(source: FakeScan(pages: 2), hash: "h", languages: [])
        #expect(outcome == .finished(failed: 0))
        #expect(recognizer.seen == [0, 1])
    }

    @Test("Скан или книга с текстом: по пробным страницам")
    func detector() {
        #expect(ScanDetector.samplePages(count: 0).isEmpty)
        #expect(ScanDetector.samplePages(count: 3) == [0, 1, 2])
        #expect(ScanDetector.samplePages(count: 100) == [0, 14, 28, 42, 56, 70, 84, 99])
        #expect(ScanDetector.isScan(FakeScan(pages: 40)))
        #expect(!ScanDetector.isScan(FakeScan(pages: 40, native: Set(0..<40))))
        // Половина проб без текста (обложка и вкладки) — ещё скан; меньше — книга с текстом.
        #expect(!ScanDetector.isScan(FakeScan(pages: 10, native: Set(2..<10))))
        #expect(!ScanDetector.isScan(FakeScan(pages: 0)))
        #expect(ScanDetector.pagesNeedingOCR(FakeScan(pages: 5, native: [1, 3])) == [0, 2, 4])
    }

    // MARK: - Настоящие страницы

    /// Строка текста — картинкой в оттенках серого (растр, не текстовый слой).
    static func textImage(_ text: String, size: CGSize = CGSize(width: 1200, height: 400), fontSize: CGFloat = 72) -> CGImage {
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        draw(text, in: context, at: CGPoint(x: 40, y: size.height / 2), fontSize: fontSize)
        return context.makeImage()!
    }

    static func draw(_ text: String, in context: CGContext, at point: CGPoint, fontSize: CGFloat) {
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        context.setFillColor(gray: 0, alpha: 1)
        context.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
    }

    /// PDF на одну страницу: картинка-скан без текстового слоя или настоящий текст.
    static func pdf(image: CGImage? = nil, text: String? = nil) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 600, height: 300)
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        if let image { context.draw(image, in: box) }
        if let text { draw(text, in: context, at: CGPoint(x: 20, y: 150), fontSize: 36) }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    @Test("PDF: у скана-картинки текстового слоя нет, у настоящего текста есть; страница рисуется в заданный размер")
    func pdfSource() throws {
        let scan = try #require(PDFScanSource(data: Self.pdf(image: Self.textImage("Hello scan"))))
        #expect(scan.pageCount == 1)
        #expect(!scan.hasNativeText(page: 0))
        let text = try #require(PDFScanSource(data: Self.pdf(text: "Hello native text")))
        #expect(text.hasNativeText(page: 0))

        let image = try #require(scan.renderPage(0, maxSide: 900))
        #expect(image.width == 900)
        #expect(image.height == 450)
        #expect(image.bitsPerPixel == 8)
        #expect(scan.renderPage(5, maxSide: 900) == nil)
        #expect(PDFScanSource(data: Data("не pdf".utf8)) == nil)
    }

    @Test("Vision на настоящей странице скана: русский и английский (MBOOK_OCR_TESTS=1)", .enabled(if: ProcessInfo.processInfo.environment["MBOOK_OCR_TESTS"] == "1"))
    func visionEndToEnd() async throws {
        let supported = VisionPageRecognizer.supportedLanguages()
        #expect(supported.contains("ru-RU"))

        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let image = Self.textImage("Наташа вошла в комнату. Hello world")
        let source = try #require(PDFScanSource(data: Self.pdf(image: image)))
        let languages = OCRLanguages.languages(forBookLanguage: "ru", supported: supported)
        let outcome = await OCRRunner(store: store).run(source: source, hash: "real", languages: languages)
        #expect(outcome == .finished(failed: 0))
        let text = try #require(store.text(hash: "real", index: 0))
        #expect(text.localizedCaseInsensitiveContains("наташа"))
        #expect(text.localizedCaseInsensitiveContains("комнату"))
        #expect(text.localizedCaseInsensitiveContains("hello"))
        let page = try #require(store.page(hash: "real", index: 0))
        #expect(!page.rects(matching: "комнату").isEmpty)
    }
}

/// Значения прогресса из `@Sendable`-колбэка.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [OCRRunner.Progress] = []
    var values: [OCRRunner.Progress] { lock.withLock { _values } }
    func add(_ value: OCRRunner.Progress) { lock.withLock { _values.append(value) } }
}

final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _task: Task<OCRRunner.Outcome, Never>?
    private var cancelled = false
    var task: Task<OCRRunner.Outcome, Never>? {
        get { lock.withLock { _task } }
        set { lock.withLock { _task = newValue; if cancelled { newValue?.cancel() } } }
    }
    func cancel() { lock.withLock { cancelled = true; _task?.cancel() } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}
