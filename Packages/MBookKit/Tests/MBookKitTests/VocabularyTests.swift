import Foundation
import MBookDomain
import Testing
@testable import MBookExport
@testable import MBookLibrary
@testable import MBookSync

@Suite("Словарик")
struct VocabularyTests {
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    static func word(_ term: String = "serendipity", id: UUID = UUID(), context: String? = nil, at date: Date = t0) -> VocabularyWord {
        VocabularyWord(id: id, term: term, context: context ?? "It was pure \(term), nothing more.", spineIndex: 2,
                       characterOffset: 120, language: "en", createdAt: date)
    }

    // MARK: - Интервалы

    @Test("SM-2: «помню» — 1, 6 дней, потом в лёгкость раз; «не помню» — с нуля и на сегодня")
    func spacedRepetition() {
        let cal = Self.calendar
        var card = ReviewCard()
        #expect(card.isNew)
        #expect(card.isDue(on: Self.t0, calendar: cal), "новая карточка — сразу на сегодня")

        card = card.reviewed(.remembered, at: Self.t0, calendar: cal)
        #expect(card.interval == 1)
        #expect(!card.isDue(on: Self.t0, calendar: cal), "вспомнили — сегодня больше не показываем")
        #expect(card.isDue(on: Self.t0 + 86_400, calendar: cal))
        #expect(card.due == cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Self.t0)), "срок — начало дня")

        card = card.reviewed(.remembered, at: Self.t0 + 86_400, calendar: cal)
        #expect(card.interval == 6)
        card = card.reviewed(.remembered, at: Self.t0 + 7 * 86_400, calendar: cal)
        #expect(card.interval == 15, "6 × 2,5")
        #expect(card.ease == 2.5, "«помню» — оценка 4: лёгкость не меняется")
        #expect(card.repetitions == 3)

        card = card.reviewed(.forgot, at: Self.t0 + 22 * 86_400, calendar: cal)
        #expect(card.repetitions == 0)
        #expect(card.interval == 0)
        #expect(card.lapses == 1)
        #expect(abs(card.ease - 2.3) < 0.0001)
        #expect(card.isDue(on: Self.t0 + 22 * 86_400, calendar: cal), "забытое — ещё раз сегодня")
        card = card.reviewed(.remembered, at: Self.t0 + 22 * 86_400, calendar: cal)
        #expect(card.interval == 1, "после забывания — снова с одного дня")

        var hard = ReviewCard()
        for _ in 0..<10 { hard = hard.reviewed(.forgot, at: Self.t0, calendar: cal) }
        #expect(hard.ease == ReviewCard.minimumEase, "лёгкость не падает ниже 1,3")
    }

    @Test("На сегодня: просроченные первыми, новые — не больше лимита")
    func dueToday() {
        let cal = Self.calendar
        let now = Self.t0 + 10 * 86_400
        var overdue = Self.word("old")
        overdue.card = ReviewCard(repetitions: 2, interval: 6, due: now - 3 * 86_400, lastReviewedAt: now - 9 * 86_400)
        var later = Self.word("later")
        later.card = ReviewCard(repetitions: 2, interval: 6, due: now + 2 * 86_400, lastReviewedAt: now - 4 * 86_400)
        let fresh = (0..<30).map { Self.word("new\($0)", at: Self.t0 + Double($0)) }
        let due = VocabularyReview.due([later, overdue] + fresh, on: now, newLimit: 20, calendar: cal)
        #expect(due.first?.term == "old")
        #expect(!due.contains { $0.term == "later" })
        #expect(due.count == 21)
        #expect(due[1].term == "new0", "новые — в порядке добавления")
    }

    // MARK: - Контекст

    @Test("Предложение вокруг слова: границы по точке, кавычкам и переводу строки")
    func contextSentence() {
        let text = "Он вошёл. Кот сидел на «подоконнике» и смотрел в окно! Потом ушёл."
        let word = (text as NSString).range(of: "подоконнике")
        let result = VocabularyContext.sentence(in: text, around: word)
        #expect(result.text == "Кот сидел на «подоконнике» и смотрел в окно!")
        #expect((result.text as NSString).substring(with: result.termRange) == "подоконнике")

        let english = "“Stop!” he said. The quick brown fox jumps over 3.14 lazy dogs. End"
        let fox = (english as NSString).range(of: "fox")
        #expect(VocabularyContext.sentence(in: english, around: fox).text == "The quick brown fox jumps over 3.14 lazy dogs.",
                "число с точкой не рвёт предложение")

        let dialog = "Первая строка без точки\n— А где же ключ? — спросил он.\nТретья"
        let key = (dialog as NSString).range(of: "ключ")
        #expect(VocabularyContext.sentence(in: dialog, around: key).text == "— А где же ключ?")

        let quoted = "«Беги!» Она побежала."
        let ran = (quoted as NSString).range(of: "побежала")
        #expect(VocabularyContext.sentence(in: quoted, around: ran).text == "Она побежала.", "кавычка после «!» — конец предложения")
    }

    @Test("Длинное предложение — окно вокруг слова с многоточиями")
    func contextWindow() {
        let left = Array(repeating: "слово", count: 80).joined(separator: " ")
        let text = left + " искомое " + left + "."
        let word = (text as NSString).range(of: "искомое")
        let result = VocabularyContext.sentence(in: text, around: word, limit: 100)
        #expect(result.text.hasPrefix("…"))
        #expect(result.text.hasSuffix("…"))
        #expect((result.text as NSString).length <= 104)
        #expect((result.text as NSString).substring(with: result.termRange) == "искомое")
        #expect(!result.text.contains("…слов "), "края — по целым словам")
    }

    @Test("Одно слово в книге — одна карточка")
    func deduplicate() {
        var annotations = BookAnnotations()
        let first = annotations.addWord(Self.word("Serendipity"))
        let again = annotations.addWord(Self.word("serendipity,"))
        #expect(first.isNew)
        #expect(!again.isNew)
        #expect(again.word.id == first.word.id)
        #expect(annotations.words.count == 1)
    }

    // MARK: - Anki

    @Test("Anki: слово выделено <b>, HTML и разделители экранированы")
    func anki() {
        var word = Self.word("fox", context: "The <quick> fox & the \"dog\"\tran.")
        word.translation = "лиса; зверь\nрыжий"
        word.contextOffset = (word.context as NSString).range(of: "fox").location
        let tsv = AnkiExporter.text([AnkiExporter.Entry(word: word, bookTitle: "Книга, том 1")])
        let lines = tsv.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines[0] == "#separator:tab")
        #expect(lines[1] == "#html:true")
        #expect(lines.count == 4, "перевод строки в поле стал <br>, строка одна")
        // Таб внутри контекста — в кавычках и поле не делит; кавычки удвоены.
        #expect(lines[2] == "fox\t\"The &lt;quick&gt; <b>fox</b> &amp; the \"\"dog\"\"\tran.\"\tлиса; зверь<br>рыжий\tКнига, том 1")

        let csv = AnkiExporter.text([AnkiExporter.Entry(word: word, bookTitle: "Книга, том 1")], separator: .comma)
        #expect(csv.hasPrefix("#separator:comma\n#html:true\n"))
        #expect(csv.contains(",\"Книга, том 1\"\n"), "запятая в поле CSV — в кавычках")
        #expect(csv.contains("\"The &lt;quick&gt; <b>fox</b> &amp; the \"\"dog\"\"\tran.\""), "кавычки удвоены")

        #expect(AnkiExporter.field("#тег", separator: .tab) == "\"#тег\"", "строка с # — не комментарий для Anki")
    }

    @Test("Anki: без сохранённого места слово ищется в предложении без учёта регистра")
    func ankiFallback() {
        let word = Self.word("Fox", context: "A fox and another fox.")
        #expect(AnkiExporter.context(word) == "A <b>fox</b> and another fox.")
        let missing = Self.word("wolf", context: "A <fox>.")
        #expect(AnkiExporter.context(missing) == "A &lt;fox&gt;.")
    }

    // MARK: - Синхронизация

    @Test("Слияние слов: свежее повторение побеждает, удалённое не воскресает, коммутативно")
    func merge() {
        let id = UUID()
        let base = Self.word("fox", id: id)
        var reviewed = base
        reviewed.review(.remembered, at: Self.t0 + 60, calendar: Self.calendar)
        var translated = base
        translated.translation = "лиса"
        translated.modifiedAt = Self.t0 + 30
        let other = Self.word("owl")

        let a = BookAnnotations(words: [translated, other])
        let b = BookAnnotations(words: [reviewed])
        let merged = BookAnnotations.merged(a, b)
        #expect(merged.words.count == 2)
        #expect(merged.words.first { $0.id == id }?.card.repetitions == 1, "позже — повторение")
        #expect(BookAnnotations.merged(b, a) == merged)
        #expect(BookAnnotations.merged(merged, merged) == merged)

        var deleted = merged
        deleted.removeWords([id], at: Self.t0 + 120)
        #expect(!BookAnnotations.merged(deleted, a).words.contains { $0.id == id }, "удалённое слово вернулось со старой копии")
        #expect(BookAnnotations.merged(a, deleted).deleted[id] != nil)
    }

    @Test("Старый файл аннотаций без слов читается")
    func legacy() throws {
        let json = #"{"bookmarks":[],"highlights":[],"deleted":[]}"#
        let decoded = try JSONDecoder().decode(BookAnnotations.self, from: Data(json.utf8))
        #expect(decoded.words.isEmpty)
    }

    @Test("Словарик переезжает через общую папку, удаление — тоже")
    func roundTrip() async throws {
        let pair = try await SyncTests.Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let fox = Self.word("fox")
        try await pair.phone.save(BookAnnotations(words: [fox]), for: pair.phoneBook.id)
        _ = await pair.phoneEngine.syncAll()
        _ = await pair.macEngine.syncAll()
        #expect(await pair.mac.annotations(for: pair.macBook.id).words.map(\.term) == ["fox"])

        // На Mac повторили, на iPhone — видно новое расписание.
        var onMac = await pair.mac.annotations(for: pair.macBook.id)
        onMac.words[0].review(.remembered, at: Date())
        try await pair.mac.save(onMac, for: pair.macBook.id)
        _ = await pair.macEngine.syncAll()
        _ = await pair.phoneEngine.syncAll()
        #expect(await pair.phone.annotations(for: pair.phoneBook.id).words.first?.card.repetitions == 1)

        // На iPhone удалили — на Mac пропало.
        var onPhone = await pair.phone.annotations(for: pair.phoneBook.id)
        onPhone.removeWords([fox.id])
        try await pair.phone.save(onPhone, for: pair.phoneBook.id)
        _ = await pair.phoneEngine.syncAll()
        _ = await pair.macEngine.syncAll()
        #expect(await pair.mac.annotations(for: pair.macBook.id).words.isEmpty)
    }
}
