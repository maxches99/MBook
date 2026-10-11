import Foundation
import MBookDomain
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookReader

@Suite("Книжный клуб: пометки друзей без спойлеров (ADR-098)", .serialized)
struct BookClubTests {
    typealias Shelf = VersionsTests.Shelf

    static func note(_ spine: Int, _ start: Int, text: String = "кусок текста цитаты", kind: MarginNote.Kind = .quote,
                     origin: MarginNote.Origin = .club, id: UUID = UUID(), modified: Date = Date(timeIntervalSince1970: 1000),
                     deleted: Bool = false, replyTo: UUID? = nil) -> MarginNote {
        MarginNote(id: id, kind: kind, origin: origin,
                   anchor: MarginAnchor(spineIndex: spine, startOffset: start, endOffset: start + (text as NSString).length, text: text),
                   text: "заметка", replyTo: replyTo, createdAt: modified, modifiedAt: modified, deleted: deleted)
    }

    static func friend(_ spine: Int, _ start: Int) -> FriendNote {
        FriendNote(note: note(spine, start), spineIndex: spine, startOffset: start, endOffset: start + 10)
    }

    // MARK: - Гейт спойлеров

    @Test("Гейт: видно только то, что не дальше дочитанного; впереди — только число")
    func gateSplitsByFurthest() {
        let notes = [Self.friend(0, 100), Self.friend(1, 50), Self.friend(1, 500), Self.friend(3, 0)]
        let at = SpoilerGate.split(notes, furthest: ReadPoint(spineIndex: 1, offset: 50))
        #expect(at.visible.map(\.point) == [ReadPoint(spineIndex: 0, offset: 100), ReadPoint(spineIndex: 1, offset: 50)])
        #expect(at.ahead == 2)
        // Границы ещё нет — не видно ничего.
        #expect(SpoilerGate.split(notes, furthest: nil).visible.isEmpty)
        #expect(SpoilerGate.split(notes, furthest: nil).ahead == 4)
    }

    @Test("Граница: растёт сплошным чтением, не уменьшается назад, прыжок по оглавлению её не двигает")
    func furthestAdvancesByReading() {
        let sizes = [1000, 2000, 30000]
        let first = SpoilerGate.advanced(nil, start: ReadPoint(spineIndex: 0, offset: 0), end: ReadPoint(spineIndex: 0, offset: 400), sizes: sizes)
        #expect(first == ReadPoint(spineIndex: 0, offset: 400))
        // Следующая страница — граница за ней.
        var furthest = SpoilerGate.advanced(first, start: ReadPoint(spineIndex: 0, offset: 400), end: ReadPoint(spineIndex: 0, offset: 800), sizes: sizes)
        #expect(furthest == ReadPoint(spineIndex: 0, offset: 800))
        // Через конец главы — тоже сплошное чтение.
        furthest = SpoilerGate.advanced(ReadPoint(spineIndex: 0, offset: 1000), start: ReadPoint(spineIndex: 1, offset: 0),
                                        end: ReadPoint(spineIndex: 1, offset: 300), sizes: sizes)
        #expect(furthest == ReadPoint(spineIndex: 1, offset: 300))
        // Отлистали назад — увиденное не прячется.
        let back = SpoilerGate.advanced(furthest, start: ReadPoint(spineIndex: 0, offset: 0), end: ReadPoint(spineIndex: 0, offset: 400), sizes: sizes)
        #expect(back == furthest)
        // Перешли в конец книги по оглавлению и листаем там — граница стоит.
        let jump = SpoilerGate.advanced(furthest, start: ReadPoint(spineIndex: 2, offset: 20000), end: ReadPoint(spineIndex: 2, offset: 20400), sizes: sizes)
        #expect(jump == furthest)
        // Небольшой перескок (пара страниц) — ещё чтение.
        let skip = SpoilerGate.advanced(furthest, start: ReadPoint(spineIndex: 1, offset: 1500), end: ReadPoint(spineIndex: 1, offset: 1900), sizes: sizes)
        #expect(skip == ReadPoint(spineIndex: 1, offset: 1900))
        #expect(SpoilerGate.point(atProgression: 0.5, sizes: [100, 100]) == ReadPoint(spineIndex: 0, offset: 100))
        #expect(SpoilerGate.progression(ReadPoint(spineIndex: 1, offset: 50), sizes: [100, 100]) == 0.75)
    }

    // MARK: - Слияние файлов участника

    @Test("Слияние: свежая правка побеждает, удаление при равной дате — тоже; метки удаления не воскресают")
    func mergeByID() {
        let id = UUID()
        let old = Self.note(0, 10, id: id, modified: Date(timeIntervalSince1970: 100))
        var edited = old
        edited.text = "поправил"
        edited.modifiedAt = Date(timeIntervalSince1970: 200)
        #expect(ClubMerge.merged([[old], [edited]]).first?.text == "поправил")
        #expect(ClubMerge.merged([[edited], [old]]).first?.text == "поправил")
        var removed = old
        removed.deleted = true
        #expect(ClubMerge.merged([[old], [removed]]).first?.deleted == true)
        #expect(ClubMerge.merged([[removed], [old]]).first?.deleted == true)
    }

    @Test("Копии устройств участника: цитата, удалённая на свежем устройстве, уходит; старая копия её не возвращает")
    func memberNotesAcrossDevices() {
        let book = ClubBookInfo(hash: "h", title: "Книга", authors: ["Автор"])
        let kept = Self.note(0, 10, origin: .highlight, modified: Date(timeIntervalSince1970: 100))
        let deletedQuote = Self.note(0, 50, origin: .highlight, modified: Date(timeIntervalSince1970: 100))
        // Цитату сделали на iPhone после того, как Mac записал свою копию, — она жива.
        let fresh = Self.note(1, 0, origin: .highlight, modified: Date(timeIntervalSince1970: 500))
        let reply = Self.note(0, 10, kind: .note, origin: .club, modified: Date(timeIntervalSince1970: 120), replyTo: kept.id)
        var replyRemoved = reply
        replyRemoved.deleted = true
        replyRemoved.modifiedAt = Date(timeIntervalSince1970: 300)
        let phone = ClubNotesFile(memberID: "masha", deviceID: "phone", book: book, notes: [kept, deletedQuote, reply, fresh],
                                  updatedAt: Date(timeIntervalSince1970: 150))
        let mac = ClubNotesFile(memberID: "masha", deviceID: "mac", book: book, notes: [kept, replyRemoved],
                                updatedAt: Date(timeIntervalSince1970: 400))
        let notes = ClubMerge.memberNotes([phone, mac])
        #expect(Set(notes.map(\.id)) == [kept.id, fresh.id])
    }

    // MARK: - Та же ли книга

    @Test("Книга между участниками: тот же файл, то же произведение, совпадение по тексту, чужая книга")
    func bookMatching() {
        let mine = ClubBookInfo(hash: "a", title: "Мастер и Маргарита", authors: ["Михаил Булгаков"])
        #expect(ClubBookMatch.kind(mine: mine, theirs: ClubBookInfo(hash: "a", title: "что угодно", authors: [])) == .sameFile)
        #expect(ClubBookMatch.kind(mine: mine, theirs: ClubBookInfo(hash: "b", title: "Мастер и Маргарита (роман)", authors: ["Булгаков М."])) == .sameWork)
        let renamed = ClubBookInfo(hash: "c", title: "The Master and Margarita", authors: ["Булгаков Михаил"])
        #expect(ClubBookMatch.kind(mine: mine, theirs: renamed) == nil)
        #expect(ClubBookMatch.worthTextCheck(mine: mine, theirs: renamed))
        #expect(!ClubBookMatch.worthTextCheck(mine: mine, theirs: ClubBookInfo(hash: "d", title: "Дюна", authors: ["Фрэнк Герберт"])))

        let texts = VersionsTests.chapters(1...3)
        let probes = [(0, 20), (1, 40), (2, 60)].map { spine, start in
            Self.note(spine, start, text: (texts[spine] as NSString).substring(with: NSRange(location: start, length: 40)))
        }
        #expect(ClubBookMatch.textMatches(probes, in: texts))
        let foreign = VersionsTests.chapters(1...3, book: 7)
        #expect(!ClubBookMatch.textMatches(probes, in: foreign))
        // Одна короткая цитата — мало, чтобы назвать книги одной.
        #expect(!ClubBookMatch.textMatches([Self.note(0, 0, text: "дорога вечер")], in: texts))
    }

    // MARK: - Перенос якорей

    @Test("Якорь: тот же файл — как есть; другое издание со сдвигом — по тексту; повтор — по окружению; нет текста — потерян")
    func anchorsMoveToAnotherEdition() {
        let chapters = VersionsTests.chapters(1...3)
        let quote = (chapters[1] as NSString).substring(with: NSRange(location: 60, length: 40))
        let anchor = MarginAnchor.make(in: chapters[1] as NSString, spineIndex: 1, start: 60, end: 100)
        #expect(anchor.text == quote)

        let same = MarginAnchorResolver(texts: chapters, sourceSizes: chapters.map { ($0 as NSString).length }, sameFile: true)
        #expect(same.place(anchor) == .init(spineIndex: 1, startOffset: 60, endOffset: 100, exact: true))

        // Другое издание: предисловие отдельной главой и абзац вставлен в начало главы.
        let preface = "Предисловие издателя. " + VersionsTests.chapter(50)
        let edited = [preface, chapters[0], "Вставка редактора. " + chapters[1], chapters[2]]
        let other = MarginAnchorResolver(texts: edited, sourceSizes: chapters.map { ($0 as NSString).length }, sameFile: false)
        let moved = other.place(anchor)
        let shift = ("Вставка редактора. " as NSString).length
        #expect(moved == .init(spineIndex: 2, startOffset: 60 + shift, endOffset: 100 + shift, exact: true))

        // Фраза дважды в главе — встаёт туда, где совпадает окружение.
        let phrase = "долгая дорога домой"
        let twice = "Начало. \(phrase) и первый раз. Середина длинная, совсем другая. А вот \(phrase) во второй раз, конец."
        let second = (twice as NSString).range(of: phrase, options: .backwards).location
        let repeated = MarginAnchor.make(in: twice as NSString, spineIndex: 0, start: second, end: second + (phrase as NSString).length)
        let shifted = "Лишнее. " + twice
        let resolver = MarginAnchorResolver(texts: [shifted], sourceSizes: [(twice as NSString).length], sameFile: false)
        #expect(resolver.place(repeated)?.startOffset == second + ("Лишнее. " as NSString).length)

        // Цитаты в этом тексте нет — места нет.
        let missing = MarginAnchor(spineIndex: 1, startOffset: 10, endOffset: 30, text: "такого текста в книге нет вовсе")
        #expect(other.place(missing) == nil)

        // Заметка без текста — по стыку окружения, а без него — по доле книги.
        let point = MarginAnchor.make(in: chapters[1] as NSString, spineIndex: 1, start: 80, end: 80, text: "")
        #expect(other.place(point) == .init(spineIndex: 2, startOffset: 80 + shift, endOffset: 80 + shift, exact: true))
        let bare = MarginAnchor(spineIndex: 1, startOffset: 80, endOffset: 80, text: "")
        #expect(other.place(bare)?.exact == false)
    }

    // MARK: - Папка клуба

    /// Участник: своя библиотека, своя книга, свой движок поверх общей папки.
    struct Member {
        let shelf: Shelf
        let book: BookRecord
        let me: ClubMember
        let device: String
        let folder: URL

        init(_ name: String, id: String, device: String, folder: URL, chapters: [String] = VersionsTests.chapters(1...3),
             title: String = "Фанфик в процессе", shelf: Shelf? = nil) async throws {
            self.shelf = try shelf ?? Shelf()
            book = try await self.shelf.add(chapters, name: "\(id)-\(device).fb2", title: title, announce: false)
            me = ClubMember(id: id, name: name)
            self.device = device
            self.folder = folder
        }

        var engine: BookClubEngine {
            BookClubEngine(store: shelf.store, transport: FolderBookClubTransport(root: folder), me: me, deviceID: device)
        }

        func quote(spine: Int, at start: Int, length: Int = 40, note: String? = nil) async throws -> Highlight {
            let text = try await shelf.text(book, spine) as NSString
            let highlight = Highlight(spineIndex: spine, startOffset: start, endOffset: start + length,
                                      text: text.substring(with: NSRange(location: start, length: length)), note: note)
            var annotations = await shelf.store.annotations(for: book.id)
            annotations.highlights.append(highlight)
            try await shelf.store.save(annotations, for: book.id)
            return highlight
        }
    }

    static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("club-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Клуб в папке: Маша публикует цитату, у меня — её слой на том же месте; файл на участника и устройство")
    func folderRoundTrip() async throws {
        let folder = try Self.folder()
        let masha = try await Member("Маша", id: "masha", device: "masha-phone", folder: folder)
        let me = try await Member("Я", id: "me", device: "me-mac", folder: folder)
        defer { for url in [folder, masha.shelf.root, me.shelf.root] { try? FileManager.default.removeItem(at: url) } }

        let early = try await masha.quote(spine: 0, at: 20, note: "вот где всё началось")
        _ = try await masha.quote(spine: 2, at: 30, note: "а тут развязка")
        try await masha.engine.pass(masha.book)
        let file = folder.appendingPathComponent("members/masha/margins/\(masha.book.contentHash)/masha-phone.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("members/masha/member.json").path))

        let report = try await me.engine.pass(me.book)
        #expect(report.layers == 1)
        #expect(report.notes == 2)
        let state = await me.shelf.store.clubState(for: me.book.id)
        let layer = try #require(state.layers.first)
        #expect(layer.name == "Маша")
        #expect(layer.matchKind == .sameFile)
        let first = try #require(layer.notes.first { $0.id == early.id })
        #expect(first.spineIndex == 0 && first.startOffset == 20 && first.endOffset == 60)
        #expect(first.note.text == "вот где всё началось")
        // Своего файла у меня нет: публиковать было нечего.
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("members/me/margins").path))

        // Гейт: дочитал до середины первой главы — видна одна, впереди ещё одна.
        let split = SpoilerGate.split(layer.notes, furthest: ReadPoint(spineIndex: 0, offset: 300))
        #expect(split.visible.map(\.id) == [early.id])
        #expect(split.ahead == 1)
    }

    @Test("Другое издание с другим названием: книга узнаётся по тексту пометок, места переезжают")
    func otherEditionByText() async throws {
        let folder = try Self.folder()
        let chapters = VersionsTests.chapters(1...3)
        let masha = try await Member("Маша", id: "masha", device: "phone", folder: folder, chapters: chapters, title: "Фанфик в процессе")
        let edition = ["Предисловие. " + VersionsTests.chapter(77)] + chapters.map { "Абзац от редакции. " + $0 }
        let me = try await Member("Я", id: "me", device: "mac", folder: folder, chapters: edition, title: "Фанфик (полная редакция)")
        defer { for url in [folder, masha.shelf.root, me.shelf.root] { try? FileManager.default.removeItem(at: url) } }

        let quotes = [try await masha.quote(spine: 0, at: 30), try await masha.quote(spine: 1, at: 50), try await masha.quote(spine: 2, at: 70)]
        try await masha.engine.pass(masha.book)
        try await me.engine.pass(me.book)
        let layer = try #require(await me.shelf.store.clubState(for: me.book.id).layers.first)
        #expect(layer.matchKind == .sameText)
        let shift = ("Абзац от редакции. " as NSString).length
        for (index, quote) in quotes.enumerated() {
            let placed = try #require(layer.notes.first { $0.id == quote.id })
            #expect(placed.spineIndex == index + 1)
            #expect(placed.startOffset == quote.startOffset + shift)
            let text = try await me.shelf.text(me.book, placed.spineIndex) as NSString
            #expect(text.substring(with: NSRange(location: placed.startOffset, length: 40)) == quote.text)
        }
    }

    @Test("Ветка: мой ответ на цитату Маши доходит до неё; мой ответ со второго устройства — до первого; удаление — тоже")
    func repliesTravel() async throws {
        let folder = try Self.folder()
        let masha = try await Member("Маша", id: "masha", device: "phone", folder: folder)
        let mac = try await Member("Я", id: "me", device: "mac", folder: folder)
        let phone = try await Member("Я", id: "me", device: "iphone", folder: folder)
        defer { for url in [folder, masha.shelf.root, mac.shelf.root, phone.shelf.root] { try? FileManager.default.removeItem(at: url) } }

        let quote = try await masha.quote(spine: 1, at: 10, note: "смотри!")
        try await masha.engine.pass(masha.book)
        try await mac.engine.pass(mac.book)
        let root = try #require(await mac.shelf.store.clubState(for: mac.book.id).layers.first?.notes.first)
        let anchor = MarginAnchor(spineIndex: root.spineIndex, startOffset: root.startOffset, endOffset: root.endOffset,
                                  text: root.note.anchor.text, before: root.note.anchor.before, after: root.note.anchor.after)
        let reply = MarginNote(kind: .note, anchor: anchor, text: "согласен", replyTo: quote.id)
        try await mac.shelf.store.updateClubState(for: mac.book.id) { $0.mine.append(reply) }
        try await mac.engine.pass(mac.book)

        // Маша видит ответ в моём слое, в той же ветке.
        try await masha.engine.pass(masha.book)
        let mine = try #require(await masha.shelf.store.clubState(for: masha.book.id).layers.first)
        #expect(mine.memberID == "me")
        #expect(mine.notes.map(\.note.replyTo) == [quote.id])
        #expect(mine.notes.first?.startOffset == 10)

        // Второе моё устройство забирает ответ себе, а не показывает его слоем «чужого».
        try await phone.engine.pass(phone.book)
        let phoneState = await phone.shelf.store.clubState(for: phone.book.id)
        #expect(phoneState.liveMine.map(\.id) == [reply.id])
        #expect(phoneState.layers.map(\.memberID) == ["masha"])

        // Удалил на iPhone — у Маши ответ пропадает, на Mac — тоже.
        try await phone.shelf.store.updateClubState(for: phone.book.id) { state in
            if let index = state.mine.firstIndex(where: { $0.id == reply.id }) {
                state.mine[index].deleted = true
                state.mine[index].modifiedAt = Date()
            }
        }
        try await phone.engine.pass(phone.book)
        try await mac.engine.pass(mac.book)
        #expect(await mac.shelf.store.clubState(for: mac.book.id).liveMine.isEmpty)
        try await masha.engine.pass(masha.book)
        #expect(await masha.shelf.store.clubState(for: masha.book.id).layers.first { $0.memberID == "me" }?.notes.isEmpty ?? true)
    }

    @Test("Цитаты не публикуются, если выключено «делиться»; скрытый слой остаётся скрытым после прохода")
    func privacyAndHidden() async throws {
        let folder = try Self.folder()
        let masha = try await Member("Маша", id: "masha", device: "phone", folder: folder)
        let me = try await Member("Я", id: "me", device: "mac", folder: folder)
        defer { for url in [folder, masha.shelf.root, me.shelf.root] { try? FileManager.default.removeItem(at: url) } }

        _ = try await masha.quote(spine: 0, at: 5)
        let silent = BookClubEngine(store: masha.shelf.store, transport: FolderBookClubTransport(root: folder), me: masha.me,
                                    deviceID: masha.device, shareMine: false)
        try await silent.pass(masha.book)
        #expect(try await me.engine.pass(me.book).notes == 0)

        try await masha.engine.pass(masha.book)
        try await me.engine.pass(me.book)
        let id = try #require(await me.shelf.store.clubState(for: me.book.id).layers.first?.id)
        try await me.shelf.store.updateClubState(for: me.book.id) { state in state.layers[0].isHidden = true }
        try await me.engine.pass(me.book)
        #expect(await me.shelf.store.clubState(for: me.book.id).layers.first { $0.id == id }?.isHidden == true)
    }

    // MARK: - Читалка: значки по мере чтения

    @Test("Читалка: значок Маши появляется, когда дочитали до него; назад — не пропадает")
    @MainActor
    func readerRevealsMarks() async throws {
        let shelf = try Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.root) }
        let book = try await shelf.add(VersionsTests.chapters(1...3), name: "book.fb2", announce: false)
        let near = Self.friend(0, 100), far = Self.friend(2, 10)
        try await shelf.store.saveClubState(BookClubState(layers: [
            FriendLayer(id: FriendLayer.clubID("masha"), source: .club, memberID: "masha", name: "Маша", color: 3, notes: [near, far]),
        ]), for: book.id)
        let defaults = try #require(UserDefaults(suiteName: "club-\(UUID().uuidString)"))
        let club = BookClubReader(store: shelf.store, record: book, defaults: defaults)
        club.sizes = [1000, 1000, 1000]
        await club.load(initial: ReadPoint(spineIndex: 0, offset: 50))
        #expect(club.marks(inSpine: 0).isEmpty)
        let layer = try #require(club.layers.first)
        #expect(club.aheadCount(layer) == 2)

        club.shown(start: ReadPoint(spineIndex: 0, offset: 50), end: ReadPoint(spineIndex: 0, offset: 400))
        let marks = club.marks(inSpine: 0)
        #expect(marks.map(\.threadID) == [near.id])
        #expect(marks.first?.label == "М")
        #expect(marks.first?.color == 3)
        #expect(club.aheadCount(layer) == 1)

        club.shown(start: ReadPoint(spineIndex: 0, offset: 0), end: ReadPoint(spineIndex: 0, offset: 40))
        #expect(club.marks(inSpine: 0).count == 1, "отлистали назад — значок остался")

        // Скрыли слой — значков нет; «Я уже прочитал(а) до этого места» открывает дальнее.
        club.setHidden(layer.id, hidden: true)
        #expect(club.marks(inSpine: 0).isEmpty)
        club.setHidden(layer.id, hidden: false)
        club.reveal(upTo: ReadPoint(spineIndex: 2, offset: 500))
        #expect(club.marks(inSpine: 2).map(\.threadID) == [far.id])

        // Ответ и реакция ложатся в ветку; та же реакция ещё раз — снимается.
        await club.reply(to: near.id, text: "и правда")
        await club.react(to: near.id, with: "🔥")
        let thread = try #require(club.thread(near.id))
        #expect(thread.root.author == "Маша")
        #expect(thread.replies.map(\.text) == ["и правда", nil])
        #expect(club.marks(inSpine: 0).first?.replies == 2)
        await club.react(to: near.id, with: "🔥")
        #expect(club.thread(near.id)?.replies.count == 1)
        club.close()
    }

    // MARK: - Присланный файл как слой друга

    @Test("Присланный .mbookshare — «по мере чтения»: слой друга с гейтом, а не слой ADR-063")
    func shareFileAsFriend() async throws {
        let sender = try await SharedNotesTests.Sender()
        let file = try await sender.export(name: "Анна")
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }

        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(file)
        let result = try await importer.apply(offer, choice: .bookWithNotes, asFriend: true)
        #expect(result.friendLayerID != nil)
        #expect(result.layerID == nil)
        // Цитата с заметкой — да; закладка без заметки и рукописная — нет.
        #expect(result.added == 1)
        #expect(await receiver.store.layers(for: result.book.id).isEmpty)
        let layer = try #require(await receiver.store.clubState(for: result.book.id).layers.first)
        #expect(layer.source == .file)
        #expect(layer.name == "Анна")
        let quote = try #require(layer.notes.first)
        #expect(quote.spineIndex == 1 && quote.startOffset == 30 && quote.endOffset == 70)
        #expect(quote.note.text == "вот это")
    }
}

extension FriendLayer {
    var matchKind: ClubBookMatch.Kind? { match }
}
