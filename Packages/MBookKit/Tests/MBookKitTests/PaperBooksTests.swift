import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Бумажные книги: ISBN")
struct ISBNTests {
    @Test("ISBN-13 и ISBN-10: контрольная цифра, дефисы, X, перевод в ISBN-13")
    func parse() {
        #expect(ISBN.parse("ISBN 978-5-17-084407-4") == "9785170844074")
        #expect(ISBN.parse("978-5-17-084407-5") == nil, "одна неверная цифра — не ISBN")
        #expect(ISBN.parse("0441478026") == "9780441478026")
        #expect(ISBN.parse("0-547-92822-x") == "9780547928227", "X в конце ISBN-10")
        #expect(ISBN.parse("5-17-025476-8") == "9785170254767")
        #expect(ISBN.parse("12345") == nil)
        #expect(ISBN.parse("9790000000001") == nil, "979-0 — ноты (ISMN), не книга")
        #expect(ISBN.parse("9791000000015") == "9791000000015", "979-1… — книга")
        #expect(ISBN.isbn10("9780547928227") == "054792822X")
        #expect(ISBN.isbn10("9791000000015") == nil, "у 979 десятизначного вида нет")
    }

    @Test("Штрихкод: только книжный EAN-13 с верной контрольной цифрой")
    func barcode() {
        #expect(ISBN.fromBarcode("9785170844074") == "9785170844074")
        #expect(ISBN.fromBarcode("4607001234562") == nil, "товарный штрихкод — не книга")
        #expect(ISBN.fromBarcode("9785170844075") == nil)
        #expect(ISBN.fromBarcode("51099") == nil, "надстрочный код цены")
        #expect(ISBN.fromBarcode("978517084407X") == nil)
    }

    @Test("ISBN в распознанном тексте выходных данных — с кириллической «Х», без повторов")
    func find() {
        let text = """
        УДК 821.161.1
        ISBN 978-5-17-084407-4 (ООО «Издательство АСТ»)
        ISBN 0-547-92822-Х
        Тираж 3000 экз. ISBN 978-5-17-084407-4 Заказ 123456789012
        """
        #expect(ISBN.find(in: text) == ["9785170844074", "9780547928227"])
    }
}

@Suite("Снимок шкафа: строки → корешки → запрос")
struct ShelfScanTests {
    static let size = CGSize(width: 4000, height: 3000)

    static func line(_ text: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double,
                     _ orientation: ShelfTextLine.Orientation, confidence: Double = 1) -> ShelfTextLine {
        ShelfTextLine(text: text, box: CGRect(x: x, y: y, width: w, height: h), orientation: orientation, confidence: confidence)
    }

    /// Две полки. Верхняя: четыре стоящие книги — автор и название на одной оси (снизу вверх),
    /// название в два столбца с автором посередине, английский корешок сверху вниз, корешок
    /// одной строкой; логотип издательства поперёк корешка; «перевёрнутый» мусор от прохода
    /// сверху вниз по корешку снизу вверх. Нижняя: стопка из двух лежащих книг и стоящая.
    static let fixture: [ShelfTextLine] = [
        line("Сергей Лукьяненко", 0.100, 0.30, 0.012, 0.13, .up),
        line("Лабиринт отражений", 0.100, 0.07, 0.015, 0.21, .up),
        line("АСТ", 0.099, 0.435, 0.018, 0.012, .horizontal),
        line("Мастер и", 0.160, 0.08, 0.015, 0.20, .up),
        line("Маргарита", 0.180, 0.08, 0.015, 0.20, .up),
        line("Михаил Булгаков", 0.170, 0.30, 0.013, 0.13, .up),
        line("THE LEFT HAND OF DARKNESS", 0.240, 0.06, 0.014, 0.26, .down),
        line("URSULA K. LE GUIN", 0.241, 0.34, 0.012, 0.10, .down),
        line("Стругацкие Пикник на обочине", 0.300, 0.08, 0.016, 0.34, .up),
        line("енинобо ан кинкиП", 0.300, 0.09, 0.016, 0.30, .down, confidence: 0.3),
        line("HE", 0.242, 0.10, 0.010, 0.01, .horizontal, confidence: 0.2),
        line("Война и мир", 0.40, 0.80, 0.20, 0.025, .horizontal),
        line("Лев Толстой", 0.62, 0.802, 0.10, 0.02, .horizontal),
        line("Преступление и наказание", 0.40, 0.84, 0.25, 0.025, .horizontal),
        line("Достоевский", 0.67, 0.842, 0.09, 0.02, .horizontal),
        line("Евгений Замятин Мы", 0.85, 0.60, 0.015, 0.30, .up),
    ]

    @Test("Корешки: по полкам и слева направо, строки в порядке чтения, мусор и повторы — прочь")
    func grouping() {
        let spines = ShelfSpines.group(Self.fixture, imageSize: Self.size)
        #expect(spines.map(\.text) == [
            "Сергей Лукьяненко Лабиринт отражений АСТ",
            "Мастер и Михаил Булгаков Маргарита",
            "THE LEFT HAND OF DARKNESS URSULA K. LE GUIN",
            "Стругацкие Пикник на обочине",
            "Война и мир Лев Толстой",
            "Преступление и наказание Достоевский",
            "Евгений Замятин Мы",
        ])
        #expect(spines.map(\.row) == [0, 0, 0, 0, 1, 1, 1])
        #expect(spines.map(\.orientation) == [.up, .up, .down, .up, .horizontal, .horizontal, .up])
        #expect(spines.map(\.id) == Array(0..<7))
        let first = spines[0].box
        #expect(abs(first.minX - 0.099) < 0.001 && abs(first.maxY - 0.447) < 0.001, "рамка — с логотипом издательства")
    }

    @Test("Сверху вниз в два столбца: первая строка — правый столбец")
    func downColumns() {
        let lines = [
            Self.line("OF DARKNESS", 0.500, 0.10, 0.014, 0.20, .down),
            Self.line("THE LEFT HAND", 0.518, 0.10, 0.014, 0.22, .down),
        ]
        let spines = ShelfSpines.group(lines, imageSize: Self.size)
        #expect(spines.map(\.text) == ["THE LEFT HAND OF DARKNESS"])
    }

    @Test("Соседние тонкие книги не сливаются; книга, разорванная далеко по высоте, — тоже")
    func neighbours() {
        let lines = [
            Self.line("Солярис", 0.100, 0.10, 0.012, 0.20, .up),
            Self.line("Непобедимый", 0.112 + 0.008, 0.10, 0.012, 0.25, .up),
            // На другой полке почти под первой книгой — дальше трети снимка по высоте.
            Self.line("Эдем", 0.100, 0.75, 0.012, 0.10, .up),
        ]
        let spines = ShelfSpines.group(lines, imageSize: Self.size)
        #expect(spines.map(\.text) == ["Солярис", "Непобедимый", "Эдем"])
        #expect(spines.map(\.row) == [0, 0, 1])
    }

    @Test("Запрос: автор по имени, инициалам и мелкому шрифту; издательство и номер тома — прочь")
    func query() throws {
        let spines = ShelfSpines.group(Self.fixture, imageSize: Self.size)
        let first = try #require(SpineQuery.make(spines[0]))
        #expect(first.author == "Сергей Лукьяненко")
        #expect(first.title == "Лабиринт отражений")
        #expect(first.searchText == "Лабиринт отражений Сергей Лукьяненко")
        #expect(first.lines == ["Сергей Лукьяненко", "Лабиринт отражений"], "«АСТ» — издательство")

        let second = try #require(SpineQuery.make(spines[1]))
        #expect(second.author == "Михаил Булгаков")
        #expect(second.title == "Мастер и Маргарита")

        let english = try #require(SpineQuery.make(spines[2]))
        #expect(english.author == "URSULA K. LE GUIN")
        #expect(english.searchText == "THE LEFT HAND OF DARKNESS URSULA LE GUIN", "инициалы — прочь из запроса")

        let single = try #require(SpineQuery.make(spines[3]))
        #expect(single.author == nil, "одна строка — ищем целиком")
        #expect(single.searchText == "Стругацкие Пикник на обочине")

        let noisy = ShelfSpine(id: 0, lines: [
            Self.line("ЭКСМО", 0.1, 0.1, 0.01, 0.05, .up), Self.line("Том 2", 0.1, 0.2, 0.01, 0.05, .up),
            Self.line("Пикник на обочине", 0.1, 0.3, 0.015, 0.2, .up),
            Self.line("Аркадий и Борис Стругацкие", 0.1, 0.55, 0.012, 0.2, .up),
            Self.line("ISBN 978-5-04-089478-9", 0.1, 0.8, 0.01, 0.1, .up),
        ], box: .zero, orientation: .up, row: 0)
        let cleaned = try #require(SpineQuery.make(noisy))
        #expect(cleaned.lines == ["Пикник на обочине", "Аркадий и Борис Стругацкие"])
        #expect(cleaned.author == "Аркадий и Борис Стругацкие")
        #expect(cleaned.title == "Пикник на обочине")

        let empty = ShelfSpine(id: 0, lines: [Self.line("АСТ", 0.1, 0.1, 0.01, 0.01, .horizontal)], box: .zero,
                               orientation: .horizontal, row: 0)
        #expect(SpineQuery.make(empty) == nil, "одно издательство — искать нечего")
    }

    static func candidate(_ title: String, _ authors: [String], id: String = UUID().uuidString, popularity: Int = 0) -> MetadataCandidate {
        MetadataCandidate(source: .fantLab, remoteID: id, title: title, authors: authors, popularity: popularity)
    }

    @Test("Уверенность: слова названия на корешке, фамилия, опечатка распознавания")
    func scoring() throws {
        let spine = SpineQuery(lines: ["Сергей Лукьяненко", "Лабиринт отражении"], title: "Лабиринт отражении",
                               author: "Сергей Лукьяненко")
        let right = Self.candidate("Лабиринт отражений", ["Сергей Лукьяненко"], id: "1242")
        let wrong = Self.candidate("Лабиринт", ["Иван Петров"], id: "9", popularity: 1000)
        let sameTitleOtherAuthor = Self.candidate("Лабиринт отражений", ["Пётр Сидоров"], id: "7")
        #expect(ShelfMatch.score(right, query: spine) > 0.95, "«отражении» — та же книга с опечаткой")
        #expect(ShelfMatch.score(wrong, query: spine) < ShelfMatch.checkThreshold)
        #expect(ShelfMatch.score(sameTitleOtherAuthor, query: spine) < ShelfMatch.checkThreshold,
                "автор на корешке другой — не отмечаем")
        let best = try #require(ShelfMatch.best([wrong, sameTitleOtherAuthor, right], query: spine))
        #expect(best.candidate.remoteID == "1242")

        let titleOnly = SpineQuery(lines: ["Пикник на обочине"], title: "Пикник на обочине", author: nil)
        #expect(ShelfMatch.score(Self.candidate("Пикник на обочине", ["Аркадий и Борис Стругацкие"]), query: titleOnly)
                >= ShelfMatch.checkThreshold, "только название на корешке — тоже находим")
        #expect(ShelfMatch.distance("отражений", "отражении") == 1)
        #expect(!ShelfMatch.similar("мир", "мор"), "короткие слова — только точно")
    }

    @Test("Уже на полке: бумажная, электронная; книга, найденная дважды, — один раз")
    func presenceAndDuplicates() {
        let ebook = BookRecord(title: "Лабиринт отражений", authors: ["Лукьяненко Сергей"], format: .fb2, fileName: "b.fb2",
                               fileSize: 1, contentHash: "h1", hasCover: false)
        let paper = PaperBook(title: "Мастер и Маргарита", authors: ["Михаил Булгаков"])
        let key = { (title: String, author: String) in BookMatching.Key(title: title, authors: [author]) }
        #expect(ShelfMatch.presence(key("Лабиринт отражений", "Сергей Лукьяненко"), books: [ebook], paper: [paper])
                == ShelfMatch.Presence(ebook: ebook.id))
        #expect(ShelfMatch.presence(key("Мастер и Маргарита", "Булгаков"), books: [ebook], paper: [paper])
                == ShelfMatch.Presence(paper: paper.id))
        #expect(ShelfMatch.presence(key("Солярис", "Лем"), books: [ebook], paper: [paper]).isEmpty)
        #expect(ShelfMatch.presence(key("Мастер и Маргарита", "Булгаков"), books: [paper.placeholderRecord], paper: []).isEmpty,
                "заглушка бумажной книги — не электронная копия")

        let drop = ShelfMatch.duplicates([(0, "fantLab:1", 0.7), (1, "fantLab:2", 0.9), (2, "fantLab:1", 0.95), (3, nil, 0)])
        #expect(drop == [0])
    }
}

@Suite("Бумажные книги: сессии, статистика, итоги")
struct PaperReadingTests {
    static let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    @Test("Таймер: пауза, продолжение, остановка; страницы — в сессию, закладка — в книгу")
    func timer() throws {
        var book = PaperBook(title: "Лабиринт отражений", authors: ["Сергей Лукьяненко"], pageCount: 448)
        book.currentPage = 120
        var timer = PaperTimer(bookID: book.id, startPage: PaperReading.startPage(of: book), now: Self.t0)
        #expect(timer.isRunning)
        timer.pause(at: Self.t0 + 600)
        #expect(timer.elapsed(at: Self.t0 + 5000) == 600, "на паузе время стоит")
        timer.resume(at: Self.t0 + 1200)
        #expect(timer.elapsed(at: Self.t0 + 1800) == 1200)
        #expect(timer.timerStart(at: Self.t0 + 1800) == Self.t0 + 600)

        let session = try #require(PaperReading.session(timer: timer, endPage: 160, pageCount: 448, now: Self.t0 + 1800))
        #expect(session.id == timer.id && session.bookID == book.id)
        #expect(session.activeSeconds == 1200)
        #expect(session.pagesForward == 40)
        #expect(session.charactersRead == 0)
        #expect(session.paper == PaperSessionPages(from: 120, to: 160, total: 448))
        #expect(session.kind(isAudio: false) == .paper)
        #expect(abs(session.endProgression - 160.0 / 448) < 1e-9)
        #expect(session.endedAt == Self.t0 + 1800)

        book = PaperReading.apply(session, to: book)
        #expect(book.currentPage == 160)
        #expect(book.pageUpdatedAt == Self.t0 + 1800)
        #expect(book.startedAt == Self.t0)
        #expect(book.isReading && !book.isFinished)

        // Задним числом — вчера, до последней сессии: закладка назад не едет, начало — раньше.
        let yesterday = try #require(PaperReading.manualSession(
            bookID: book.id, startedAt: Self.t0 - 86400, minutes: 40, fromPage: 80, toPage: 120, pageCount: nil))
        #expect(yesterday.activeSeconds == 2400 && yesterday.pagesForward == 40)
        book = PaperReading.apply(yesterday, to: book)
        #expect(book.currentPage == 160)
        #expect(book.startedAt == Self.t0 - 86400)

        // Дочитал: страница за концом — конец книги.
        let last = try #require(PaperReading.manualSession(
            bookID: book.id, startedAt: Self.t0 + 7200, minutes: 90, fromPage: 400, toPage: 500, pageCount: 448))
        #expect(last.paper?.to == 448)
        book = PaperReading.apply(last, to: book)
        #expect(book.isFinished && book.progression == 1)
        #expect(book.finishedAt == last.endedAt)

        #expect(PaperReading.manualSession(bookID: book.id, startedAt: Self.t0, minutes: 0, fromPage: 5, toPage: 5, pageCount: nil) == nil,
                "ни минут, ни страниц — не сессия")
    }

    @Test("Забытый таймер: поправленное время — и сессия кончается тогда же")
    func forgottenTimer() throws {
        let timer = PaperTimer(bookID: UUID(), startPage: 10, now: Self.t0)
        let morning = Self.t0 + 11 * 3600
        #expect(timer.isSuspicious(at: morning))
        let session = try #require(PaperReading.session(timer: timer, endPage: 30, pageCount: nil, seconds: 3600, now: morning))
        #expect(session.activeSeconds == 3600)
        #expect(session.endedAt == Self.t0 + 3600)
        #expect(session.paper == PaperSessionPages(from: 10, to: 30, total: nil))
        #expect(session.endProgression == 0, "страниц в книге не знаем — доли нет")
    }

    @Test("Время без страниц: сессия пишется, закладка книги не сбрасывается")
    func sessionWithoutPages() throws {
        var book = PaperBook(title: "Пикник на обочине", authors: ["Аркадий Стругацкий"], pageCount: 200)
        book.currentPage = 90
        book.pageUpdatedAt = Self.t0
        let session = try #require(PaperReading.manualSession(
            bookID: book.id, startedAt: Self.t0 + 3600, minutes: 25, fromPage: nil, toPage: nil, pageCount: nil))
        #expect(session.activeSeconds == 1500 && session.pagesForward == 0)
        #expect(session.kind(isAudio: false) == .paper)
        book = PaperReading.apply(session, to: book)
        #expect(book.currentPage == 90 && book.pageUpdatedAt == Self.t0)
        #expect(!book.isFinished)
    }

    static func screenSession(book: UUID, at date: Date) -> ReadingSession {
        ReadingSession(bookID: book, startedAt: date, endedAt: date + 1800, activeSeconds: 1800, pagesForward: 30,
                       charactersRead: 54000, startProgression: 0.1, endProgression: 0.2)
    }

    @Test("Темп по знакам бумагу не считает; дни, серия и книги — считают")
    func stats() throws {
        let ebook = UUID()
        let screen = Self.screenSession(book: ebook, at: Self.t0)
        let pace = try #require(ReadingStats.charactersPerSecond([screen]))
        let paper = try #require(PaperReading.manualSession(bookID: UUID(), startedAt: Self.t0 + 86400, minutes: 60,
                                                            fromPage: 1, toPage: 41, pageCount: 300))
        #expect(ReadingStats.charactersPerSecond([screen, paper]) == pace)
        let days = ReadingStats.days([screen, paper], count: 2, now: Self.t0 + 86400, calendar: Self.utc)
        #expect(days.map(\.seconds) == [1800, 3600])
        #expect(ReadingStats.streak([screen, paper], now: Self.t0 + 86400, calendar: Self.utc) == 2)
        #expect(ReadingStats.books([paper]).first?.pages == 40)
        #expect(ReadingDiary.pages(paper) == 40, "страницы бумаги — как есть, не условные по знакам")
    }

    @Test("Итоги года: бумажная — своим видом, время, страницы и счёт прочитанного")
    func yearRecap() throws {
        var book = PaperBook(title: "Мастер и Маргарита", authors: ["Михаил Булгаков"], pageCount: 480)
        let first = try #require(PaperReading.manualSession(bookID: book.id, startedAt: Self.t0, minutes: 60,
                                                            fromPage: 0, toPage: 200, pageCount: 480))
        let second = try #require(PaperReading.manualSession(bookID: book.id, startedAt: Self.t0 + 86400, minutes: 90,
                                                             fromPage: 200, toPage: 480, pageCount: 480))
        book = PaperReading.apply(second, to: PaperReading.apply(first, to: book))
        let year = Self.utc.component(.year, from: Self.t0)
        let recap = YearRecap.make(period: .year(year), books: [], sessions: [first, second], paper: [book], calendar: Self.utc)
        #expect(abs(recap.readingSeconds - 9000) < 0.001)
        #expect(recap.pages == 480)
        #expect(recap.finished.map(\.kind) == [.paper])
        #expect(recap.finished.first?.book.title == "Мастер и Маргарита")
        #expect(recap.kinds.map(\.kind) == [.paper])
        #expect(recap.kinds.first?.finished == 1)
        #expect(recap.pace == nil, "темп по знакам — только у экранных книг")
        #expect(YearRecap.finishedCount(year: year, books: [], sessions: [first, second], history: [], paper: [book],
                                        calendar: Self.utc) == 1)
        #expect(YearRecap.months(year: year, books: [], sessions: [], history: [], paper: [book], calendar: Self.utc)
                == [Self.utc.component(.month, from: book.finishedAt!)])
        #expect(YearRecap.years(sessions: [], history: [], paper: [book], now: Self.t0, calendar: Self.utc) == [year])
    }

    @Test("Экспорт статистики: сессии с видом «paper», строка книги, Goodreads со страницами")
    func export() throws {
        var book = PaperBook(title: "Ночной Дозор", authors: ["Сергей Лукьяненко"], isbn: "9785170844074", pageCount: 448)
        book.publisher = "АСТ"
        let session = try #require(PaperReading.manualSession(bookID: book.id, startedAt: Self.t0, minutes: 30,
                                                              fromPage: 0, toPage: 40, pageCount: 448))
        book = PaperReading.apply(session, to: book)
        let input = StatsExport.Input(books: [], sessions: [session], paper: [book], deviceName: "iPhone")
        let document = StatsExport.document(input, period: .all, now: Self.t0, calendar: Self.utc)
        let row = try #require(document.sessions.first)
        #expect(row.kind == "paper" && row.format == "paper")
        #expect(row.title == "Ночной Дозор")
        #expect(row.pagesTurned == 40 && row.conventionalPages == 40)
        let bookRow = try #require(document.books.first)
        #expect(bookRow.format == "paper" && bookRow.status == "reading" && bookRow.minutes == 30)
        #expect(document.days.first?.books == ["Ночной Дозор"])

        let csv = String(decoding: StatsExport.goodreadsCSV(input, calendar: Self.utc), as: UTF8.self)
        let line = try #require(csv.components(separatedBy: "\r\n").dropFirst().first)
        #expect(line.contains("Ночной Дозор"))
        #expect(line.contains(",АСТ,,448,"), "издательство и число страниц издания")
        #expect(line.hasSuffix(",currently-reading,,,,0,1"), "экземпляр есть")
    }

    @Test("Вид сессии: бумага главнее остального")
    func kind() {
        var session = ReadingSession(bookID: UUID(), startedAt: Self.t0, activeSeconds: 100)
        session.paper = PaperSessionPages(from: 1, to: 2)
        #expect(session.kind(isAudio: true) == .paper)
        let decoded = try? JSONDecoder().decode(ReadingSession.self, from: JSONEncoder().encode(session))
        #expect(decoded?.paper == session.paper)
    }
}

@Suite("Бумажные книги: выдачи, слияние, синхронизация, полки")
struct PaperLibraryTests {
    static let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    @Test("Выдать, напомнить через N недель утром, вернуть; повторная выдача закрывает прежнюю")
    func loans() throws {
        let book = PaperBook(title: "Солярис", authors: ["Станислав Лем"])
        let lent = PaperLoans.lend(book, to: "  Лена ", at: Self.t0, remindAfterWeeks: 3)
        let loan = try #require(lent.openLoan)
        #expect(loan.borrower == "Лена")
        let date = try #require(PaperLoans.reminderDate(loan, calendar: Self.utc))
        #expect(Self.utc.dateComponents([.hour, .minute], from: date) == DateComponents(hour: 10, minute: 0))
        #expect(Self.utc.dateComponents([.day], from: Self.utc.startOfDay(for: Self.t0), to: Self.utc.startOfDay(for: date)).day == 21)

        let reminders = PaperLoans.reminders([lent], now: Self.t0, calendar: Self.utc)
        #expect(reminders.count == 1)
        #expect(reminders[0].id.hasPrefix("paper-loan-\(loan.id.uuidString)-"))
        #expect(reminders[0].borrower == "Лена" && reminders[0].title == "Солярис")
        #expect(PaperLoans.reminders([lent], now: date + 1, calendar: Self.utc).isEmpty, "срок прошёл — уже напомнили")
        #expect(PaperLoans.isOverdue(loan, now: date + 1, calendar: Self.utc))
        #expect(!PaperLoans.isOverdue(loan, now: Self.t0, calendar: Self.utc))

        let diff = PaperLoans.diff(pending: ["paper-loan-old-20260101", "deadline-x"], wanted: reminders)
        #expect(diff.remove == ["paper-loan-old-20260101"], "чужие напоминания не трогаем")
        #expect(diff.add == reminders)
        #expect(PaperLoans.diff(pending: reminders.map(\.id), wanted: reminders).add.isEmpty)

        let again = PaperLoans.lend(lent, to: "Саша", at: Self.t0 + 86400, remindAfterWeeks: nil)
        #expect(again.loans?.count == 2)
        #expect(again.openLoan?.borrower == "Саша")
        #expect(PaperLoans.reminders([again], now: Self.t0, calendar: Self.utc).isEmpty, "без срока — без напоминания")

        let back = PaperLoans.markReturned(again, at: Self.t0 + 2 * 86400)
        #expect(back.openLoan == nil)
        #expect(PaperLoans.lent([back, lent]).map(\.loan.borrower) == ["Лена"])
        #expect(PaperBooks.sections([back, lent]).lent.map(\.id) == [lent.id])
    }

    @Test("Слияние: выдача с телефона и «вернули» с Mac не теряют друг друга; страница — свежая")
    func merge() throws {
        var base = PaperBook(title: "Пикник на обочине", authors: ["Стругацкие"], addedAt: Self.t0)
        base.pageCount = 200
        // Телефон: выдал Лене.
        let phone = PaperLoans.lend(base, to: "Лена", at: Self.t0 + 100, remindAfterWeeks: 2)
        let loanID = try #require(phone.openLoan?.id)
        // Mac: прочитал до 50-й позже и поправил название — правка книги свежее.
        var mac = base
        mac.currentPage = 50
        mac.pageUpdatedAt = Self.t0 + 50
        mac.title = "Пикник на обочине (1972)"
        mac.updatedAt = Self.t0 + 200
        var merged = PaperBooks.merged([[phone], [mac]], deleted: [[:], [:]]).items
        #expect(merged.count == 1)
        #expect(merged[0].title == "Пикник на обочине (1972)")
        #expect(merged[0].openLoan?.id == loanID, "выдача с телефона не потерялась")
        #expect(merged[0].currentPage == 50)

        // Mac отмечает «вернули», телефон тем временем читает дальше.
        var returned = PaperLoans.markReturned(merged[0], at: Self.t0 + 300)
        returned.updatedAt = Self.t0 + 300
        var reading = merged[0]
        reading.currentPage = 80
        reading.pageUpdatedAt = Self.t0 + 400
        reading.updatedAt = Self.t0 + 250
        merged = PaperBooks.merged([[reading], [returned]], deleted: [[:], [:]]).items
        #expect(merged[0].openLoan == nil, "возврат свежее выдачи")
        #expect(merged[0].currentPage == 80, "страница — по времени записи, а не по правке книги")

        let gone = PaperBooks.merged([[reading]], deleted: [[reading.id: Self.t0 + 500]])
        #expect(gone.items.isEmpty)
        #expect(PaperBooks.merged([[reading]], deleted: [[reading.id: Self.t0 + 100]]).items.count == 1,
                "удалили раньше последней правки — книга остаётся")
    }

    @Test("Связь с электронной копией: ставится сама, не стирается чужим файлом, «не та» — помнится")
    func links() {
        let paper = PaperBook(title: "Солярис", authors: ["Станислав Лем"])
        let ebook = WishlistTests.book("СОЛЯРИС", ["Лем Станислав"], hash: "h1")
        let result = PaperBooks.linked([paper], with: [ebook], now: Self.t0)
        #expect(result.linked == [paper.id])
        #expect(result.items[0].ebookHash == "h1")
        #expect(PaperBooks.linked(result.items, with: [ebook]).linked.isEmpty, "уже связана")

        var remote = paper
        remote.ebookHash = "h-other-device"
        #expect(PaperBooks.linked([remote], with: [ebook]).items[0].ebookHash == "h-other-device",
                "связь с файлом другого устройства не меняется")

        let unlinked = PaperBooks.unlink(result.items[0], now: Self.t0)
        #expect(unlinked.ebookHash == nil && unlinked.unlinkedHashes == ["h1"])
        #expect(PaperBooks.linked([unlinked], with: [ebook]).linked.isEmpty)
        #expect(PaperBooks.linked([unlinked], with: [ebook, WishlistTests.book("Солярис", ["Лем"], hash: "h2")]).items[0].ebookHash == "h2")
    }

    @Test("Хранилище: бумажная книга связывается при импорте и забирает запись «Хочу прочитать»")
    func store() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let wish = try await store.saveWishlistItem(WishlistItem(title: "Мёртвые души", authors: ["Николай Гоголь"]))
        var paper = try await store.savePaperBook(PaperBook(title: "Мертвые души", authors: ["Гоголь Н. В."], pageCount: 352))
        let item = try #require(await store.wishlist().first { $0.id == wish.id })
        #expect(item.isShelved, "купил бумажную — запись уходит из списка")
        #expect(item.shelvedHash == paper.placeholderHash)
        #expect(paper.ebookHash == nil)

        let file = CorpusTests.directory.appendingPathComponent("epub-basic.epub")
        guard case .imported(var record) = try await store.importBook(from: file) else {
            Issue.record("книга не добавилась")
            return
        }
        record.title = "Мёртвые души"
        record.authors = ["Николай Гоголь"]
        try await store.update(record)
        paper = try #require(await store.paperBook(paper.id))
        #expect(paper.ebookHash == record.contentHash)

        // Сессия: в статистику и в закладку.
        let session = try #require(PaperReading.manualSession(bookID: paper.id, startedAt: Self.t0, minutes: 25,
                                                              fromPage: 0, toPage: 30, pageCount: nil))
        let after = try await store.recordPaperSession(session)
        #expect(after?.currentPage == 30 && after?.pageCount == 352)
        #expect(await store.paperSessions(paper.id).map(\.id) == [session.id])
        await store.deletePaperSession(session.id)
        #expect(await store.readingSessions().isEmpty)

        try await store.deletePaperBooks([paper.id])
        #expect(await store.paperBooks().isEmpty)
        #expect(await store.deletedPaperBooks()[paper.id] != nil)
    }

    @Test("Синхронизация: книга с выдачей переезжает, удаление — тоже; старая версия поле не видит")
    func sync() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paper-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let transport = FolderSyncTransport(root: base.appendingPathComponent("shared"))
        let phone = LibraryStore(root: base.appendingPathComponent("phone"))
        let mac = LibraryStore(root: base.appendingPathComponent("mac"))
        let phoneEngine = SyncEngine(store: phone, transport: transport, device: SyncDevice(id: "phone", name: "iPhone"))
        let macEngine = SyncEngine(store: mac, transport: transport, device: SyncDevice(id: "mac", name: "Mac"))

        let saved = try await phone.savePaperBook(PaperLoans.lend(
            PaperBook(title: "Ночной Дозор", authors: ["Сергей Лукьяненко"], isbn: "9785170844074"),
            to: "Лена", remindAfterWeeks: 4))
        try await phoneEngine.syncCollections()
        #expect(try await macEngine.syncCollections())
        #expect(await mac.paperBooks().first?.openLoan?.borrower == "Лена")

        // Старая версия: лишнее поле в общем файле не мешает прочитать остальное.
        struct OldLibraryState: Decodable {
            var deviceID: String
            var collections: [SyncedCollection]
            var wishlist: [WishlistItem]?
        }
        let state = await SyncEngine.libraryState(of: phone, device: SyncDevice(id: "phone", name: "iPhone"))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(OldLibraryState.self, from: encoder.encode(state))
        #expect(old.deviceID == "phone")
        let current = try decoder.decode(LibrarySyncState.self, from: encoder.encode(LibrarySyncState(
            deviceID: "old", deviceName: "Old", collections: [], deleted: [:])))
        #expect(current.paperBooks == nil, "копия старой версии — без бумажных книг, ничего не стирает")

        try await mac.deletePaperBooks([saved.id])
        try await macEngine.syncCollections()
        try await phoneEngine.syncCollections()
        #expect(await phone.paperBooks().isEmpty)
        #expect(try await phoneEngine.syncCollections() == false, "второй проход — без изменений")
    }

    @Test("Умная полка «Бумажная»: бумажные книги и книги с бумажным экземпляром")
    func smartShelf() throws {
        var paper = PaperBook(title: "Солярис", authors: ["Станислав Лем"], pageCount: 200)
        paper.currentPage = 50
        paper.rating = 5
        let ebook = WishlistTests.book("Солярис", ["Лем"], hash: "h1")
        let other = WishlistTests.book("Эдем", ["Лем"], hash: "h2")
        var context = SmartShelfContext()
        context.paperCopies = ["h1"]
        let shelf = SmartCollection(name: "На бумаге", rules: [.paper])
        #expect(shelf.matches(ebook, context: context))
        #expect(!shelf.matches(other, context: context))
        #expect(shelf.paperBooks([paper]).map(\.id) == [paper.id])

        let reading = SmartCollection(name: "Читаю", rules: [.status(.reading), .author("Лем")])
        #expect(reading.matches(paper: paper, now: Self.t0))
        #expect(!SmartCollection(name: "EPUB", rules: [.format(.epub)]).matches(paper: paper))
        #expect(SmartCollection(name: "Любимые", rules: [.ratingAtLeast(5)]).matches(paper: paper))
        #expect(!SmartCollection(name: "Цитаты", rules: [.hasQuotes]).matches(paper: paper))

        let encoder = JSONEncoder()
        let decoded = try JSONDecoder().decode(SmartCollection.self, from: encoder.encode(shelf))
        #expect(decoded.rules == [.paper])
        #expect(SmartCollection.Condition.paper.defaultRule == .paper)
    }
}

@Suite("Бумажные книги: карточка по ISBN (подменённая сеть)")
struct PaperCatalogTests {
    @Test("Русское издание — FantLab: страницы, издательство, год, обложка издания")
    func fantLab() async throws {
        let isbn = "9785170844074"
        MetadataStub.set(PaperCatalog.fantLabEditionsURL(isbn), try MetadataLookupTests.fixture("fantlab-editions-9785170844074.json"))
        MetadataStub.set(PaperCatalog.fantLabEditionURL(122505), try MetadataLookupTests.fixture("fantlab-edition-122505.json"))
        let lookup = MetadataLookup(client: MetadataLookupTests.client(nil))
        let cards = try await PaperCatalog.cards(isbn: isbn, lookup: lookup)
        let card = try #require(cards.first)
        #expect(card.title == "Ночной Дозор")
        #expect(card.authors == ["Сергей Лукьяненко"])
        #expect(card.pageCount == 448 && card.year == 2014 && card.publisher == "АСТ")
        #expect(card.language == "ru")
        #expect(card.coverURL?.absoluteString.hasPrefix("https://fantlab.ru/images/editions/big/122505") == true)
        #expect(card.link?.absoluteString == "https://fantlab.ru/edition122505")
        #expect(card.source == .fantLab)

        let book = PaperBooks.make(from: card, now: Date(timeIntervalSince1970: 0))
        #expect(book.isbn == isbn && book.pageCount == 448 && book.publisher == "АСТ")
        #expect(try PaperCatalog.parseFantLabEditions(MetadataLookupTests.fixture("fantlab-editions-9785170844074.json"),
                                                      isbn: "9785170254767").isEmpty, "ISBN не того издания — мимо")
    }

    @Test("Иностранное — Open Library: работа из поиска, страницы и обложка — из издания")
    func openLibrary() async throws {
        let isbn = "9780547928227"
        MetadataStub.set(OpenLibrary.isbnURL(isbn), try MetadataLookupTests.fixture("openlibrary-isbn-9780547928227.json"))
        MetadataStub.set(PaperCatalog.openLibraryEditionURL(isbn), try MetadataLookupTests.fixture("openlibrary-edition-9780547928227.json"))
        let lookup = MetadataLookup(client: MetadataLookupTests.client(nil))
        let card = try #require(try await PaperCatalog.cards(isbn: isbn, lookup: lookup).first)
        #expect(card.title == "The Hobbit")
        #expect(card.authors == ["J.R.R. Tolkien"])
        #expect(card.pageCount == 300 && card.publisher == "Mariner Books" && card.year == 2012)
        #expect(card.language == "en")
        #expect(card.coverURL == OpenLibrary.coverURL(12003329, size: "M"), "обложка этого издания, а не работы")
        #expect(card.link == OpenLibrary.pageURL("/works/OL27482W"))

        #expect(PaperCatalog.pages(fromPagination: "xii, 310 p.") == 310)
        #expect(PaperCatalog.year("Jul 26, 1974") == 1974)
    }

    @Test("Ни один источник не знает ISBN — пусто, а не ошибка")
    func notFound() async throws {
        let isbn = "9791000000015"
        MetadataStub.set(OpenLibrary.isbnURL(isbn), Data(#"{"docs": []}"#.utf8))
        MetadataStub.set(PaperCatalog.fantLabEditionsURL(isbn), Data(#"{"matches": [], "total_found": 0}"#.utf8))
        let lookup = MetadataLookup(client: MetadataLookupTests.client(nil))
        #expect(try await PaperCatalog.cards(isbn: isbn, lookup: lookup).isEmpty)
    }
}
