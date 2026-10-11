import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Прочтения и «Я при прошлом чтении»")
struct ReadingPassTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    static let book = UUID()

    /// День 2025 года по Москве: `day` — номер дня от 1 января, `hour` — час.
    static func day(_ day: Int, hour: Int = 20) -> Date {
        calendar.date(from: DateComponents(year: 2025, month: 1, day: day, hour: hour))!
    }

    /// Сессия: с `from` до `to` доли книги, `minutes` минут, ровный темп 10 знаков в секунду.
    static func session(
        _ day: Int, from: Double, to: Double, minutes: Double = 30, hour: Int = 20, id: UUID = UUID(), spans: [ReadingSpan]? = nil
    ) -> ReadingSession {
        let start = Self.day(day, hour: hour)
        return ReadingSession(
            id: id, bookID: book, startedAt: start, endedAt: start.addingTimeInterval(minutes * 60),
            activeSeconds: minutes * 60, pagesForward: 20, charactersRead: Int(minutes * 60 * 10),
            startProgression: from, endProgression: to, spans: spans
        )
    }

    static func highlight(_ day: Int, spine: Int = 0, start: Int, end: Int, note: String? = nil) -> Highlight {
        Highlight(spineIndex: spine, startOffset: start, endOffset: end, text: "цитата \(start)", note: note,
                  createdAt: Self.day(day, hour: 21))
    }

    // MARK: - Откуда берутся прочтения

    @Test("Одно чтение — одно прочтение; дочитали и начали сначала — второе")
    func inferRestart() {
        let first = [
            Self.session(1, from: 0, to: 0.4),
            Self.session(2, from: 0.4, to: 0.99),
        ]
        #expect(ReadingPasses.resolve(stored: nil, sessions: first, finishedAt: nil).count == 1)

        let restart = UUID()
        let all = first + [
            Self.session(40, from: 0, to: 0.08, id: restart),
            Self.session(41, from: 0.08, to: 0.2),
        ]
        let passes = ReadingPasses.resolve(stored: nil, sessions: all, finishedAt: nil)
        #expect(passes.count == 2)
        #expect(passes[0].finishedAt == first[1].endedAt)
        #expect(passes[1].startedAt == Self.day(40))
        // id выведенного прочтения — id его первой сессии: тот же на каждом вызове.
        #expect(passes[1].id == restart)
        #expect(ReadingPasses.resolve(stored: nil, sessions: all.reversed(), finishedAt: nil) == passes)
    }

    @Test("Заглянуть в начало дочитанной книги — не перечитывание")
    func peekIsNotRestart() {
        let sessions = [
            Self.session(1, from: 0, to: 0.99),
            Self.session(10, from: 0.0, to: 0.03, minutes: 5),
            // Прыжок к любимой главе посреди книги — тоже не чтение подряд от начала.
            Self.session(11, from: 0.6, to: 0.7),
        ]
        #expect(ReadingPasses.resolve(stored: nil, sessions: sessions, finishedAt: nil).count == 1)
    }

    @Test("Отметка «прочитано» без чтения до конца тоже закрывает прочтение")
    func manualFinish() {
        let sessions = [
            Self.session(1, from: 0, to: 0.8),
            Self.session(30, from: 0, to: 0.15),
        ]
        #expect(ReadingPasses.resolve(stored: nil, sessions: sessions, finishedAt: nil).count == 1)
        let passes = ReadingPasses.resolve(stored: nil, sessions: sessions, finishedAt: Self.day(2))
        #expect(passes.count == 2)
        #expect(passes[0].finishedAt == Self.day(2))
    }

    @Test("Прочтения до MBook: история и отметка раньше первой сессии — спереди, без повторов")
    func outsidePasses() {
        let sessions = [Self.session(100, from: 0, to: 0.5)]
        // Goodreads: дочитана в 1-й день; отметка того же дня — то же прочтение; ещё одно — на 50-й.
        let passes = ReadingPasses.resolve(
            stored: nil, sessions: sessions, finishedAt: Self.day(1, hour: 10), otherFinishes: [Self.day(1), Self.day(50)]
        )
        #expect(passes.count == 3)
        #expect(passes[0].isOutside && passes[1].isOutside)
        #expect(passes[1].finishedAt == Self.day(50))
        #expect(passes[2].startedAt == Self.day(100))
        // Чтение здесь относится к прочтению здесь, а не к прочтению до MBook.
        #expect(ReadingPasses.index(of: Self.day(100, hour: 21), in: passes) == 2)
        #expect(ReadingPasses.index(of: Self.day(60), in: passes) == 2)
        // История с датой внутри чтения здесь — то же прочтение, не новое.
        #expect(ReadingPasses.resolve(stored: nil, sessions: sessions, finishedAt: nil, otherFinishes: [Self.day(100, hour: 23)]).count == 1)
    }

    @Test("Без сессий: одно прочтение, с отметкой — прочтение до MBook с датой")
    func noSessions() {
        let empty = ReadingPasses.resolve(stored: nil, sessions: [], finishedAt: nil)
        #expect(empty.count == 1)
        #expect(empty[0].startedAt == nil && empty[0].finishedAt == nil)
        let marked = ReadingPasses.resolve(stored: nil, sessions: [], finishedAt: Self.day(5))
        #expect(marked.count == 1)
        #expect(marked[0].finishedAt == Self.day(5))
        #expect(ReadingPasses.finishDate(of: 0, in: marked, sessions: [], recordFinishedAt: Self.day(5)) == Self.day(5))
    }

    @Test("Сохранённые прочтения важнее выведенных: после отказа чтение с начала не делится")
    func storedWins() {
        let sessions = [Self.session(1, from: 0, to: 0.99), Self.session(30, from: 0, to: 0.2)]
        #expect(ReadingPasses.resolve(stored: nil, sessions: sessions, finishedAt: nil).count == 2)
        let frozen = [ReadingPass(id: sessions[0].id, startedAt: Self.day(1))]
        #expect(ReadingPasses.resolve(stored: frozen, sessions: sessions, finishedAt: nil).count == 1)
    }

    // MARK: - Что к какому прочтению

    @Test("Сессии, цитаты и закладки — к прочтению по дате; словарик не трогается")
    func split() {
        let passes = [ReadingPass(startedAt: Self.day(1), finishedAt: Self.day(10)), ReadingPass(startedAt: Self.day(30))]
        let sessions = [Self.session(1, from: 0, to: 0.5), Self.session(5, from: 0.5, to: 1), Self.session(31, from: 0, to: 0.1)]
        #expect(ReadingPasses.sessions(sessions, pass: 0, in: passes).count == 2)
        #expect(ReadingPasses.sessions(sessions, pass: 1, in: passes).count == 1)
        let notes = BookAnnotations(
            bookmarks: [Bookmark(spineIndex: 0, characterOffset: 5, preview: "", createdAt: Self.day(31))],
            highlights: [Self.highlight(2, start: 0, end: 10), Self.highlight(32, start: 0, end: 10)],
            words: [VocabularyWord(term: "слово", context: "", spineIndex: 0, characterOffset: 0, createdAt: Self.day(2))]
        )
        let then = ReadingPasses.annotations(notes, pass: 0, in: passes)
        #expect(then.highlights.count == 1 && then.bookmarks.isEmpty)
        #expect(then.words.count == 1)
        let now = ReadingPasses.annotations(notes, pass: 1, in: passes)
        #expect(now.highlights.count == 1 && now.bookmarks.count == 1)
        // До первого начала — к первому прочтению здесь.
        #expect(ReadingPasses.index(of: Self.day(0), in: passes) == 0)
    }

    // MARK: - Слияние

    @Test("Слияние копий: объединение, одинаковые id — одно прочтение, одновременный старт — одно")
    func merge() {
        let first = ReadingPass(id: UUID(), startedAt: Self.day(1))
        var closedOnPhone = first
        closedOnPhone.finishedAt = Self.day(10)
        let phoneReread = ReadingPass(startedAt: Self.day(30, hour: 19))
        let macReread = ReadingPass(startedAt: Self.day(30, hour: 23))
        let phone = [closedOnPhone, phoneReread]
        let mac = [first, macReread]

        let merged = ReadingPasses.merged(phone, mac)
        #expect(merged.count == 2)
        #expect(merged[0].finishedAt == Self.day(10))
        #expect(merged[1].id == phoneReread.id, "раннее из двух одновременных")
        #expect(ReadingPasses.merged(mac, phone) == merged, "порядок не важен")
        #expect(ReadingPasses.merged(merged, mac) == merged, "повтор ничего не меняет")

        // Дочитали и начали снова в тот же вечер — два прочтения.
        let evening = [ReadingPass(startedAt: Self.day(5, hour: 10), finishedAt: Self.day(5, hour: 15)),
                       ReadingPass(startedAt: Self.day(5, hour: 16))]
        #expect(ReadingPasses.normalized(evening).count == 2)
    }

    // MARK: - Перечитывание

    @Test("Начать перечитывание: у прежнего — конец, с первой сессии от начала после него")
    func startNew() {
        let sessions = [Self.session(1, from: 0, to: 0.99), Self.session(20, from: 0.0, to: 0.06)]
        let current = ReadingPasses.resolve(stored: nil, sessions: sessions, finishedAt: nil)
        #expect(current.count == 1)
        let date = ReadingPasses.restartDate(passes: current, sessions: sessions, recordFinishedAt: nil, now: Self.day(25))
        #expect(date == Self.day(20), "прочитанное до нажатия — уже новое прочтение")
        let next = ReadingPasses.startingNew(from: current, sessions: sessions, recordFinishedAt: nil, at: date)
        #expect(next.count == 2)
        #expect(next[0].finishedAt == sessions[0].endedAt)
        #expect(next[1].startedAt == Self.day(20))
        // Не дочитана ни отметкой, ни сессией — конец прежнего — сам момент перечитывания.
        let unread = ReadingPasses.startingNew(from: [ReadingPass(startedAt: Self.day(1))], sessions: [], recordFinishedAt: nil,
                                               at: Self.day(9))
        #expect(unread[0].finishedAt == Self.day(9))
    }

    @Test("Предложить перечитывание: дочитана, читатель в начале, отказа на это прочтение нет")
    func offer() {
        #expect(ReadingPasses.shouldOffer(currentFinished: true, progression: 0.01, passCount: 1, declinedPass: nil))
        #expect(!ReadingPasses.shouldOffer(currentFinished: true, progression: 0.5, passCount: 1, declinedPass: nil))
        #expect(!ReadingPasses.shouldOffer(currentFinished: false, progression: 0, passCount: 1, declinedPass: nil))
        #expect(!ReadingPasses.shouldOffer(currentFinished: true, progression: 0, passCount: 1, declinedPass: 1))
        // Отказались в прошлый раз, а теперь дочитали уже второе прочтение — снова спрашиваем.
        #expect(ReadingPasses.shouldOffer(currentFinished: true, progression: 0, passCount: 2, declinedPass: 1))
    }

    // MARK: - Отметки на полях

    @Test("Застрял: перерыв от трёх дней — отметка там, где закрыли книгу")
    func pauses() {
        let outline = BookOutline(spineCharacters: [1000], toc: [])
        let sessions = [
            Self.session(1, from: 0, to: 0.3),
            Self.session(2, from: 0.3, to: 0.35),  // через день — не перерыв
            Self.session(7, from: 0.35, to: 0.6),
        ]
        let marks = PastReading.marks(sessions: sessions, annotations: BookAnnotations(), outline: outline,
                                      usualPace: 10, calendar: Self.calendar)
        let paused = marks.filter { if case .paused = $0.kind { true } else { false } }
        #expect(paused.count == 1)
        #expect(paused.first?.kind == .paused(days: 5))
        #expect(paused.first?.offset == 350)
        #expect(paused.first?.title == "Здесь вы остановились на 5 дн.")
        #expect(paused.first?.glyph == "‖")
    }

    @Test("Быстро: участок вдвое быстрее обычного — одна отметка в его начале")
    func fastRun() {
        // Обычный темп — 10 знаков в секунду; 20–29 % прочитаны со скоростью 20.
        let normal = (0..<20).map { ReadingSpan(bin: $0, seconds: 60, characters: 600) }
        let fast = (20..<30).map { ReadingSpan(bin: $0, seconds: 30, characters: 600) }
        let session = Self.session(1, from: 0, to: 0.3, spans: normal + fast)
        let runs = PastReading.paceRuns([session], usualPace: 10)
        #expect(runs.count == 1)
        #expect(abs((runs.first?.progression ?? 0) - 0.2) < 1e-9)
        #expect(abs((runs.first?.ratio ?? 0) - 2) < 1e-9)
        let marks = PastReading.marks(sessions: [session], annotations: BookAnnotations(),
                                      outline: BookOutline(spineCharacters: [10_000], toc: []), usualPace: 10)
        #expect(marks.map(\.title) == ["Здесь вы читали вдвое быстрее обычного"])
        // Медленно — тоже отметка, своим знаком.
        let slow = (0..<10).map { ReadingSpan(bin: $0, seconds: 120, characters: 600) }
        let slowMarks = PastReading.marks(sessions: [Self.session(1, from: 0, to: 0.1, spans: slow)], annotations: BookAnnotations(),
                                          outline: BookOutline(spineCharacters: [10_000], toc: []), usualPace: 10)
        #expect(slowMarks.first?.title == "Здесь вы читали вдвое медленнее обычного")
        #expect(slowMarks.first?.glyph == "«")
    }

    @Test("Темп словами")
    func paceWords() {
        #expect(PastReading.paceText(1.5) == "в полтора раза быстрее обычного")
        #expect(PastReading.paceText(2.1) == "вдвое быстрее обычного")
        #expect(PastReading.paceText(3) == "втрое быстрее обычного")
        #expect(PastReading.paceText(4.2) == "в 4 раз быстрее обычного")
        #expect(PastReading.paceText(0.5) == "вдвое медленнее обычного")
    }

    @Test("Заметки и закладки того времени — с датой; без карты глав — только они")
    func notesMarks() {
        let notes = BookAnnotations(
            bookmarks: [Bookmark(spineIndex: 1, characterOffset: 40, preview: "", createdAt: Self.day(3)),
                        Bookmark(spineIndex: 0, characterOffset: 10, preview: "", note: "вернуться", createdAt: Self.day(4))],
            highlights: [Self.highlight(2, start: 5, end: 20, note: "Важно!"), Self.highlight(2, start: 30, end: 40)]
        )
        let sessions = [Self.session(1, from: 0, to: 0.3), Self.session(9, from: 0.3, to: 0.6)]
        let marks = PastReading.marks(sessions: sessions, annotations: notes, outline: nil, usualPace: 10)
        #expect(marks.map(\.title) == ["Важно!", "вернуться", "Здесь была закладка"])
        #expect(marks.first?.caption.hasPrefix("Заметка · ") == true)
        #expect(marks.map(\.id) == [0, 1, 2])
    }

    @Test("Слой: отметки — из прошлого прочтения, приглушённые цитаты — все прежние")
    func layer() {
        let passes = [ReadingPass(startedAt: Self.day(1), finishedAt: Self.day(5)),
                      ReadingPass(startedAt: Self.day(10), finishedAt: Self.day(15)),
                      ReadingPass(startedAt: Self.day(30))]
        let old = Self.highlight(2, start: 0, end: 5, note: "первое")
        let previous = Self.highlight(11, start: 10, end: 15, note: "второе")
        let now = Self.highlight(31, start: 20, end: 25, note: "сейчас")
        let layer = PastReading.layer(
            passes: passes, sessions: [], annotations: BookAnnotations(highlights: [old, previous, now]),
            outline: nil, usualPace: nil
        )
        #expect(layer?.passNumber == 2)
        #expect(layer?.highlightIDs == [old.id, previous.id])
        #expect(layer?.marks.map(\.title) == ["второе"])
        #expect(PastReading.layer(passes: [passes[0]], sessions: [], annotations: BookAnnotations(), outline: nil, usualPace: nil) == nil)
    }

    // MARK: - Сравнение

    @Test("Сравнение: время, дни, темп, общие и разные цитаты, где темп изменился")
    func comparison() {
        let passes = [ReadingPass(startedAt: Self.day(1), finishedAt: Self.day(9)), ReadingPass(startedAt: Self.day(40))]
        // Тогда — ровно 10 знаков в секунду за три вечера; сейчас — первую половину вдвое быстрее.
        func spans(_ bins: Range<Int>, seconds: Double) -> [ReadingSpan] {
            bins.map { ReadingSpan(bin: $0, seconds: seconds, characters: 600) }
        }
        let then = [
            Self.session(1, from: 0, to: 0.5, minutes: 50, spans: spans(0..<50, seconds: 60)),
            Self.session(5, from: 0.5, to: 0.9, minutes: 40, spans: spans(50..<90, seconds: 60)),
            Self.session(9, from: 0.9, to: 1, minutes: 10, spans: spans(90..<100, seconds: 60)),
        ]
        let now = [
            Self.session(40, from: 0, to: 0.5, minutes: 25, spans: spans(0..<50, seconds: 30)),
            Self.session(41, from: 0.5, to: 0.6, minutes: 10, spans: spans(50..<60, seconds: 60)),
        ]
        let notes = BookAnnotations(highlights: [
            Self.highlight(1, start: 0, end: 50), Self.highlight(5, start: 100, end: 150),
            Self.highlight(40, start: 20, end: 70), Self.highlight(41, start: 300, end: 320),
        ])
        let c = ReadingPassComparison.make(
            passes: passes, then: 0, now: 1, sessions: then + now, annotations: notes,
            outline: BookOutline(spineCharacters: [10_000], toc: []), usualPace: 10, recordFinishedAt: nil, calendar: Self.calendar
        )
        #expect(c.then.number == 1 && c.now.number == 2)
        #expect(c.then.seconds == 6000)
        #expect(c.then.readingDays == 3)
        #expect(c.then.calendarDays == 9)
        #expect(c.now.readingDays == 2)
        #expect(abs((c.then.pace ?? 0) - 10) < 1e-9)
        #expect(c.now.pace.map { $0 > 15 } == true)
        #expect(c.paceLine?.hasPrefix("Сейчас вы читаете быстрее") == true)
        #expect(c.common.count == 1)
        #expect(c.onlyThen.count == 1 && c.onlyThen.first?.startOffset == 100)
        #expect(c.onlyNow.count == 1 && c.onlyNow.first?.startOffset == 300)
        // Без глав — десятые доли книги: первые пять — вдвое быстрее, шестая — как была.
        #expect(c.paceChanges.count == 4)
        #expect(c.paceChanges.allSatisfy { abs($0.ratio - 2) < 1e-9 })
        #expect(c.paceChanges.first?.start == 0)
        #expect(c.paceChanges.first?.text == "сейчас быстрее в 2,0 раза" || c.paceChanges.first?.text == "сейчас быстрее в 2.0 раза")
    }

    // MARK: - Хранилище и синхронизация

    static func makeStore() async throws -> (LibraryStore, BookRecord, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("passes-\(UUID().uuidString)")
        let store = LibraryStore(root: root)
        guard case .imported(let book) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            throw CocoaError(.fileReadUnknown)
        }
        return (store, book, root)
    }

    @Test("Хранилище: перечитывание переносит «прочитано» в прошлое прочтение, место — в начало")
    func storeReread() async throws {
        let (store, book, root) = try await Self.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date().addingTimeInterval(-30 * 86400)
        await store.record(ReadingSession(bookID: book.id, startedAt: start, endedAt: start.addingTimeInterval(3600),
                                          activeSeconds: 3600, pagesForward: 50, charactersRead: 30_000,
                                          startProgression: 0, endProgression: 1))
        await store.updateProgress(bookID: book.id, locator: ReadingLocator(spineIndex: 2, characterOffset: 100, progression: 1))
        await store.setFinished(bookID: book.id, rating: 5, review: nil)
        let finished = await store.book(id: book.id)?.finishedAt
        #expect(finished != nil)
        #expect(await store.readingPasses(for: book.id).count == 1)
        #expect(await store.book(id: book.id)?.readingPasses == nil, "без перечитывания ничего не пишется")

        let passes = await store.startRereading(bookID: book.id)
        #expect(passes.count == 2)
        #expect(abs((passes[0].finishedAt ?? .distantPast).timeIntervalSince(finished ?? .distantFuture)) < 1)
        let fresh = await store.book(id: book.id)
        #expect(fresh?.finishedAt == nil)
        #expect(fresh?.rating == 5, "оценка остаётся")
        #expect(fresh?.progression == 0)
        #expect(fresh?.locator == .start)
        #expect(fresh?.readingPassesUpdatedAt != nil)
        // С диска — те же прочтения.
        #expect(await LibraryStore(root: root).readingPasses(for: book.id) == passes)

        let summaries = await store.readingPassSummaries(bookID: book.id)
        #expect(summaries.map(\.number) == [1, 2])
        #expect(summaries[0].seconds == 3600)
        #expect(summaries[1].isCurrent)
        // Карта книги — прошлого прочтения, пока нынешнее не начато.
        #expect(await store.heatmap(for: book.id) != nil)
        // Итоги года: дочитанное раньше остаётся дочитанным.
        let record = try #require(fresh)
        #expect(YearRecap.finishDates(record, sessions: await store.readingSessions()).count == 1)
    }

    @Test("«Не сейчас»: прочтения записываются, выведенное дальше не пересчитывается")
    func storeKeep() async throws {
        let (store, book, root) = try await Self.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date().addingTimeInterval(-30 * 86400)
        await store.record(ReadingSession(bookID: book.id, startedAt: start, endedAt: start.addingTimeInterval(3600),
                                          activeSeconds: 3600, pagesForward: 50, charactersRead: 30_000,
                                          startProgression: 0, endProgression: 1))
        await store.keepReadingPasses(bookID: book.id)
        #expect(await store.book(id: book.id)?.readingPasses?.count == 1)
        let later = Date().addingTimeInterval(-86400)
        await store.record(ReadingSession(bookID: book.id, startedAt: later, endedAt: later.addingTimeInterval(1800),
                                          activeSeconds: 1800, pagesForward: 30, charactersRead: 10_000,
                                          startProgression: 0, endProgression: 0.3))
        #expect(await store.readingPasses(for: book.id).count == 1)
    }

    @Test("Синхронизация: перечитывание переезжает, одновременное — одно, старые копии читаются")
    func sync() async throws {
        let pair = try await SyncTests.Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        await pair.phone.setFinished(bookID: pair.phoneBook.id, rating: nil, review: nil)
        await pair.phone.startRereading(bookID: pair.phoneBook.id)
        _ = await pair.phoneEngine.syncAll()
        _ = await pair.macEngine.syncAll()
        let onMac = await pair.mac.readingPasses(for: pair.macBook.id)
        #expect(onMac.count == 2)
        #expect(onMac == (await pair.phone.readingPasses(for: pair.phoneBook.id)))
        #expect(await pair.mac.book(id: pair.macBook.id)?.finishedAt == nil, "книга и на Mac снова «читаю»")

        // Вторая пара: iPhone и Mac нажали «Начать перечитывание» в один вечер, не видя
        // друг друга, — после синхронизации прочтение одно.
        let other = try await SyncTests.Pair.make()
        defer { try? FileManager.default.removeItem(at: other.root) }
        await other.phone.setFinished(bookID: other.phoneBook.id, rating: nil, review: nil)
        _ = await other.phoneEngine.syncAll()
        _ = await other.macEngine.syncAll()
        await other.phone.startRereading(bookID: other.phoneBook.id)
        await other.mac.startRereading(bookID: other.macBook.id, at: Date().addingTimeInterval(3600))
        _ = await other.phoneEngine.syncAll()
        _ = await other.macEngine.syncAll()
        _ = await other.phoneEngine.syncAll()
        let phonePasses = await other.phone.readingPasses(for: other.phoneBook.id)
        #expect(phonePasses.count == 2)
        #expect(phonePasses == (await other.mac.readingPasses(for: other.macBook.id)))

        // Копия старой версии без поля прочтений читается.
        let json = #"{"bookHash":"h","title":"","deviceID":"x","deviceName":"","annotations":{}}"#
        let old = try JSONDecoder().decode(BookSyncState.self, from: Data(json.utf8))
        #expect(old.passes == nil)
        #expect(SyncMerge.passes(local: nil, remote: [old]) == nil)
    }

    @Test("Запись книги без полей прочтений читается; итоги года считают оба раза")
    func recordCompatibility() throws {
        var record = BookRecord(title: "Книга", authors: [], format: .epub, fileName: "a.epub", fileSize: 1, contentHash: "h", hasCover: false)
        let data = try JSONEncoder().encode(record)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "readingPasses")
        let decoded = try JSONDecoder().decode(BookRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.readingPasses == nil)

        // Дочитали в 2025-м, перечитали и дочитали снова в 2026-м — книга в итогах обоих лет.
        record.readingPasses = [ReadingPass(startedAt: Self.day(1), finishedAt: Self.day(30)), ReadingPass(startedAt: Self.day(400))]
        record.finishedAt = Self.day(420)
        let dates = YearRecap.finishDates(record, sessions: [])
        #expect(dates == [Self.day(30), Self.day(420)])
        #expect(YearRecap.finishedCount(year: 2025, books: [record], sessions: [], history: [], calendar: Self.calendar) == 1)
        #expect(YearRecap.finishedCount(year: 2026, books: [record], sessions: [], history: [], calendar: Self.calendar) == 1)
    }
}
