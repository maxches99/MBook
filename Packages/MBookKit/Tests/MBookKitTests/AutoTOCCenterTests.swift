import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookOCR
@testable import MBookSync

@Suite("Оглавление по тексту: фон, хранение у книги, резервная копия", .serialized)
@MainActor
struct AutoTOCCenterTests {
    static func waitIdle(_ center: AutoTOCCenter, _ id: UUID) async {
        for _ in 0..<400 {
            if !center.isBusy(id) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    static func importPDF(_ store: LibraryStore, root: URL, data: Data) async throws -> BookRecord {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("книга-\(UUID().uuidString).pdf")
        try data.write(to: file)
        guard case .imported(let record) = try await store.importBook(from: file) else { throw CocoaError(.fileReadUnknown) }
        return record
    }

    @Test("Распознаётся только то, что просили: начало и конец книги")
    func runnerSubset() async {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let recognizer = FakeRecognizer()
        let source = FakeScan(pages: 60, native: [1])
        let probe = AutoTOCPages.probePages(pageCount: 60, missing: (0..<60).filter { $0 != 1 }, front: 4, back: 2)
        #expect(probe == [0, 2, 3, 58, 59])
        let outcome = await OCRRunnerTests.runner(recognizer, store: store).run(source: source, hash: "h", languages: [], only: Set(probe))
        #expect(outcome == .finished(failed: 0))
        #expect(recognizer.seen == probe)
        // Мета — по всей книге: распознавание целиком потом продолжит с недостающих.
        #expect(store.meta(hash: "h")?.pagesNeeded == 59)
        #expect(store.doneCount(hash: "h") == 5)
    }

    @Test("PDF с текстом: оглавление собирается само, лежит у книги, правки переживают пересборку и копию")
    func storedEditedAndBackedUp() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("autotoc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let ocr = OCRPageStore(root: base.appendingPathComponent("ocr"))
        let center = AutoTOCCenter(dependencies: .init(store: ocr, isRecognizing: { _ in false }))
        let library = LibraryStore(root: base.appendingPathComponent("a/MBook"))
        let spec = AutoTOCPDF.Spec(chapters: 5, pagesPerChapter: 4, insertAfter: 1)
        let data = AutoTOCPDF.data(spec)
        let record = try await Self.importPDF(library, root: base.appendingPathComponent("in"), data: data)

        center.prepare(record, library: library)
        await Self.waitIdle(center, record.id)
        let toc = try #require(center.toc(for: record.id))
        #expect(toc.source == .contents)
        #expect(toc.entries.map(\.page) == AutoTOCPDF.layout(spec).map(\.file))
        #expect(!center.canCollect(record.id))  // пустая обложка — не повод распознавать
        #expect(await library.autoTOC(for: record.id)?.entries == toc.entries)

        // Правки — в файл рядом с книгой.
        center.rename(toc.entries[0].id, to: "Начало", bookID: record.id, library: library)
        center.remove(toc.entries[1].id, bookID: record.id, library: library)
        center.add(title: "Вклейка", page: 11, pageCount: toc.pageCount, bookID: record.id, library: library)
        try? await Task.sleep(for: .milliseconds(50))
        let saved = try #require(await library.autoTOC(for: record.id))
        #expect(saved.entries.map(\.title).prefix(2) == ["Начало", "Вклейка"])

        // Пересборка не теряет правок.
        center.rebuild(record, library: library)
        await Self.waitIdle(center, record.id)
        #expect(center.toc(for: record.id)?.entries.map(\.title).prefix(2) == ["Начало", "Вклейка"])
        #expect(center.toc(for: record.id)?.entries.count == 5)

        // Открыли снова, текста не прибавилось — не пересобирается.
        let other = AutoTOCCenter(dependencies: .init(store: ocr, isRecognizing: { _ in false }))
        other.prepare(record, library: library)
        await Self.waitIdle(other, record.id)
        #expect(other.toc(for: record.id)?.entries.map(\.title).first == "Начало")

        // Файл — в плане резервной копии, «Объединить» переносит его к той же книге.
        let items = BackupPlan.items(root: library.directory, records: await library.books(), includesBooks: true)
        #expect(items.contains { $0.path.hasSuffix("/\(AutoTOC.fileName)") })
        let backup = base.appendingPathComponent("copy.mbookbackup")
        try await BackupWriter.create(at: backup, library: library, profile: nil,
                                      options: BackupOptions(includesBooks: true, appVersion: "1.0",
                                                             device: SyncDevice(id: "a", name: "A"), settings: nil))
        let target = LibraryStore(root: base.appendingPathComponent("b/MBook"))
        let mine = try await Self.importPDF(target, root: base.appendingPathComponent("in2"), data: data)
        _ = try await BackupRestore.merge(from: try BackupFile.open(backup), library: target, profile: nil, device: SyncDevice(id: "b", name: "B"))
        #expect(await target.autoTOC(for: mine.id)?.entries.map(\.title).first == "Начало")
    }

    @Test("Скан без распознанного: «Собрать оглавление» распознаёт начало и проверочные страницы")
    func scanCollect() async throws {
        // Распознаватель отдаёт строки страницы из заранее известного текста книги.
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("autotoc-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let ocr = OCRPageStore(root: base.appendingPathComponent("ocr"))
        let pages = AutoTOCBuilderTests.book()
        let recognizer = ScriptedRecognizer(pages: pages)
        let center = AutoTOCCenter(dependencies: .init(store: ocr, makeRunner: { store in
            var runner = OCRRunner(recognizer: recognizer, store: store, budget: OCRMemoryBudget(available: { nil }, isCool: { true }))
            runner.waitInterval = .milliseconds(1)
            return runner
        }, supportedLanguages: { ["ru-RU"] }, isRecognizing: { _ in false }))
        let library = LibraryStore(root: base.appendingPathComponent("lib/MBook"))
        let record = try await Self.importPDF(library, root: base.appendingPathComponent("in"), data: ScriptedRecognizer.blankPDF(pages: pages.count))

        center.prepare(record, library: library)
        await Self.waitIdle(center, record.id)
        #expect(center.toc(for: record.id)?.entries.isEmpty != false)
        #expect(center.canCollect(record.id))

        center.collect(record, library: library)
        await Self.waitIdle(center, record.id)
        let toc = try #require(center.toc(for: record.id))
        #expect(toc.source == .contents)
        #expect(toc.entries.map(\.page) == [7, 16, 30, 37])
        #expect(toc.entries.allSatisfy { $0.verified })
        // Распознана не вся книга: начало, конец и окрестности пунктов.
        #expect(ocr.doneCount(hash: record.contentHash) < pages.count)
        #expect(recognizer.seenCount < pages.count)
    }
}

/// «Распознаватель» скана: по ширине картинки знает страницу (у пустого PDF ширина
/// страницы — её номер) и отдаёт строки этой страницы из синтетической книги.
final class ScriptedRecognizer: PageRecognizer, @unchecked Sendable {
    let pages: [ReflowPage]
    private let lock = NSLock()
    private var seen: Set<Int> = []

    init(pages: [ReflowPage]) {
        self.pages = pages
    }

    var seenCount: Int { lock.withLock { seen.count } }

    /// Пустой PDF: у каждой страницы ширина 100 + номер — так распознаватель узнаёт страницу.
    static func blankPDF(pages: Int) -> Data {
        let output = NSMutableData()
        let consumer = CGDataConsumer(data: output)!
        var box = CGRect(x: 0, y: 0, width: 100, height: 1000)
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        for index in 0..<pages {
            var page = CGRect(x: 0, y: 0, width: 100 + index, height: 1000)
            let info = [kCGPDFContextMediaBox as String: Data(bytes: &page, count: MemoryLayout<CGRect>.size)] as CFDictionary
            context.beginPDFPage(info)
            context.endPDFPage()
        }
        context.closePDF()
        return output as Data
    }

    func recognize(_ image: CGImage, languages: [String]) throws -> [RecognizedLine] {
        // Картинка — в масштабе: номер страницы по отношению ширины к высоте.
        let aspect = Double(image.width) / Double(image.height)
        let index = Int((aspect * 1000).rounded()) - 100
        guard let page = pages.first(where: { $0.index == index }) else { return [] }
        lock.withLock { _ = seen.insert(index) }
        let width = page.size.width, height = page.size.height
        return page.lines.map { line -> RecognizedLine in
            // Рамки Vision — от левого нижнего угла.
            let box = CGRect(x: line.rect.minX / width, y: 1 - line.rect.maxY / height,
                             width: line.rect.width / width, height: line.rect.height / height)
            return RecognizedLine(text: line.text, box: box)
        }
    }
}
