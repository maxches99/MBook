import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
import Testing
@testable import MBookOCR

/// Медленный «распознаватель»: у центра есть время его прервать.
final class SlowRecognizer: PageRecognizer, @unchecked Sendable {
    private let inner = FakeRecognizer()
    let delay: TimeInterval
    init(delay: TimeInterval) { self.delay = delay }
    var seen: [Int] { inner.seen }
    func recognize(_ image: CGImage, languages: [String]) throws -> [RecognizedLine] {
        Thread.sleep(forTimeInterval: delay)
        return try inner.recognize(image, languages: languages)
    }
}

final class OpenCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func hit() { lock.withLock { value += 1 } }
}

@MainActor
@Suite("Распознавание: центр очереди", .serialized)
struct OCRCenterTests {
    static func record(_ title: String, hash: String, format: BookFormat = .pdf, language: String? = nil) -> BookRecord {
        var record = BookRecord(title: title, authors: [], format: format, fileName: "book.\(format.rawValue)", fileSize: 1,
                                contentHash: hash, hasCover: false)
        record.language = language
        return record
    }

    struct Rig {
        let center: OCRCenter
        let store: OCRPageStore
        let recognizer: SlowRecognizer
        let opens: OpenCounter
    }

    static func rig(sources: [UUID: FakeScan], books: [BookRecord] = [], delay: TimeInterval = 0, auto: Bool = false) -> Rig {
        let store = OCRTextTests.makeStore()
        let recognizer = SlowRecognizer(delay: delay)
        let opens = OpenCounter()
        let dependencies = OCRCenter.Dependencies(
            books: { books },
            fileURL: { _ in URL(fileURLWithPath: "/dev/null") },
            openSource: { record, _ in
                opens.hit()
                return sources[record.id]
            },
            makeRunner: { store in
                var runner = OCRRunner(recognizer: recognizer, store: store, budget: OCRMemoryBudget(available: { nil }, isCool: { true }))
                runner.waitInterval = .milliseconds(1)
                return runner
            },
            supportedLanguages: { nil },
            store: store
        )
        return Rig(center: OCRCenter(dependencies: dependencies, autoRecognize: auto), store: store, recognizer: recognizer, opens: opens)
    }

    /// Ждём условия, не дольше десяти секунд.
    static func until(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("Осмотр: скан — «доступно», книга с текстом — «не нужно»; повторно файл не открывается")
    func inspect() async {
        let scan = Self.record("Скан", hash: "scan")
        let text = Self.record("Текст", hash: "text")
        let epub = Self.record("Роман", hash: "epub", format: .epub)
        let rig = Self.rig(sources: [scan.id: FakeScan(pages: 30), text.id: FakeScan(pages: 30, native: Set(0..<30))])
        defer { try? FileManager.default.removeItem(at: rig.store.root) }
        rig.center.inspect([scan, text, epub])
        await rig.center.waitForInspection()
        #expect(rig.center.state(for: scan.id) == .available(pages: 30))
        #expect(rig.center.state(for: text.id) == .notNeeded)
        #expect(rig.center.state(for: epub.id) == .unknown)
        #expect(rig.opens.count == 2)

        // Другой запуск приложения: сведения — из кэша, файлы не трогаем.
        let again = OCRCenter(dependencies: .init(openSource: { _, _ in rig.opens.hit(); return nil }, store: rig.store), autoRecognize: false)
        again.inspect([scan, text])
        await again.waitForInspection()
        #expect(again.state(for: scan.id) == .available(pages: 30))
        #expect(again.state(for: text.id) == .notNeeded)
        #expect(rig.opens.count == 2)
    }

    @Test("Состояние по кэшу: начатое — остановлено, дочитанное — готово")
    func stateFromCache() {
        let meta = OCRPageStore.Meta(pagesNeeded: 10, pageCount: 12, languages: [])
        #expect(OCRCenter.state(meta: nil, done: 0) == nil)
        #expect(OCRCenter.state(meta: .init(pagesNeeded: 0, pageCount: 3, languages: []), done: 0) == .notNeeded)
        #expect(OCRCenter.state(meta: meta, done: 0) == .available(pages: 10))
        #expect(OCRCenter.state(meta: meta, done: 4) == .paused(.init(done: 4, total: 10), .user))
        #expect(OCRCenter.state(meta: meta, done: 10) == .done(pages: 10, failed: 0))
        #expect(OCRCenter.State.paused(.init(done: 4, total: 10), .user).fraction == 0.4)
    }

    @Test("Запуск: книга распознаётся целиком, индекс поиска извещается, язык — из метаданных")
    func runsToDone() async {
        let book = Self.record("Скан", hash: "h1", language: "uk")
        let rig = Self.rig(sources: [book.id: FakeScan(pages: 5, native: [2])])
        defer { try? FileManager.default.removeItem(at: rig.store.root) }
        var notified = 0
        rig.center.onTextChanged = { notified += 1 }
        rig.center.start(book)
        #expect(rig.center.state(for: book.id).isActive)
        #expect(await Self.until { rig.center.state(for: book.id) == .done(pages: 4, failed: 0) })
        #expect(rig.store.donePages(hash: "h1") == [0, 1, 3, 4])
        #expect(notified == 1)
        // Язык книги («uk») попал в страницу вместе с английским.
        #expect(rig.store.page(hash: "h1", index: 0)?.languages == ["uk-UA", "en-US"])
    }

    @Test("Фон: работа встаёт, вернулись — продолжается с той же страницы, ни одна не считается дважды")
    func suspendAndResume() async {
        let book = Self.record("Скан", hash: "h2")
        let rig = Self.rig(sources: [book.id: FakeScan(pages: 40)], delay: 0.005)
        defer { try? FileManager.default.removeItem(at: rig.store.root) }
        var notified = 0
        rig.center.onTextChanged = { notified += 1 }
        rig.center.start(book)
        #expect(await Self.until { rig.store.doneCount(hash: "h2") >= 3 })
        rig.center.suspend()
        #expect(await Self.until { if case .paused(_, .background) = rig.center.state(for: book.id) { true } else { false } })
        let stopped = rig.store.doneCount(hash: "h2")
        #expect(stopped > 0 && stopped < 40)
        #expect(notified == 1)

        // В фоне ничего не идёт.
        try? await Task.sleep(for: .milliseconds(80))
        #expect(rig.store.doneCount(hash: "h2") == stopped)

        rig.center.resume()
        #expect(await Self.until { rig.center.state(for: book.id) == .done(pages: 40, failed: 0) })
        #expect(rig.recognizer.seen.count == 40)
        #expect(Set(rig.recognizer.seen).count == 40)
    }

    @Test("«Остановить» — надолго: возвращение из фона не продолжает, кнопка «Продолжить» — продолжает")
    func userPause() async {
        let book = Self.record("Скан", hash: "h3")
        let rig = Self.rig(sources: [book.id: FakeScan(pages: 40)], delay: 0.005)
        defer { try? FileManager.default.removeItem(at: rig.store.root) }
        rig.center.start(book)
        #expect(await Self.until { rig.store.doneCount(hash: "h3") >= 2 })
        rig.center.pause(bookID: book.id)
        #expect(await Self.until { if case .paused(_, .user) = rig.center.state(for: book.id) { true } else { false } })
        let stopped = rig.store.doneCount(hash: "h3")

        rig.center.suspend()
        rig.center.resume()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(rig.store.doneCount(hash: "h3") == stopped)
        if case .paused(_, .user) = rig.center.state(for: book.id) {} else { Issue.record("остановленное не должно продолжаться само") }

        rig.center.start(book)
        #expect(await Self.until { rig.center.state(for: book.id) == .done(pages: 40, failed: 0) })
    }

    @Test("Автоматический режим: сканы с полки встают в очередь сами, книги с текстом — нет")
    func autoMode() async {
        let scan = Self.record("Скан", hash: "s")
        let text = Self.record("Текст", hash: "t")
        let rig = Self.rig(sources: [scan.id: FakeScan(pages: 3), text.id: FakeScan(pages: 3, native: [0, 1, 2])],
                           books: [scan, text], auto: true)
        defer { try? FileManager.default.removeItem(at: rig.store.root) }
        rig.center.libraryChanged()
        #expect(await Self.until { rig.center.state(for: scan.id) == .done(pages: 3, failed: 0) })
        #expect(rig.center.state(for: text.id) == .notNeeded)
        #expect(rig.store.doneCount(hash: "t") == 0)
    }

    @Test("Без автоматического режима сканы ждут кнопки; кэш удалённых книг вычищается")
    func manualModeAndPrune() async {
        let scan = Self.record("Скан", hash: "s")
        let rig = Self.rig(sources: [scan.id: FakeScan(pages: 3)], books: [scan], auto: false)
        defer { try? FileManager.default.removeItem(at: rig.store.root) }
        try? rig.store.write(OCRPage(text: "чужое"), hash: "gone", index: 0)
        rig.center.libraryChanged()
        #expect(await Self.until { rig.center.state(for: scan.id) == .available(pages: 3) })
        #expect(await Self.until { rig.store.doneCount(hash: "gone") == 0 })
        #expect(rig.store.doneCount(hash: "s") == 0)
    }

    @Test("Файл не открылся — ошибка в состоянии, очередь идёт дальше")
    func unopenable() async {
        let broken = Self.record("Битая", hash: "b")
        let fine = Self.record("Целая", hash: "f")
        let rig = Self.rig(sources: [fine.id: FakeScan(pages: 2)])
        defer { try? FileManager.default.removeItem(at: rig.store.root) }
        rig.center.start(broken)
        rig.center.start(fine)
        #expect(await Self.until { rig.center.state(for: fine.id) == .done(pages: 2, failed: 0) })
        if case .failed = rig.center.state(for: broken.id) {} else { Issue.record("ожидали ошибку") }
    }
}
