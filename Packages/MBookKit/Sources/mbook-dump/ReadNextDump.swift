import Foundation
import MBookDomain
import MBookLibrary

/// «Что почитать» из консоли (ADR-121): выдача с причинами для заданного запроса — на
/// настоящей библиотеке или на синтетической полке, и время подбора.
///
///     mbook-dump --read-next корень|--synth N [--time 15|30|60|evening|any]
///                [--mood lighter,serious,shorter,continue,series,foreign]
///                [--format text,audio,comic] [--more N] [--vectors] [--language ru]
///
/// `--more N` — ещё N страниц «Ещё варианты»; `--vectors` — посчитать векторы аннотаций
/// моделью устройства (во временную папку), как в приложении.
enum ReadNextDump {
    static func run(_ arguments: [String]) async throws {
        var rest = arguments.dropFirst()
        var root: String?
        var synth: Int?
        var request = ReadNextRequest()
        var more = 0
        var vectors = false
        var language: String?
        while let argument = rest.popFirst() {
            switch argument {
            case "--synth": synth = rest.popFirst().flatMap(Int.init)
            case "--time":
                let value = rest.popFirst() ?? ""
                request.time = ["15": .quarter, "30": .halfHour, "60": .hour, "evening": .evening, "any": .any][value] ?? .any
            case "--mood":
                let names = (rest.popFirst() ?? "").split(separator: ",").map(String.init)
                for name in names {
                    let mood = name == "continue" ? ReadNextRequest.Mood.continueStarted : ReadNextRequest.Mood(rawValue: name)
                    if let mood, !request.moods.contains(mood) { request.toggle(mood) }
                }
            case "--format":
                let names = (rest.popFirst() ?? "").split(separator: ",").map(String.init)
                for format in names.compactMap(ReadNextRequest.Format.init(rawValue:)) { request.toggle(format) }
            case "--more": more = rest.popFirst().flatMap(Int.init) ?? 0
            case "--vectors": vectors = true
            case "--language": language = rest.popFirst()
            default: root = argument
            }
        }

        let books: [BookRecord]
        var context: ReadNextContext
        if let synth {
            books = syntheticShelf(count: synth)
            context = ReadNextContext(readerLanguage: language ?? "ru")
            context.vectors = syntheticVectors(books)
            print("синтетическая полка: \(books.count) книг, векторов аннотаций \(context.vectors.count)")
        } else if let root {
            let store = LibraryStore(root: URL(fileURLWithPath: root))
            books = await store.books()
            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            context = await store.readNextContext(readerLanguage: language ?? Locale.current.language.languageCode?.identifier ?? "ru")
            print(String(format: "библиотека: %d книг, контекст (сессии, главы начатых, история) %.1f мс ЦП",
                         books.count, cpu(since: start)))
            if vectors {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-dump-vectors")
                let cache = AnnotationVectors(directory: directory)
                let liked = books.filter { $0.isFinished && ($0.rating ?? 0) >= 4 }
                let started = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
                let count = await cache.compute(for: liked + books.filter { !$0.isFinished }, limit: 600)
                context.vectors = await cache.vectors(for: books)
                print(String(format: "векторы аннотаций: посчитано %d, всего %d, %.0f мс ЦП", count, context.vectors.count,
                             cpu(since: started)))
            }
        } else {
            print("укажите корень библиотеки или --synth N")
            return
        }

        print("запрос: \(describe(request))")
        let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let ranking = ReadNext.rank(books, request: request, context: context)
        print(String(format: "подходит %d, спрятано %d; подбор %.1f мс ЦП", ranking.matching, ranking.hidden, cpu(since: start)))
        var shown = Set<UUID>()
        var page = 0
        repeat {
            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let result = ranking.page(excluding: shown)
            let elapsed = cpu(since: start)
            print(String(format: page == 0 ? "— выдача (%.2f мс ЦП)" : "— ещё варианты (%.2f мс ЦП)", elapsed))
            if let empty = result.empty {
                print("пусто: \(empty)")
                break
            }
            for pick in result.picks {
                shown.insert(pick.id)
                let minutes = pick.minutesLeft.map { " · до конца ~" + ReadNextText.duration(minutes: ReadNextText.rounded(minutes: $0)) } ?? ""
                print(String(format: "%2d. «%@» — %@ [%@%@] %.2f", shown.count, pick.book.title, pick.book.authorLine,
                             pick.kind.rawValue, minutes, pick.score))
                for reason in pick.reasons { print("      · \(reason.text)") }
                if pick.remindsBeforeReading { print("      (откроется с «Напомнить перед чтением»)") }
            }
            page += 1
        } while page <= more

        if synth != nil {
            // Несколько запросов по пять прогонов: подбор целиком и страница из готового.
            let requests = [
                ReadNextRequest(), ReadNextRequest(time: .halfHour, moods: [.lighter, .shorter]),
                ReadNextRequest(time: .evening, moods: [.serious, .series], formats: [.text]),
                ReadNextRequest(time: .hour, moods: [.continueStarted, .foreign]),
            ]
            for request in requests {
                let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
                var pages = 0.0
                for _ in 0..<5 {
                    let ranking = ReadNext.rank(books, request: request, context: context)
                    let paging = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
                    let first = ranking.page()
                    _ = ranking.page(excluding: Set(first.picks.map(\.id)))
                    pages += cpu(since: paging)
                }
                print(String(format: "  %@: подбор %.1f мс ЦП, страница %.2f мс", describe(request), (cpu(since: start) - pages) / 5,
                             pages / 10))
            }
        }
    }

    static func cpu(since start: UInt64) -> Double {
        Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 1e6
    }

    static func describe(_ request: ReadNextRequest) -> String {
        let moods = ReadNextRequest.Mood.allCases.filter(request.moods.contains).map(\.title)
        let formats = ReadNextRequest.Format.allCases.filter(request.formats.contains).map(\.title)
        return "время \(request.time.title); настроение: \(moods.isEmpty ? "любое" : moods.joined(separator: ", "));"
            + " вид: \(formats.isEmpty ? "любой" : formats.joined(separator: ", "))"
    }

    /// Полка: авторы, циклы, жанры, оценки, начатые и брошенные, аудио и комиксы — детерминированно.
    static func syntheticShelf(count: Int) -> [BookRecord] {
        let genres = ["фантастика", "детектив", "юмор", "философия", "история", "роман", "фэнтези", "триллер",
                      "поэзия", "классическая проза", "биография", "приключения", "антиутопия", "психология",
                      "научно-популярное", "любовный роман", "хоррор", "магический реализм", "киберпанк", "сказки"]
        var state: UInt64 = 42
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(max(bound, 1)))
        }
        let now = Date()
        return (0..<count).map { index in
            let roll = next(100)
            let format: BookFormat = roll < 5 ? .audio : roll < 10 ? .cbz : roll < 14 ? .pdf : .epub
            var record = BookRecord(
                title: "Книга \(index)", authors: ["Автор \(next(count / 6 + 1))"],
                series: index % 7 == 0 ? "Цикл \(next(count / 20 + 1))" : nil, seriesIndex: Double(next(6) + 1),
                language: roll < 8 ? "en" : "ru", format: format, fileName: "book", fileSize: 20_000 + next(2_000_000),
                contentHash: "synth\(index)", hasCover: true,
                addedAt: now.addingTimeInterval(-Double(next(900) + 1) * 86400),
                openedAt: roll < 40 ? now.addingTimeInterval(-Double(next(600) + 1) * 86400) : nil,
                progression: roll < 25 ? Double(next(95) + 2) / 100 : 0
            )
            record.tags = [genres[next(genres.count)], genres[next(genres.count)]]
            if roll >= 85 {
                record.finishedAt = now.addingTimeInterval(-Double(next(800) + 1) * 86400)
                record.rating = next(5) + 1
                record.progression = 1
            }
            if format.isAudio { record.audioDuration = Double(3600 + next(40) * 1800) }
            return record
        }
    }

    /// Векторы у половины книг (512 чисел, длина 1) — чтобы в замер попал второй проход сходства.
    static func syntheticVectors(_ books: [BookRecord]) -> [UUID: [Float]] {
        var result: [UUID: [Float]] = [:]
        for (index, book) in books.enumerated() where index % 2 == 0 {
            let vector = (0..<512).map { Float(sin(Double(index * 7 + $0))) }
            let length = sqrt(vector.reduce(0) { $0 + $1 * $1 })
            result[book.id] = vector.map { $0 / length }
        }
        return result
    }
}
