import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary

@Suite("Тепловая карта книги")
struct HeatmapTests {
    static let book = UUID()
    static let start = Date(timeIntervalSince1970: 1_790_000_000)

    private func span(_ session: ReadingSession, _ bin: Int) -> ReadingSpan? {
        session.spans?.first { $0.bin == bin }
    }

    // MARK: - Запись

    @Test("Время — участку страницы на экране, знаки — участку дочитанной страницы")
    func spansFollowPages() {
        var tracker = ReadingTracker(bookID: Self.book, progression: 0.105, now: Self.start)
        tracker.pageTurned(forward: true, characters: 900, progression: 0.112, at: Self.start + 60)
        tracker.pageTurned(forward: true, characters: 800, progression: 0.121, at: Self.start + 100)
        let session = tracker.session
        #expect(span(session, 10)?.seconds == 60)
        #expect(span(session, 10)?.characters == 900)
        #expect(span(session, 11)?.seconds == 40)
        #expect(span(session, 11)?.characters == 800)
        #expect(span(session, 12) == nil || span(session, 12)?.seconds == 0)
        #expect(session.activeSeconds == 100)
    }

    @Test("Сдвиг не листанием: время до перехода — прежнему месту, раньше дальнего — перечитывание")
    func jumpsAndRereading() {
        var tracker = ReadingTracker(bookID: Self.book, progression: 0.5, furthest: 0.6, now: Self.start)
        // Уже на 50 % — позади дальнего места (60 %): перечитывание.
        tracker.moved(to: 0.2, at: Self.start + 30)
        tracker.pageTurned(forward: false, characters: 0, progression: 0.195, at: Self.start + 50)
        tracker.moved(to: 0.7, at: Self.start + 80)
        tracker.activity(at: Self.start + 100)
        let session = tracker.session
        #expect(span(session, 50)?.seconds == 30)
        #expect(span(session, 50)?.rereadSeconds == 30)
        #expect(span(session, 20)?.seconds == 20)
        #expect(span(session, 20)?.returns == 1)
        #expect(span(session, 19)?.seconds == 30)
        #expect(span(session, 19)?.returns == 1)
        // Дальше самого дальнего места — новое чтение.
        #expect(span(session, 70)?.seconds == 20)
        #expect(span(session, 70)?.rereadSeconds == 0)
        #expect(session.endProgression == 0.7)
    }

    @Test("Участки в файле — компактные массивы; старый файл без них читается")
    func compactAndCompatible() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let span = ReadingSpan(bin: 42, seconds: 61.26, characters: 1500, rereadSeconds: 0, returns: 2)
        let text = String(decoding: try encoder.encode(span), as: UTF8.self)
        #expect(text == "[42,61.3,1500,0,2]")
        #expect(try decoder.decode(ReadingSpan.self, from: Data("[7,12]".utf8)) == ReadingSpan(bin: 7, seconds: 12))

        let old = """
        [{"id":"\(UUID().uuidString)","bookID":"\(Self.book.uuidString)","startedAt":"2026-09-20T10:00:00Z",
          "endedAt":"2026-09-20T10:30:00Z","activeSeconds":1800,"pagesForward":20,"charactersRead":30000,
          "startProgression":0.1,"endProgression":0.2}]
        """
        let sessions = try decoder.decode([ReadingSession].self, from: Data(old.utf8))
        #expect(sessions.first?.spans == nil)

        let fresh = ReadingSession(bookID: Self.book, startedAt: Self.start, activeSeconds: 60, spans: [span])
        let again = try decoder.decode(ReadingSession.self, from: try encoder.encode(fresh))
        #expect(again.spans?.first?.bin == 42)
        #expect(again.spans?.first?.returns == 2)
    }

    // MARK: - Агрегация

    @Test("Старые сессии без участков раскладываются ровно от начала до конца")
    func legacySpread() {
        let session = ReadingSession(bookID: Self.book, startedAt: Self.start, activeSeconds: 400,
                                     charactersRead: 8000, startProgression: 0.10, endProgression: 0.14)
        let map = BookHeatmap.build(sessions: [session], outline: nil)
        for index in 10..<14 {
            #expect(abs(map.cells[index].seconds - 100) < 0.001)
            #expect(abs(map.cells[index].characters - 2000) < 0.001)
        }
        #expect(map.cells[9].seconds == 0)
        #expect(map.cells[14].seconds == 0)
        #expect(map.cells[14].stops == 1)
    }

    @Test("Темп участка — относительно обычного; мало времени — без темпа")
    func relativePace() {
        let session = ReadingSession(
            bookID: Self.book, startedAt: Self.start, activeSeconds: 310, endProgression: 0.3,
            spans: [
                ReadingSpan(bin: 10, seconds: 100, characters: 1000),   // 10 знаков/с — вдвое медленнее
                ReadingSpan(bin: 20, seconds: 200, characters: 4000),   // 20 — как обычно
                ReadingSpan(bin: 30, seconds: 10, characters: 400),     // 10 секунд — не судим
            ]
        )
        let map = BookHeatmap.build(sessions: [session], outline: nil, usualPace: 20)
        #expect(map.cells[10].relativePace == 0.5)
        #expect(map.cells[20].relativePace == 1)
        #expect(map.cells[30].pace == nil)
        // Для цвета — вместе с соседями: у одиночного участка с соседями без чтения — свой темп.
        #expect(map.cells[10].smoothedRelativePace == 0.5)
        let noisy = ReadingSession(bookID: Self.book, startedAt: Self.start, activeSeconds: 90, endProgression: 0.6, spans: [
            ReadingSpan(bin: 50, seconds: 30, characters: 900), ReadingSpan(bin: 51, seconds: 30, characters: 300),
            ReadingSpan(bin: 52, seconds: 30, characters: 600),
        ])
        let smooth = BookHeatmap.build(sessions: [noisy], outline: nil, usualPace: 20)
        #expect(smooth.cells[51].relativePace == 0.5)
        #expect(smooth.cells[51].smoothedRelativePace == 1)
        #expect(map.cells[30].isRead)
        #expect(map.cells[40].isRead == false)
        #expect(BookHeatmap.paceDescription(0.5) == "медленнее обычного на 50 %")
        #expect(BookHeatmap.paceDescription(1.03) == "в обычном темпе")
        #expect(BookHeatmap.paceDescription(1.5) == "быстрее обычного на 50 %")

        // Обычного темпа ещё нет — сравнение со средним по книге.
        let own = BookHeatmap.build(sessions: [session], outline: nil)
        #expect(abs((own.referencePace ?? 0) - 5000.0 / 300) < 0.0001)
    }

    @Test("Где закрывали книгу: конец сессии, но не на последней странице")
    func stops() {
        let sessions = [0.25, 0.253, 0.6, 0.995].map { end in
            ReadingSession(bookID: Self.book, startedAt: Self.start, activeSeconds: 60, endProgression: end)
        }
        let map = BookHeatmap.build(sessions: sessions, outline: nil)
        #expect(map.cells[25].stops == 2)
        #expect(map.cells[60].stops == 1)
        #expect(map.cells[99].stops == 0)
    }

    // MARK: - Главы

    /// Файлы по 100, 300 и 600 знаков; в оглавлении — второй и третий.
    static let outline = BookOutline(
        spineCharacters: [100, 300, 600],
        toc: [
            TOCEntry(title: "Первая", spineIndex: 1, level: 0, children: [
                TOCEntry(title: "Якорь внутри", spineIndex: 1, anchor: "a", level: 1),
            ]),
            TOCEntry(title: "Вторая", spineIndex: 2, level: 0),
        ]
    )

    @Test("Границы глав — по знакам файлов; до первой главы — «Начало»")
    func chapterBounds() {
        let outline = Self.outline
        #expect(outline.chapters.map(\.title) == ["Начало", "Первая", "Вторая"])
        #expect(outline.chapters.map(\.start) == [0, 0.1, 0.4])
        #expect(outline.chapters.map(\.end) == [0.1, 0.4, 1])
        // Начало главы — уже эта глава.
        #expect(outline.chapterIndex(at: 0.4) == 2)
        #expect(outline.chapterIndex(at: 0.399) == 1)
        #expect(outline.progression(spineIndex: 2, offset: 300) == 0.7)
        let locator = outline.locator(at: 0.7)
        #expect(locator.spineIndex == 2)
        #expect(locator.characterOffset == 300)
        #expect(outline.locator(at: 1).spineIndex == 2)
    }

    @Test("Сводка по главам: время по перекрытию, цитаты по файлу, списки")
    func chapterSummaries() {
        // Глава «Первая» — 10–40 %, «Вторая» — 40–100 %.
        let slow = ReadingSession(
            bookID: Self.book, startedAt: Self.start, activeSeconds: 600, endProgression: 0.35,
            spans: (10..<40).map { ReadingSpan(bin: $0, seconds: 20, characters: 200) }  // 10 знаков/с
        )
        let fast = ReadingSession(
            bookID: Self.book, startedAt: Self.start, activeSeconds: 600, endProgression: 0.355,
            spans: (40..<70).map { ReadingSpan(bin: $0, seconds: 20, characters: 600, rereadSeconds: 5) }  // 30 знаков/с
        )
        // Короткая сессия без чтения — только место, где закрыли книгу.
        let glance = ReadingSession(bookID: Self.book, startedAt: Self.start, activeSeconds: 30,
                                    startProgression: 0.5, endProgression: 0.5, spans: [ReadingSpan(bin: 50)])
        var annotations = BookAnnotations()
        annotations.highlights = [
            Highlight(spineIndex: 2, startOffset: 10, endOffset: 20, text: "а"),
            Highlight(spineIndex: 2, startOffset: 500, endOffset: 520, text: "б", note: "мысль"),
            Highlight(spineIndex: 1, startOffset: 0, endOffset: 5, text: "в"),
        ]
        let map = BookHeatmap.build(sessions: [slow, fast, glance], outline: Self.outline,
                                    annotations: annotations, usualPace: 20)
        let first = map.chapters[1], second = map.chapters[2]
        #expect(abs(first.seconds - 600) < 0.001)
        #expect(first.relativePace == 0.5)
        #expect(second.relativePace == 1.5)
        #expect(abs(second.rereadSeconds - 150) < 0.001)
        #expect(first.stops == 2)
        #expect(second.stops == 1)
        #expect(first.topStop == 0.35)
        #expect(second.quotes == 2)
        #expect(second.notes == 1)
        #expect(first.quotes == 1)

        #expect(map.slowestChapters().map(\.title) == ["Первая", "Вторая"])
        #expect(map.stopChapters().first?.title == "Первая")
        #expect(map.quoteChapters().first?.title == "Вторая")
        #expect(map.rereadChapters().map(\.title) == ["Вторая"])
        // Цитата на 90 % книги (400 + 500 знаков из 1000) — точкой на своём участке.
        #expect(map.cells[90].quotes == 1)
        #expect(map.cells[90].notes == 1)
        #expect(map.chapter(at: 0.05)?.title == "Начало")
    }

    @Test("Карта из хранилища: главы, записанные читалкой, и сессии книги")
    func storeHeatmap() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("heatmap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        #expect(await store.heatmap(for: Self.book) == nil)
        await store.saveOutline(Self.outline, for: Self.book)
        await store.record(ReadingSession(bookID: Self.book, startedAt: Self.start, activeSeconds: 120, pagesForward: 3,
                                          endProgression: 0.45, spans: [ReadingSpan(bin: 44, seconds: 120, characters: 2400)]))
        #expect(await store.outline(for: Self.book) == Self.outline)
        let map = await store.heatmap(for: Self.book)
        #expect(map?.cells[44].seconds == 120)
        #expect(map?.chapters.count == 3)
        #expect(map?.chapters[2].stops == 1)
    }
}
