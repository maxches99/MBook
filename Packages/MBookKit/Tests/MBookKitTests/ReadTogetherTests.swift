import CoreGraphics
import Foundation
import MBookDomain
import MBookFormatFB2
import MBookLibrary
@testable import MBookReader
import MBookTypeset
import Testing

@Suite("Читать вместе: протокол, слияние, книга, страница (ADR-100)")
struct ReadTogetherTests {
    static let anna = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    static let boris = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
    static let vera = UUID(uuidString: "00000000-0000-0000-0000-00000000000C")!

    func place(_ spine: Int, _ offset: Int, progression: Double = 0.1, exact: Bool = true) -> ReadTogetherPlace {
        ReadTogetherPlace(locator: ReadingLocator(spineIndex: spine, characterOffset: offset, progression: progression), exact: exact)
    }

    /// Сообщение туда и обратно через JSON — так, как оно ходит по сети.
    func wire(_ message: ReadTogetherMessage) throws -> ReadTogetherMessage {
        try #require(ReadTogetherMessage.decode(try message.encoded()))
    }

    // MARK: - Протокол

    @Test("Все виды сообщений проходят через JSON без потерь")
    func roundTrip() throws {
        var state = ReadTogetherState(me: Self.anna)
        let highlight = ReadTogetherHighlight(author: Self.anna, spineIndex: 2, start: 10, end: 40, text: "долгая дорога домой", exact: true)
        let messages = [
            state.hello(name: "Анна", availability: .same),
            state.move(to: place(2, 120)),
            state.setLeader(Self.anna),
            state.share(highlight),
            state.unshare(highlight.id),
            state.point(ReadTogetherPointer(kind: .reading, spineIndex: 2, start: 120, end: 180, exact: true)),
            state.point(nil),
            state.requestFile(),
            state.snapshot,
        ]
        for message in messages {
            #expect(try wire(message) == message)
        }
    }

    @Test("Неизвестный вид — разбирается, но не применяется; сообщение новее нашей версии — тоже")
    func unknownAndNewer() throws {
        let future = #"{"v":2,"sender":"\#(Self.boris.uuidString)","kind":"cursor","data":{"x":1}}"#
        let decoded = try #require(ReadTogetherMessage.decode(Data(future.utf8)))
        #expect(decoded.body == .unknown("cursor"))
        #expect(!decoded.isApplicable)

        // Известный вид, но требует версию 2: поля могли сменить смысл — не применяем.
        let incompatible = #"{"v":2,"min":2,"sender":"\#(Self.boris.uuidString)","kind":"leader","data":{"weird":true}}"#
        let skipped = try #require(ReadTogetherMessage.decode(Data(incompatible.utf8)))
        #expect(!skipped.isApplicable)

        var state = ReadTogetherState(me: Self.anna)
        #expect(state.apply(decoded).isEmpty)
        #expect(state.apply(skipped).isEmpty)
        #expect(state.leader == nil)
    }

    @Test("Новая версия добавила поля и значения — старая читает то, что знает")
    func forwardCompatibleFields() throws {
        let json = """
        {"v":3,"sender":"\(Self.boris.uuidString)","kind":"hello","extra":"x",
         "data":{"value":{"name":"Борис","availability":"partial","hasLeft":false,"avatar":"b.png"},
                 "stamp":{"clock":4,"author":"\(Self.boris.uuidString)"}}}
        """
        let message = try #require(ReadTogetherMessage.decode(Data(json.utf8)))
        guard case .hello(let hello) = message.body else { Issue.record("не hello"); return }
        #expect(hello.value.name == "Борис")
        // Незнакомое значение наличия — «книги нет»: безопаснее, чем гадать.
        #expect(hello.value.availability == .missing)
        #expect(message.isApplicable)
    }

    @Test("Испорченное сообщение — nil, а не падение")
    func garbage() {
        #expect(ReadTogetherMessage.decode(Data("не json".utf8)) == nil)
        #expect(ReadTogetherMessage.decode(Data(#"{"v":1,"kind":"place"}"#.utf8)) == nil)
        #expect(ReadTogetherMessage.decode(Data(#"{"v":1,"sender":"\#(Self.anna.uuidString)","kind":"place","data":7}"#.utf8)) == nil)
    }

    @Test("Длинное выделение режется до предела сообщения")
    func highlightTextLimit() {
        let long = String(repeating: "слово ", count: 500)
        let highlight = ReadTogetherHighlight(author: Self.anna, spineIndex: 0, start: 0, end: 3000, text: long, exact: true)
        #expect(highlight.text.count == ReadTogetherHighlight.textLimit)
    }

    // MARK: - Слияние

    @Test("Место: побеждает больший счётчик, а не тот, кто пришёл последним")
    func placeLastWriterWins() throws {
        var anna = ReadTogetherState(me: Self.anna)
        let lead = anna.setLeader(Self.anna)
        let first = anna.move(to: place(0, 100))
        let second = anna.move(to: place(0, 900))

        var boris = ReadTogetherState(me: Self.boris)
        boris.apply(try wire(lead))
        #expect(boris.apply(try wire(second)).contains(.place))
        // Старое место пришло позже нового — не откатывает.
        #expect(boris.apply(try wire(first)).isEmpty)
        #expect(boris.leaderPlace()?.locator.characterOffset == 900)
        // Повтор того же — ничего не меняет.
        #expect(boris.apply(try wire(second)).isEmpty)
    }

    @Test("Место нового ведущего, пришедшее раньше передачи ведущего, не теряется")
    func placeBeforeLeaderChange() throws {
        var anna = ReadTogetherState(me: Self.anna)
        var boris = ReadTogetherState(me: Self.boris)
        var vera = ReadTogetherState(me: Self.vera)
        let lead = anna.setLeader(Self.anna)
        boris.apply(lead)
        vera.apply(lead)
        // Анна передаёт ведущего Борису; Борис узнаёт и шлёт своё место.
        let pass = anna.setLeader(Self.boris)
        boris.apply(pass)
        let borisPlace = boris.move(to: place(3, 42))
        // У Веры место Бориса приходит раньше передачи.
        vera.apply(borisPlace)
        #expect(vera.leaderID() == Self.anna)
        vera.apply(pass)
        #expect(vera.leaderID() == Self.boris)
        #expect(vera.leaderPlace() == place(3, 42))
    }

    @Test("Свои действия после чужих получают больший счётчик — «Вести мне» побеждает старое назначение")
    func lamportClock() throws {
        var anna = ReadTogetherState(me: Self.anna)
        var boris = ReadTogetherState(me: Self.boris)
        for spine in 0..<5 { boris.apply(anna.move(to: place(spine, 0))) }
        let annaLeads = anna.setLeader(Self.anna)
        boris.apply(annaLeads)
        let borisTakes = boris.setLeader(Self.boris)
        guard case .leader(let taken) = borisTakes.body, case .leader(let old) = annaLeads.body else {
            Issue.record("не leader")
            return
        }
        #expect(taken.stamp > old.stamp)
        anna.apply(borisTakes)
        #expect(anna.leaderID() == Self.boris)
        #expect(boris.isLeader())
    }

    @Test("Ведущий вышел — ведёт участник с наименьшим id, у всех одинаково")
    func leaderLeft() throws {
        var anna = ReadTogetherState(me: Self.anna)
        var boris = ReadTogetherState(me: Self.boris)
        var vera = ReadTogetherState(me: Self.vera)
        let lead = vera.setLeader(Self.vera)
        anna.apply(lead)
        boris.apply(lead)
        let active: Set = [Self.anna, Self.boris]
        #expect(anna.leaderID(active: active) == Self.anna)
        #expect(boris.leaderID(active: active) == Self.anna)
        #expect(anna.isLeader(active: active))

        // Ушла сама («Выйти») — то же и без списка присутствующих, по тем, кто представился.
        boris.apply(anna.hello(name: "Анна", availability: .same))
        anna.apply(boris.hello(name: "Борис", availability: .same))
        let bye = vera.leave()
        anna.apply(bye)
        boris.apply(bye)
        #expect(boris.leaderID() == Self.anna)
        #expect(boris.others.keys.contains(Self.vera) == false)
    }

    @Test("Ведущий ещё не представился — назначенному верим")
    func leaderWithoutHello() {
        var boris = ReadTogetherState(me: Self.boris)
        var anna = ReadTogetherState(me: Self.anna)
        boris.apply(anna.setLeader(Self.anna))
        #expect(boris.leaderID() == Self.anna)
        #expect(!boris.isLeader())
    }

    @Test("Удалённое выделение не воскресает, в каком бы порядке ни пришло")
    func removeWins() throws {
        var anna = ReadTogetherState(me: Self.anna)
        let highlight = ReadTogetherHighlight(author: Self.anna, spineIndex: 1, start: 5, end: 25, text: "фраза", exact: true)
        let add = anna.share(highlight)
        let remove = anna.unshare(highlight.id)

        var inOrder = ReadTogetherState(me: Self.boris)
        inOrder.apply(add)
        #expect(inOrder.visibleHighlights.map(\.id) == [highlight.id])
        inOrder.apply(remove)

        var reversed = ReadTogetherState(me: Self.boris)
        reversed.apply(remove)
        reversed.apply(add)
        reversed.apply(add)

        #expect(inOrder.visibleHighlights.isEmpty)
        #expect(reversed.visibleHighlights.isEmpty)
    }

    @Test("Сообщения в любом порядке и с повторами — одно и то же состояние у всех")
    func convergence() throws {
        var anna = ReadTogetherState(me: Self.anna)
        var boris = ReadTogetherState(me: Self.boris)
        var log: [ReadTogetherMessage] = []
        log.append(anna.hello(name: "Анна", availability: .same))
        log.append(boris.hello(name: "Борис", availability: .similar))
        log.append(anna.setLeader(Self.anna))
        log.append(anna.move(to: place(0, 10)))
        let shared = ReadTogetherHighlight(author: Self.boris, spineIndex: 0, start: 1, end: 9, text: "раз", exact: false)
        log.append(boris.share(shared))
        log.append(anna.move(to: place(0, 700)))
        log.append(boris.point(ReadTogetherPointer(kind: .here, spineIndex: 0, start: 30, end: 60, exact: false)))
        let gone = ReadTogetherHighlight(author: Self.anna, spineIndex: 0, start: 50, end: 70, text: "два", exact: true)
        log.append(anna.share(gone))
        log.append(anna.unshare(gone.id))
        log.append(boris.setLeader(Self.boris))
        log.append(boris.move(to: place(1, 5)))

        func replay(_ order: [ReadTogetherMessage]) -> ReadTogetherState {
            var vera = ReadTogetherState(me: Self.vera)
            for message in order { vera.apply(message) }
            return vera
        }
        let straight = replay(log)
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            let shuffled = (log + log.prefix(4)).shuffled(using: &generator)
            let other = replay(shuffled)
            #expect(other.leaderID() == straight.leaderID())
            #expect(other.leaderPlace() == straight.leaderPlace())
            #expect(other.visibleHighlights == straight.visibleHighlights)
            #expect(other.currentPointer == straight.currentPointer)
            #expect(other.others == straight.others)
        }
        #expect(straight.leaderID() == Self.boris)
        #expect(straight.leaderPlace() == place(1, 5))
        #expect(straight.visibleHighlights.map(\.id) == [shared.id])
    }

    @Test("Снимок новичку даёт то же, что вся история; повторный снимок ничего не меняет")
    func snapshotForNewcomer() throws {
        var anna = ReadTogetherState(me: Self.anna)
        var boris = ReadTogetherState(me: Self.boris)
        boris.apply(anna.hello(name: "Анна", availability: .same))
        boris.apply(anna.setLeader(Self.anna))
        boris.apply(anna.move(to: place(4, 400)))
        let highlight = ReadTogetherHighlight(author: Self.boris, spineIndex: 4, start: 410, end: 450, text: "вот", exact: true)
        anna.apply(boris.share(highlight))
        let removed = ReadTogetherHighlight(author: Self.boris, spineIndex: 4, start: 1, end: 2, text: "x", exact: true)
        anna.apply(boris.share(removed))
        anna.apply(boris.unshare(removed.id))

        var vera = ReadTogetherState(me: Self.vera)
        let snapshot = try wire(boris.snapshot)
        #expect(!vera.apply(snapshot).isEmpty)
        #expect(vera.leaderID() == Self.anna)
        #expect(vera.leaderPlace() == place(4, 400))
        #expect(vera.visibleHighlights.map(\.id) == [highlight.id])
        #expect(vera.others[Self.anna]?.name == "Анна")
        #expect(vera.apply(snapshot).isEmpty)
        // Позже пришедшее добавление удалённого — не воскрешает.
        vera.apply(ReadTogetherMessage(sender: Self.boris, body: .highlight(removed)))
        #expect(vera.visibleHighlights.count == 1)
    }

    @Test("Своё эхо пропускается; про себя знаем лучше чужой копии")
    func ownEcho() throws {
        var anna = ReadTogetherState(me: Self.anna)
        let hello = anna.hello(name: "Анна", availability: .same)
        #expect(anna.apply(hello).isEmpty)
        // Чужой снимок со старым «приветом» Анны не меняет её запись о себе.
        var boris = ReadTogetherState(me: Self.boris)
        boris.apply(hello)
        _ = anna.hello(name: "Аня", availability: .same)
        anna.apply(boris.snapshot)
        #expect(anna.participants[Self.anna]?.value.name == "Аня")
    }

    @Test("Цвета участников разные и одинаковые у всех")
    func colors() {
        var anna = ReadTogetherState(me: Self.anna)
        var boris = ReadTogetherState(me: Self.boris)
        boris.apply(anna.hello(name: nil, availability: .same))
        anna.apply(boris.hello(name: nil, availability: .same))
        #expect(anna.colorIndex(of: Self.anna) != anna.colorIndex(of: Self.boris))
        #expect(anna.colorIndex(of: Self.anna) == boris.colorIndex(of: Self.anna))
        #expect(anna.colorIndex(of: Self.boris) == boris.colorIndex(of: Self.boris))
    }

    @Test("Просьба о файле запоминается один раз и снимается")
    func fileRequest() {
        var anna = ReadTogetherState(me: Self.anna)
        let boris = ReadTogetherState(me: Self.boris)
        #expect(anna.apply(boris.requestFile()) == .fileRequest)
        #expect(anna.apply(boris.requestFile()).isEmpty)
        #expect(anna.fileRequests == [Self.boris])
        anna.dismissFileRequest(from: Self.boris)
        #expect(anna.fileRequests.isEmpty)
    }

    // MARK: - Книга

    func record(_ title: String, _ authors: [String], hash: String, format: BookFormat = .epub, size: Int = 1000) -> BookRecord {
        BookRecord(id: UUID(), title: title, authors: authors, format: format, fileName: "book.\(format.rawValue)",
                   fileSize: size, contentHash: hash, hasCover: false)
    }

    @Test("Книга: сначала по хешу, потом по названию и автору, ближайшая редакция")
    func matching() {
        let book = ReadTogetherBook(contentHash: "h1", title: "Мастер и Маргарита", authors: ["Михаил Булгаков"], format: "epub", fileSize: 2000)
        let same = record("Мастер и Маргарита (иллюстр.)", [], hash: "h1")
        let fb2 = record("Мастер и Маргарита", ["Булгаков, Михаил"], hash: "h2", format: .fb2, size: 2000)
        let epub = record("мастер и маргарита", ["Булгаков Михаил Афанасьевич"], hash: "h3", format: .epub, size: 5000)
        let other = record("Собачье сердце", ["Михаил Булгаков"], hash: "h4")

        #expect(ReadTogetherMatch.find(book, in: [other, fb2, same]) == .same(same))
        #expect(ReadTogetherMatch.find(book, in: [other, fb2, epub]) == .similar(epub))
        #expect(ReadTogetherMatch.find(book, in: [other, fb2]) == .similar(fb2))
        #expect(ReadTogetherMatch.find(book, in: [other]) == .missing)
        #expect(ReadTogetherMatch.find(book, in: []).availability == .missing)
    }

    @Test("Комикс, скан и аудиокнига вместе не читаются: ни по хешу, ни по названию")
    func matchingSkipsFixedLayout() {
        let book = ReadTogetherBook(contentHash: "h1", title: "Saga", authors: ["Brian K. Vaughan"], format: "epub", fileSize: 10)
        let comic = record("Saga", ["Brian K. Vaughan"], hash: "h1", format: .cbz)
        let audio = record("Saga", ["Brian K. Vaughan"], hash: "h9", format: .audio)
        #expect(ReadTogetherMatch.find(book, in: [comic, audio]) == .missing)
    }

    @Test("Файл отдаём, если формат открытый и размер разумный")
    func filePolicy() {
        #expect(ReadTogetherFilePolicy.verdict(for: record("A", [], hash: "a", format: .fb2, size: 3_000_000)) == .allowed)
        #expect(ReadTogetherFilePolicy.verdict(for: record("A", [], hash: "a", format: .epub, size: 200_000_000)) == .tooLarge)
        #expect(ReadTogetherFilePolicy.verdict(for: record("A", [], hash: "a", format: .pdf)) == .unsupported)
        #expect(ReadTogetherFilePolicy.verdict(for: record("A", [], hash: "a", format: .audio)) == .unsupported)
    }

    // MARK: - Страница по месту

    @Test("Шаг ведомого: место на экране — стоять; нет — к знаку; другая редакция — к доле")
    func followStep() {
        let screen = ReadTogetherPaging.Screen(spineIndex: 2, start: 1000, end: 1800, startProgression: 0.30, endProgression: 0.32)
        #expect(ReadTogetherPaging.step(for: place(2, 1200), mine: .same, screen: screen) == .stay)
        #expect(ReadTogetherPaging.step(for: place(2, 1800), mine: .same, screen: screen) == .reveal(spineIndex: 2, offset: 1800))
        #expect(ReadTogetherPaging.step(for: place(3, 0), mine: .same, screen: screen) == .reveal(spineIndex: 3, offset: 0))
        #expect(ReadTogetherPaging.step(for: place(3, 0), mine: .same, screen: nil) == .reveal(spineIndex: 3, offset: 0))
        // Другая редакция у ведомого или у ведущего — по доле книги.
        #expect(ReadTogetherPaging.step(for: place(9, 9, progression: 0.31), mine: .similar, screen: screen) == .stay)
        #expect(ReadTogetherPaging.step(for: place(9, 9, progression: 0.5), mine: .similar, screen: screen) == .progression(0.5))
        #expect(ReadTogetherPaging.step(for: place(2, 1200, progression: 0.5, exact: false), mine: .same, screen: screen) == .progression(0.5))
        // Книги нет — листать нечего.
        #expect(ReadTogetherPaging.step(for: place(2, 1200), mine: .missing, screen: screen) == .stay)
        #expect(ReadTogetherPaging.showsMark(for: place(2, 1200), mine: .same))
        #expect(!ReadTogetherPaging.showsMark(for: place(2, 1200), mine: .similar))
        #expect(!ReadTogetherPaging.showsMark(for: place(2, 1200, exact: false), mine: .same))
    }

    static func book() throws -> FB2Document {
        let sections = (0..<2).map { index in
            let paragraphs = (0..<60).map {
                "<p>Chapter \(index), paragraph \($0). The rain had not stopped for a week. Nobody knew where the boats had gone.</p>"
            }
            return "<section id=\"s\(index)\"><title><p>Chapter \(index)</p></title>\(paragraphs.joined())</section>"
        }.joined()
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Together</book-title><lang>en</lang></title-info></description>
        <body>\(sections)</body></FictionBook>
        """
        return try FB2Document(data: Data(fb2.utf8))
    }

    @MainActor
    func reader(width: CGFloat, height: CGFloat, fontSize: Double = 18) async throws -> ReaderViewModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("together-\(UUID().uuidString)")
        let record = BookRecord(title: "Together", authors: [], language: "en", format: .fb2, fileName: "t.fb2",
                                fileSize: 0, contentHash: "together", hasCover: false,
                                locator: ReadingLocator(spineIndex: 0, characterOffset: 0))
        var settings = ReaderSettings()
        settings.fontSize = fontSize
        let model = ReaderViewModel(record: record, document: try Self.book(), store: LibraryStore(root: root), settings: settings)
        await model.prepare(columnSize: CGSize(width: width, height: height))
        try #require(model.chapter != nil)
        return model
    }

    @Test("Разные экраны: у ведомого — своя страница, на которой начало страницы ведущего")
    @MainActor
    func pageForLocator() async throws {
        let leader = try await reader(width: 300, height: 420, fontSize: 18)
        let follower = try await reader(width: 620, height: 900, fontSize: 15)
        // Ведущий листает до девятой страницы и шлёт её начало.
        for _ in 0..<8 { _ = await leader.goToNextPage() }
        let sent = try #require(leader.pageStartLocator)
        let place = ReadTogetherPlace(locator: sent, exact: true)
        let step = ReadTogetherPaging.step(for: place, mine: .same, screen: follower.togetherScreen)
        guard case .reveal(let spine, let offset) = step else {
            Issue.record("ведомый должен листать: \(step)")
            return
        }
        await follower.follow(spineIndex: spine, offset: offset)
        // Страница у ведомого другая по номеру (экран крупнее), но место на ней.
        let chapter = try #require(follower.chapter)
        let page = try #require(follower.currentPage)
        let index = chapter.typeset.index(forPlainOffset: sent.characterOffset)
        #expect(NSLocationInRange(index, NSRange(location: page.range.location, length: page.range.length)))
        #expect(follower.position.pageIndex < leader.position.pageIndex)
        #expect(ReadTogetherPaging.step(for: place, mine: .same, screen: follower.togetherScreen) == .stay)
        // «Назад» за ведущим не копится.
        #expect(follower.backStack.isEmpty)

        let placement = try #require(ReadTogetherPaging.placement(
            plainOffset: sent.characterOffset, in: chapter.typeset, pages: chapter.pages, columns: 1))
        #expect(placement.pageIndex == follower.position.pageIndex)
        #expect(placement.markIndex == index)
        // Разворот: первая страница — чётная.
        let spread = try #require(ReadTogetherPaging.placement(
            plainOffset: sent.characterOffset, in: chapter.typeset, pages: chapter.pages, columns: 2))
        #expect(spread.spreadStart == placement.pageIndex - placement.pageIndex % 2)
        // Смещение за концом главы прижимается к последней странице.
        let beyond = try #require(ReadTogetherPaging.placement(
            plainOffset: 10_000_000, in: chapter.typeset, pages: chapter.pages, columns: 1))
        #expect(beyond.pageIndex == chapter.pages.count - 1)
    }

    @Test("Другая глава ведущего — ведомый уходит в неё")
    @MainActor
    func followAcrossChapters() async throws {
        let follower = try await reader(width: 400, height: 600)
        let place = place(1, 300)
        guard case .reveal(let spine, let offset) = ReadTogetherPaging.step(for: place, mine: .same, screen: follower.togetherScreen) else {
            Issue.record("должен листать")
            return
        }
        await follower.follow(spineIndex: spine, offset: offset)
        #expect(follower.position.spineIndex == 1)
        let screen = try #require(follower.togetherScreen)
        #expect(screen.contains(spineIndex: 1, offset: 300))
    }

    // MARK: - Отметки на странице

    final class Recorder: ReadTogetherActions {
        var shared: [(Int, Int, Int, String)] = []
        var pointed: [(Int, Int, Int)] = []
        func share(spineIndex: Int, start: Int, end: Int, text: String) { shared.append((spineIndex, start, end, text)) }
        func point(spineIndex: Int, start: Int, end: Int) { pointed.append((spineIndex, start, end)) }
        func unshare(_ id: UUID) {}
    }

    @Test("Отметки сессии рисуются на своей главе; «показать всем», «я здесь» и «сохранить себе»")
    @MainActor
    func overlayMarks() async throws {
        let model = try await reader(width: 400, height: 600)
        let chapter = try #require(model.chapter)
        let visible = try #require(model.visibleRange)
        #expect(model.togetherHighlights(in: chapter.typeset, range: visible, theme: model.settings.theme).isEmpty)

        let recorder = Recorder()
        model.together.isActive = true
        model.together.actions = recorder
        let shared = ReadTogetherOverlay.Mark(kind: .shared, spineIndex: 0, start: 20, end: 40, colorIndex: 1, isMine: false, text: "x")
        model.together.marks = [
            shared,
            .init(kind: .pointer, spineIndex: 0, start: 60, end: 90, colorIndex: 0, isMine: true),
            .init(kind: .leaderLine, spineIndex: 0, start: 100, end: 101, colorIndex: 1, isMine: false),
            .init(kind: .shared, spineIndex: 1, start: 20, end: 40, colorIndex: 1, isMine: false),
        ]
        let highlights = model.togetherHighlights(in: chapter.typeset, range: visible, theme: model.settings.theme)
        // Общее — заливка и подчёркивание, указка — заливка, строка ведущего — полоса; чужая глава — ничего.
        #expect(highlights.count == 4)
        #expect(highlights.filter { $0.style == .line }.count == 1)
        #expect(highlights.filter { $0.style == .underline }.count == 1)

        let inside = chapter.typeset.index(forPlainOffset: 25)
        #expect(model.togetherHighlight(atTypesetIndex: inside)?.mark == shared)
        #expect(model.togetherHighlight(atTypesetIndex: chapter.typeset.index(forPlainOffset: 50)) == nil)

        let range = NSRange(location: chapter.typeset.index(forPlainOffset: 30), length: 20)
        #expect(model.shareSelection(range))
        let sent = try #require(recorder.shared.first)
        #expect(sent.0 == 0 && sent.1 == 30 && sent.2 == chapter.typeset.plainOffset(for: range.location + range.length))
        #expect(model.togetherHighlights(overlapping: range).map(\.id) == [shared.id])

        // «Я здесь» тапом — только когда включено, и целым предложением.
        #expect(!model.point(atTypesetIndex: inside))
        model.together.isPointing = true
        #expect(model.point(atTypesetIndex: inside))
        let pointed = try #require(recorder.pointed.first)
        #expect(pointed.1 <= 25 && pointed.2 > 25)
        let sentence = try #require(model.sentence(atTypesetIndex: inside))
        #expect(chapter.typeset.plainText(in: sentence).contains("."))

        let saved = try #require(model.saveTogetherHighlight(shared))
        #expect(saved.startOffset == 20 && saved.endOffset == 40)
        #expect(model.annotations.highlights.contains { $0.id == saved.id })
    }

    @Test("Место ведущего — начало его страницы, страница сдвинулась — колбэк")
    @MainActor
    func pageMovedCallback() async throws {
        let model = try await reader(width: 400, height: 600)
        var moves = 0
        model.onPageMoved = { moves += 1 }
        _ = await model.goToNextPage()
        #expect(moves >= 1)
        let locator = try #require(model.pageStartLocator)
        let page = try #require(model.currentPage)
        let chapter = try #require(model.chapter)
        #expect(locator.characterOffset == chapter.typeset.plainOffset(for: page.range.location))
        let screen = try #require(model.togetherScreen)
        #expect(screen.start == locator.characterOffset)
        #expect(screen.endProgression > screen.startProgression)
    }
}
