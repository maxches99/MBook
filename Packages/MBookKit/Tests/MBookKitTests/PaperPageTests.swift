import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookLibrary
@testable import MBookSearch
@testable import MBookSync
@testable import MBookTypeset

@Suite("Бумага ↔ экран: место по бумажной странице")
struct PaperMatcherTests {
    static let first = [
        "Осенью отец уехал в город, и в доме стало тихо. Мать вставала затемно, растапливала печь и долго смотрела в окно на пустую дорогу, по которой никто не ездил.",
        "Мы с братом ходили на реку проверять сети. Вода была тёмная, холодная, у берега уже схватывалась тонким ледком, и брат говорил, что рыба ушла на глубину до весны.",
        "Вечерами приходил сосед Игнат Савельевич, садился у порога и рассказывал про войну, про лошадей, про то, как однажды заблудился в болотах и три дня питался клюквой.",
    ]
    static let second = [
        "Зима пришла сразу, без предупреждения. Утром мы проснулись от странного света: всё вокруг было белым, и даже воздух казался плотным, как молоко в кринке.",
        "Брат первым выбежал во двор и закричал, что колодец замёрз. Мать вышла следом в старом тулупе, постояла, покачала головой и велела нести топор из сарая.",
        "Лёд рубили долго. Щепки летели во все стороны, топор звенел, и я думал, что звон этот слышно до самой станции, где по утрам гудел почтовый поезд.",
        "К обеду воды набрали два ведра. Мать поставила их у печки, чтобы оттаяли льдинки, и сказала, что теперь придётся вставать раньше и рубить каждый день.",
    ]
    static let third = [
        "Весной вернулся отец. Он похудел, оброс бородой и привёз с собой мешок книг, которые никто из нас не умел читать, кроме него самого.",
        "По вечерам он раскрывал толстую книгу в зелёном переплёте и читал вслух медленно, водя пальцем по строчкам, а мы слушали и смотрели на огонь.",
    ]

    static func fb2(_ chapters: [[String]], title: String = "Проба") -> String {
        let sections = chapters.enumerated().map { index, paragraphs in
            "<section><title><p>Глава \(index + 1)</p></title>" + paragraphs.map { "<p>\($0)</p>" }.joined() + "</section>"
        }.joined()
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">
        <description><title-info><book-title>\(title)</book-title><lang>ru</lang></title-info></description>
        <body>\(sections)</body>
        </FictionBook>
        """
    }

    static func document(_ chapters: [[String]] = [first, second, third]) throws -> FB2Document {
        try FB2Document(data: Data(fb2(chapters).utf8))
    }

    /// Текст главы так, как его видит читалка: по нему проверяется смещение найденного.
    static func chapterText(_ document: FB2Document, _ spine: Int) async -> String {
        await BookSearchService(document: document, settings: ReaderSettings()).chapterText(at: spine)
    }

    /// Все куски книги — как будто индекс вернул всё.
    static func passages(_ document: FB2Document, bookID: UUID) async -> [PaperPassage] {
        var result: [PaperPassage] = []
        for spine in document.spine.indices {
            let chunks = TextChunker.chunks(of: await chapterText(document, spine))
            result += PaperLookup.passages(around: Array(chunks.indices), in: chunks, bookID: bookID, spine: spine)
        }
        return result
    }

    /// Снимок страницы, как его отдаёт распознавание: колонтитул с номером, строки
    /// по 40 знаков с переносами слов, путаница букв.
    static func scanned(_ text: String) -> String {
        var lines: [String] = ["124 ГЛАВА ВТОРАЯ"]
        var line = ""
        for word in text.split(separator: " ") {
            if line.count + word.count > 40 {
                // Длинное слово рвётся переносом, короткое уходит на новую строку.
                if word.count > 6 {
                    let cut = word.index(word.startIndex, offsetBy: word.count / 2)
                    lines.append(line + " " + word[..<cut] + "-")
                    line = String(word[cut...])
                } else {
                    lines.append(line)
                    line = String(word)
                }
            } else {
                line += line.isEmpty ? String(word) : " " + word
            }
        }
        lines.append(line)
        return lines.joined(separator: "\n")
            .replacingOccurrences(of: "проснулись", with: "просиулись")
            .replacingOccurrences(of: "молоко", with: "мопоко")
            .replacingOccurrences(of: "ё", with: "е")
    }

    @Test("Перенос в конце строки склеивается, дефис внутри слова остаётся")
    func hyphenation() {
        #expect(PaperFragment.joinHyphenation("пере-\nход из-за угла") == "переход из-за угла")
        #expect(PaperFragment.joinHyphenation("пере- \n  ход") == "переход")
        // С заглавной на новой строке — не перенос, а тире или конец строки.
        #expect(PaperFragment.joinHyphenation("Москва-\nПетербург") == "Москва-\nПетербург")
        // Номер страницы и колонтитул из цифр — не слова.
        #expect(PaperFragment("124\nслово").keys.count == 1)
        // Колонтитул сверху и номер снизу снимка отбрасываются, строка текста — нет.
        #expect(PaperFragment.dropRunningHeads("124 ГЛАВА ВТОРАЯ\nЗима пришла\n— 37 —") == "Зима пришла")
        #expect(PaperFragment.dropRunningHeads("Зима пришла сразу") == "Зима пришла сразу")
    }

    @Test("Одна ошибка распознавания у длинного слова — то же слово")
    func oneEdit() {
        #expect(PaperMatcher.withinOneEdit("просну", "просиу"))
        #expect(PaperMatcher.withinOneEdit("молоко", "молок"))
        #expect(PaperMatcher.withinOneEdit("колодец", "колодеце"))
        #expect(!PaperMatcher.withinOneEdit("колодец", "кладовка"))
        #expect(!PaperMatcher.withinOneEdit("абвгд", "абдвг"))
    }

    @Test("Снимок с переносами, колонтитулом и ошибками — то самое место, уверенно")
    func scannedPage() async throws {
        let document = try Self.document()
        let book = UUID()
        let passages = await Self.passages(document, bookID: book)
        let page = Self.second[0] + " " + Self.second[1]
        let fragment = PaperFragment(Self.scanned(page))
        #expect(fragment.isUsable)

        guard case .found(let match) = PaperMatcher.verdict(fragment, in: passages) else {
            Issue.record("не нашлось уверенно: \(PaperMatcher.rank(fragment, in: passages).map(\.score))")
            return
        }
        #expect(match.bookID == book)
        let chapter = await Self.chapterText(document, match.spineIndex)
        let found = (chapter as NSString).substring(from: match.characterOffset)
        // Начало — первое слово страницы: «Зима пришла сразу…».
        #expect(found.hasPrefix("Зима пришла"))
        #expect(match.score > 0.6)
        #expect(match.context.contains("Зима"))
        #expect(match.searchHit.spineIndex == match.spineIndex)
    }

    @Test("Кусок из середины страницы и другая редакция: слова заменены и пропущены")
    func otherEdition() async throws {
        let document = try Self.document()
        let passages = await Self.passages(document, bookID: UUID())
        // В другом издании: «долго» → «очень долго», «стороны» → «концы», пропало «самой».
        let edition = "Лед рубили очень долго. Щепки летели во все концы, топор звенел, и я думал, что звон этот слышно до станции, где по утрам гудел почтовый поезд."
        guard case .found(let match) = PaperMatcher.verdict(PaperFragment(edition), in: passages) else {
            Issue.record("не нашлось")
            return
        }
        let chapter = await Self.chapterText(document, match.spineIndex)
        #expect((chapter as NSString).substring(from: match.characterOffset).hasPrefix("Лёд рубили"))
    }

    @Test("Два одинаковых места — не угадываем, а показываем оба")
    func ambiguous() async throws {
        let refrain = "Снова и снова ветер гнал по полю сухие листья, и снова мы стояли у забора и ждали, когда покажется на дороге знакомая телега."
        let document = try Self.document([Self.first + [refrain], Self.second + [refrain], Self.third])
        let passages = await Self.passages(document, bookID: UUID())
        guard case .candidates(let list) = PaperMatcher.verdict(PaperFragment(refrain), in: passages) else {
            Issue.record("должно быть на выбор")
            return
        }
        #expect(list.count >= 2 && list.count <= 3)
        #expect(Set(list.prefix(2).map(\.spineIndex)) == [0, 1])
    }

    @Test("Чужой текст и слишком короткий фрагмент — ничего")
    func notFound() async throws {
        let document = try Self.document()
        let passages = await Self.passages(document, bookID: UUID())
        let alien = "Квантовые вычисления используют суперпозицию состояний кубитов, чтобы решать задачи факторизации быстрее классических алгоритмов."
        #expect(PaperMatcher.verdict(PaperFragment(alien), in: passages) == .notFound)
        let short = PaperFragment("Зима пришла сразу")
        #expect(!short.isUsable)
        #expect(PaperMatcher.verdict(short, in: passages) == .notFound)
    }

    @Test("По индексу библиотеки: находит книгу и место; без индекса — тот же ответ по тексту книги")
    func libraryLookup() async throws {
        let index = LibraryTextIndexTests.makeIndex()
        let indexer = LibraryIndexer(index: index)
        let other = try FB2Document(data: Data(Self.fb2([Self.third, Self.first], title: "Другая").utf8))
        let otherRecord = LibraryTextIndexTests.record(hash: "other")
        _ = try await indexer.index(otherRecord, document: other)
        let document = try Self.document()
        let record = LibraryTextIndexTests.record(hash: "book")
        _ = try await indexer.index(record, document: document)

        let lookup = PaperLookup(index: index)
        let fragment = PaperFragment(Self.scanned(Self.second[2] + " " + Self.second[3]))
        let found = await lookup.find(fragment)
        guard case .found(let match) = PaperMatcher.verdict(found) else {
            Issue.record("не нашлось: \(found.map(\.score))")
            return
        }
        #expect(match.bookID == record.id)
        #expect(match.spineIndex == 1)
        #expect(await lookup.isIndexed(record))

        // Книга, которой нет в индексе: текст глав напрямую — то же место.
        let fresh = LibraryTextIndexTests.record(hash: "fresh")
        #expect(await !lookup.isIndexed(fresh))
        let scanned = await lookup.find(fragment, record: fresh, document: document)
        guard case .found(let direct) = PaperMatcher.verdict(scanned) else {
            Issue.record("без индекса не нашлось")
            return
        }
        #expect(direct.bookID == fresh.id)
        #expect(direct.spineIndex == match.spineIndex)
        #expect(direct.characterOffset == match.characterOffset)

        // Фрагмент, который есть в обеих книгах (первая глава), — оба кандидата.
        let both = await lookup.find(PaperFragment(Self.first[1]))
        #expect(Set(both.prefix(2).map(\.bookID)) == [record.id, otherRecord.id])
    }
}

@Suite("Бумага ↔ экран: номер бумажной страницы")
struct PaperPageEstimatorTests {
    @Test("Без отметок оценки нет; одна отметка — пропорция от начала книги")
    func single() {
        #expect(PaperPageEstimator.estimate(progression: 0.3, points: []) == nil)
        let estimate = PaperPageEstimator.estimate(progression: 0.25, points: [(0.5, 201)])
        #expect(estimate?.page == 101)
        #expect(estimate?.isInterpolated == false)
        #expect(PaperPageEstimator.estimate(progression: 0.5, points: [(0.5, 201)])?.page == 201)
        // Отметка на самом титуле наклона не даёт.
        #expect(PaperPageEstimator.estimate(progression: 0.5, points: [(0.001, 3)]) == nil)
        // До начала книги — не меньше первой страницы.
        #expect(PaperPageEstimator.estimate(progression: 0, points: [(0.5, 201)])?.page == 1)
    }

    @Test("Между отметками — по прямой, за крайними — продолжение крайнего отрезка")
    func several() {
        let points: [(progression: Double, page: Int)] = [(0.1, 20), (0.5, 220), (0.9, 300)]
        #expect(PaperPageEstimator.estimate(progression: 0.3, points: points)?.page == 120)
        #expect(PaperPageEstimator.estimate(progression: 0.3, points: points)?.isInterpolated == true)
        #expect(PaperPageEstimator.estimate(progression: 0.7, points: points)?.page == 260)
        // После последней: наклон 80 страниц на 0,4 книги.
        #expect(PaperPageEstimator.estimate(progression: 1.0, points: points)?.page == 320)
        // До первой: наклон 200 на 0,4 → на 0,05 раньше — 25 страниц раньше, но не меньше 1.
        #expect(PaperPageEstimator.estimate(progression: 0.05, points: points)?.page == 1)
        #expect(PaperPageEstimator.estimate(progression: 0.09, points: points)?.page == 15)
        // Порядок ввода не важен.
        #expect(PaperPageEstimator.estimate(progression: 0.3, points: points.reversed())?.page == 120)
    }

    @Test("Отметка, нарушающая порядок, отбрасывается")
    func inconsistent() {
        // Страница 30 на середине книги — опечатка: остальные четыре согласованы.
        let points: [(progression: Double, page: Int)] = [(0.2, 60), (0.3, 90), (0.5, 30), (0.6, 180), (0.8, 240)]
        #expect(PaperPageEstimator.consistent(points).map(\.page) == [60, 90, 180, 240])
        #expect(PaperPageEstimator.estimate(progression: 0.4, points: points)?.page == 120)
    }

    static func calibration(_ progression: Double, _ page: Int, at seconds: TimeInterval = 0) -> PaperPageCalibration {
        PaperPageCalibration(spineIndex: 0, characterOffset: 0, progression: progression, page: page,
                             createdAt: Date(timeIntervalSince1970: 1_700_000_000 + seconds))
    }

    @Test("Издание: та же страница заменяется, снятая помнится; слияние — объединение без снятых")
    func edition() {
        var edition = PaperEdition()
        edition.add(Self.calibration(0.2, 50))
        let second = Self.calibration(0.6, 150)
        edition.add(second)
        // Ту же страницу отсканировали ещё раз — старая отметка уходит.
        edition.add(Self.calibration(0.21, 50, at: 10))
        #expect(edition.calibrations.count == 2)
        #expect(edition.removed.count == 1)
        #expect(edition.estimate(at: 0.4)?.page == 99)

        var other = PaperEdition()
        let third = Self.calibration(0.9, 230, at: 20)
        other.add(third)
        other.add(second)
        other.remove(second.id)
        let merged = PaperEdition.merged([edition, other])
        #expect(merged?.calibrations.map(\.page).sorted() == [50, 230])
        #expect(merged?.removed.contains(second.id) == true)
        #expect(PaperEdition.merged([]) == nil)
    }

    @Test("Отметки переезжают на другое устройство, снятая не возвращается")
    func sync() async throws {
        let pair = try await SyncTests.Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let mark = Self.calibration(0.4, 120)
        await pair.phone.addPaperCalibration(bookID: pair.phoneBook.id, mark)
        _ = await pair.phoneEngine.syncAll()
        #expect(await pair.macEngine.syncAll().updated == 1)
        let onMac = try #require(await pair.mac.book(id: pair.macBook.id))
        #expect(onMac.paperEdition?.calibrations.map(\.page) == [120])

        await pair.mac.removePaperCalibration(bookID: pair.macBook.id, id: mark.id)
        _ = await pair.macEngine.syncAll()
        _ = await pair.phoneEngine.syncAll()
        #expect(await pair.phone.book(id: pair.phoneBook.id)?.paperEdition?.calibrations.isEmpty == true)
    }
}
