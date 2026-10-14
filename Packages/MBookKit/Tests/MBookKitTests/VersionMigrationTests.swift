import Foundation
import MBookDomain
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookReader

@Suite("Что изменилось: обновление книги на полке", .serialized)
struct VersionMigrationTests {
    static func fb2(_ chapters: [(String, [String])]) -> Data {
        let sections = chapters.map { title, paragraphs in
            "<section><title><p>\(title)</p></title>" + paragraphs.map { "<p>\($0)</p>" }.joined() + "</section>"
        }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0"><description><title-info>
        <book-title>Фанфик</book-title><author><first-name>Анна</first-name><last-name>Автор</last-name></author><lang>ru</lang>
        </title-info></description><body>\(sections)</body></FictionBook>
        """.utf8)
    }

    static func p(_ n: Int) -> String { VersionDiffTests.paragraph(n) }

    @Test("Обновление по ссылке: цитата в удалённом абзаце помечена, остальное — по выравниванию, сводка у книги")
    func updateByFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vmig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("lib"))
        let v1 = root.appendingPathComponent("v1.fb2")
        try Self.fb2([("Глава 1", [Self.p(1), Self.p(2), Self.p(3)]), ("Глава 2", [Self.p(4), Self.p(5)])]).write(to: v1)
        guard case .imported(let record) = try await store.importBook(from: v1, announce: false) else { throw BookError.corrupted("v1") }

        let search = BookSearchService(document: try await store.open(record), settings: ReaderSettings())
        let firstRaw: String = await search.chapterText(at: 0)
        let first = firstRaw as NSString
        let secondRaw: String = await search.chapterText(at: 1)
        let second = secondRaw as NSString
        let keptRange = NSRange(location: first.range(of: Self.p(2)).location + 40, length: 30)
        let lostRange = NSRange(location: first.range(of: Self.p(3)).location + 10, length: 30)
        let kept = Highlight(spineIndex: 0, startOffset: keptRange.location, endOffset: NSMaxRange(keptRange), text: first.substring(with: keptRange))
        let lost = Highlight(spineIndex: 0, startOffset: lostRange.location, endOffset: NSMaxRange(lostRange), text: first.substring(with: lostRange))
        let placeOffset = second.range(of: Self.p(4)).location + 15
        let markOffset = second.range(of: Self.p(5)).location
        try await store.save(BookAnnotations(bookmarks: [Bookmark(spineIndex: 1, characterOffset: markOffset, preview: "…")],
                                             highlights: [kept, lost]), for: record.id)
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: 1, characterOffset: placeOffset, progression: 0.6))

        // Новая версия: в начало второго абзаца вставили слово, третий удалили, перед
        // второй главой — новая глава.
        let v2 = root.appendingPathComponent("v2.fb2")
        try Self.fb2([("Глава 1", [Self.p(1), "Вдруг " + Self.p(2)]), ("Интерлюдия", [Self.p(90), Self.p(91)]),
                      ("Глава 2", [Self.p(4), Self.p(5)])]).write(to: v2)
        let outcome = try await VersionMigration.update(bookID: record.id, with: v2, store: store)
        #expect(outcome.moved.removedHighlights == 1)
        #expect(outcome.moved.highlights == 1)
        #expect(outcome.placeKept)

        let updated = try #require(await store.book(id: record.id))
        let fresh = BookSearchService(document: try await store.open(updated), settings: ReaderSettings())
        let newFirstRaw: String = await fresh.chapterText(at: 0)
        let newFirst = newFirstRaw as NSString
        let newThirdRaw: String = await fresh.chapterText(at: 2)
        let newThird = newThirdRaw as NSString
        let notes = await store.annotations(for: record.id)
        let movedKept = try #require(notes.highlights.first { $0.id == kept.id })
        #expect(movedKept.versionNote == nil)
        #expect(newFirst.substring(with: NSRange(location: movedKept.startOffset, length: movedKept.endOffset - movedKept.startOffset))
                == kept.text.trimmingCharacters(in: .whitespaces), "пробелы по краям цитаты не её текст")
        let movedLost = try #require(notes.highlights.first { $0.id == lost.id })
        #expect(movedLost.versionNote == .removed)
        #expect(movedLost.text == lost.text, "прежний текст цитаты сохранён")
        let locator = try #require(updated.locator)
        #expect(locator.spineIndex == 2)
        #expect(newThird.substring(with: NSRange(location: locator.characterOffset, length: 20)) == second.substring(with: NSRange(location: placeOffset, length: 20)))
        #expect(notes.bookmarks.first?.spineIndex == 2)
        #expect(notes.bookmarks.first?.characterOffset == newThird.range(of: Self.p(5)).location)

        let changes = try #require(await store.versionChanges(for: record.id))
        #expect(changes.diff.stats.addedChapters == 1)
        #expect(changes.diff.stats.deletedParagraphs == 1)
        #expect(changes.diff.stats.modifiedParagraphs == 1)
        #expect(changes.diff.oldHash == record.contentHash)

        // Читалка: остановки по порядку книги, полосы — у изменённых абзацев главы.
        let reader = await VersionChangesReader(store: store, bookID: record.id, load: false)
        await reader.set(changes.diff)
        let stops = await reader.stops
        #expect(stops.map(\.spine) == [0, 0, 1])
        #expect(stops.last?.index == -1, "новая глава — одна остановка")
        let bars = await reader.makeBars(spine: 0) { $0 }
        #expect(Set(bars.map(\.kind)) == [.changed, .deleted])
        await MainActor.run { reader.showsMarks = false }
        #expect(await reader.makeBars(spine: 0) { $0 }.isEmpty)
        await MainActor.run { reader.showsMarks = true }
    }
}
