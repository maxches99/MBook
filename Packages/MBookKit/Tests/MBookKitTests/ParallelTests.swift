import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookReader

@Suite("Параллельное чтение")
struct ParallelTests {
    @Test("Глав поровну — та же глава и доля; иначе — доля всей книги по знакам")
    func mapping() {
        let same = ParallelMapping.map(spine: 2, fraction: 0.5, source: [100, 100, 100], target: [120, 130, 90])
        #expect(same.spine == 2 && same.fraction == 0.5)

        // В переводе предисловие отдельной главой: середина второй главы
        // оригинала (150 из 300) — середина книги, то есть 150 из 300 знаков
        // перевода: 30 + 90 позади, треть третьей главы.
        let shifted = ParallelMapping.map(spine: 1, fraction: 0.5, source: [100, 100, 100], target: [30, 90, 90, 90])
        #expect(shifted.spine == 2)
        #expect(abs(shifted.fraction - 1.0 / 3) < 0.01)
        #expect(ParallelMapping.map(spine: 0, fraction: 1, source: [10], target: []).spine == 0)
    }

    @Test("Связь взаимная, новая пара разбивает старую")
    func pairing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        var ids: [UUID] = []
        for name in ["fb2-utf8.fb2", "fb2-poetry.fb2", "fb2-notes.fb2"] {
            guard case .imported(let record) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent(name)) else { continue }
            ids.append(record.id)
        }
        try #require(ids.count == 3)
        await store.pair(bookID: ids[0], with: ids[1])
        #expect(await store.book(id: ids[0])?.pairedBookID == ids[1])
        #expect(await store.book(id: ids[1])?.pairedBookID == ids[0])
        await store.pair(bookID: ids[0], with: ids[2])
        #expect(await store.book(id: ids[1])?.pairedBookID == nil, "прежняя пара распалась")
        #expect(await store.book(id: ids[2])?.pairedBookID == ids[0])
        await store.pair(bookID: ids[2], with: nil)
        #expect(await store.book(id: ids[0])?.pairedBookID == nil)
    }

    @Test("Панель находит главу и абзац второй книги, сдвиг подправляет")
    @MainActor
    func follow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("par-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(let paired) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("не импортировалась")
            return
        }
        let reader = ParallelReader(store: store, pairedID: paired.id)
        let sizes = try await store.open(paired).spine.map(\.characterCount)
        await reader.follow(spine: 0, fraction: 0, sourceSizes: sizes)
        #expect(!reader.paragraphs.isEmpty)
        #expect(reader.focus == 0)
        await reader.follow(spine: 0, fraction: 0.99, sourceSizes: sizes)
        #expect(reader.focus == reader.paragraphs.count - 1)
        reader.shift(by: -1)
        #expect(reader.focus == reader.paragraphs.count - 2)
    }
}
