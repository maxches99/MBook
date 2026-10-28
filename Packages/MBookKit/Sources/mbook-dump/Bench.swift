import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
import MBookSearch
import MBookTypeset

/// `mbook-dump --bench книга [--runs N] [--query слово]…` — замер бюджетов ARCHITECTURE §4.6
/// (ADR-061): каждый замер повторяется, в таблице медиана прогонов и разброс «лучший–худший».
/// Колонка и кегль — как на iPhone 17 по умолчанию, отрисовка — в растр @3x.
/// Миллисекунды процессора Mac: против бюджета iPhone 12 это оценка снизу.
enum Bench {
    /// Один замер одного прогона. Прогон — отдельный процесс, замеры приходят
    /// родителю строками JSON.
    struct Sample: Codable {
        let name: String
        let budget: String
        let limit: Double?
        /// Стена и процессор. Бюджет сверяется с процессором: на машине, загруженной
        /// параллельными сборками, стена меряет очередь планировщика.
        let wall: Double
        let cpu: Double
        let note: String
    }

    /// Отрезок времени: по стене и по процессору всего процесса. Замеряемая работа
    /// идёт последовательно, так что процессор здесь ≈ стена на свободной машине.
    struct Clock {
        let wall = DispatchTime.now().uptimeNanoseconds
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        var elapsed: (wall: Double, cpu: Double) {
            (Double(DispatchTime.now().uptimeNanoseconds - wall) / 1_000_000,
             Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1_000_000)
        }
    }

    /// Пик `phys_footprint` по отрезкам: опрос раз в 2 мс в своём потоке — у системного
    /// пика (`ledger_phys_footprint_peak`) нет сброса, а прогоны идут в одном процессе.
    final class MemoryPeak: @unchecked Sendable {
        private let lock = NSLock()
        private var peak = 0
        private var running = true

        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    let now = Trace.footprintBytes()
                    lock.withLock { peak = max(peak, now) }
                    usleep(2_000)
                }
            }
        }

        /// Пик с прошлого вызова, МБ; счёт начинается заново.
        func take() -> Double {
            lock.withLock {
                defer { peak = 0 }
                return Double(max(peak, Trace.footprintBytes())) / 1_048_576
            }
        }

        func stop() { lock.withLock { running = false } }
    }

    static let column = CGSize(width: 358, height: 760)
    static let scale: CGFloat = 3

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
    }

    /// Растр страницы @3x — как `PageView.draw`: раскладка из строки главы и отрисовка.
    static func render(_ page: PageBox, of chapter: TypesetService.Chapter, into context: CGContext) {
        let layout = PageLayout(page: page, chapter: chapter.typeset, columnSize: column)
        context.saveGState()
        context.textMatrix = .identity
        context.setFillColor(ReaderTheme.light.background)
        context.fill(CGRect(origin: .zero, size: column))
        PageRenderer().draw(layout: layout, chapter: chapter.typeset, in: context, theme: .light, images: chapter.images,
                            lineTint: ProcessInfo.processInfo.environment["MBOOK_BENCH_EASY"] == "1")
        context.restoreGState()
    }

    static func makeContext() -> CGContext {
        let context = CGContext(
            data: nil, width: Int(column.width * scale), height: Int(column.height * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        context.scaleBy(x: scale, y: scale)
        return context
    }

    /// Место чтения, с которого открываем: середина книги по знакам — там, где
    /// обычно и лежит закладка, а не короткая первая глава.
    static func middle(of document: any BookDocument) -> (spine: Int, offset: Int) {
        let total = document.spine.reduce(0) { $0 + $1.characterCount }
        var running = 0
        for item in document.spine {
            if running + item.characterCount >= total / 2 {
                return (item.index, max(0, (total / 2 - running)) * 9 / 10)
            }
            running += item.characterCount
        }
        return (0, 0)
    }

    /// Части прогона, каждая в своём процессе: холодное открытие честное (шрифты,
    /// кэши CoreText и переносов с нуля), а полная пагинация не получает кэш
    /// переносов, прогретый открытием, — иначе толстая глава «помогала» бы индексации.
    enum Part: String, CaseIterable {
        /// Открытие, листание, открытие с кэшем, смена кегля, память при чтении.
        case reader
        /// Пагинация книги, вёрстка каждой главы, поиск, индекс библиотеки.
        case book
    }

    /// Прогоны — каждый в своих процессах, пик памяти не копится от прогона к прогону.
    static func run(path: String, runs: Int, queries: [String]) async throws {
        guard let executable = Bundle.main.executableURL else { return }
        var samples: [Sample] = []
        for run in 1...runs {
            print("▸ прогон \(run) из \(runs)")
            for part in Part.allCases {
                let process = Process()
                process.executableURL = executable
                process.arguments = ["--bench-run", path, "--run", String(run), "--part", part.rawValue]
                    + queries.flatMap { ["--query", $0] }
                let pipe = Pipe()
                process.standardOutput = pipe
                try process.run()
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
                    if let sample = try? JSONDecoder().decode(Sample.self, from: Data(line.utf8)) {
                        samples.append(sample)
                    } else {
                        print(line)
                    }
                }
            }
        }
        report(samples, book: URL(fileURLWithPath: path).lastPathComponent, runs: runs)
    }

    /// Один прогон: замеры строками JSON в stdout.
    static func runOnce(path: String, run: Int, part: Part, queries: [String]) async throws {
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        let format = try BookFormatDetector.detect(url: url, data: data)
        var settings = ReaderSettings()
        settings.hyphenation = true
        // MBOOK_BENCH_TYPESETTING=ordinary — замер обычной вёрстки для сравнения (ADR-105).
        if ProcessInfo.processInfo.environment["MBOOK_BENCH_TYPESETTING"] == "ordinary" { settings.typesetting = .ordinary }
        // MBOOK_BENCH_EASY=1 — замер «Лёгкого чтения» (ADR-112): интервалы на каждой букве,
        // левый край, крупный кегль; переносы оставлены, чтобы замер был построже.
        if ProcessInfo.processInfo.environment["MBOOK_BENCH_EASY"] == "1" {
            settings = settings.withEasyReading(font: "Verdana")
            settings.hyphenation = true
        }
        let context = makeContext()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let memory = MemoryPeak()
        defer { memory.stop() }

        let encoder = JSONEncoder()
        func add(_ name: String, _ budget: String, _ limit: Double?, _ value: (wall: Double, cpu: Double), note: String = "") {
            let sample = Sample(name: name, budget: budget, limit: limit, wall: value.wall, cpu: value.cpu, note: note)
            if let line = try? encoder.encode(sample) { print(String(decoding: line, as: UTF8.self)) }
        }
        func pair(_ values: [(wall: Double, cpu: Double)], _ p: Double) -> (wall: Double, cpu: Double) {
            (percentile(values.map(\.wall), p), percentile(values.map(\.cpu), p))
        }

        // 1. Холодное открытие: файл → документ → глава с места чтения → растр страницы.
        let start = Clock()
        let document = try await BookOpener.open(data: data, format: format).0
        let opened = start.elapsed
        let place = middle(of: document)
        let cache = PaginationCache(root: root.appendingPathComponent("run\(run)"))
        guard part == .reader else {
            return try await measureBook(document, url: url, data: data, format: format, settings: settings,
                                         cache: cache, root: root, memory: memory, queries: queries,
                                         emit: { add($0, $1, $2, $3, note: $4) })
        }
        if run == 1 {
            let chars = document.spine.reduce(0) { $0 + $1.characterCount }
            print("  «\(document.metadata.title)»: \(data.count / 1024) КБ, глав \(document.spine.count), "
                  + "пунктов оглавления \(countTOC(document.toc)), ~\(chars / 1000) тыс. знаков; открываем главу \(place.spine)")
        }
        let service = TypesetService(document: document, settings: settings, columnSize: column,
                                     bookKey: "bench", diskCache: cache)
        let chapterClock = Clock()
        let chapter = try await service.chapter(at: place.spine)
        let composed = chapterClock.elapsed
        let pageIndex = Paginator.pageIndex(for: place.offset, in: chapter.pages)
        let renderClock = Clock()
        render(chapter.pages[pageIndex], of: chapter, into: context)
        let drawn = renderClock.elapsed
        add("Открытие документа", "—", nil, opened)
        add("Открытие до первой страницы, без кэша", "< 400 мс", 400, start.elapsed,
            note: String(format: "ЦП: документ %.0f + глава %.0f + растр %.0f", opened.cpu, composed.cpu, drawn.cpu))

        // 2. Отрисовка и листание: страницы вперёд от места чтения, через границу глав.
        // Соседняя глава к моменту перелистывания уже готова (prefetch) — как в читалке,
        // где на странице задерживаются дольше, чем верстается глава.
        var renders: [(wall: Double, cpu: Double)] = []
        var turns: [(wall: Double, cpu: Double)] = []
        var spine = place.spine
        var index = pageIndex
        await service.prefetch(around: spine)
        for _ in 0..<150 {
            let turnClock = Clock()
            var current = try await service.chapter(at: spine)
            index += 1
            if index >= current.pages.count {
                guard spine + 1 < document.spine.count else { break }
                spine += 1
                index = 0
                current = try await service.chapter(at: spine)
            }
            let drawClock = Clock()
            render(current.pages[index], of: current, into: context)
            renders.append(drawClock.elapsed)
            turns.append(turnClock.elapsed)
            if index == 0 { await service.prefetch(around: spine) }
        }
        add("Отрисовка страницы, p95", "< 16 мс", 16, pair(renders, 0.95),
            note: String(format: "ЦП: медиана %.1f, худшая %.1f", pair(renders, 0.5).cpu, renders.map(\.cpu).max() ?? 0))
        add("Листание, p95", "< 16 мс", 16, pair(turns, 0.95),
            note: String(format: "ЦП: медиана %.1f, худшее %.1f; %d стр.", pair(turns, 0.5).cpu,
                         turns.map(\.cpu).max() ?? 0, turns.count))

        // 3. Открытие с кэшем страниц: документ заново, страницы главы — с диска.
        let warmClock = Clock()
        let warmDocument = try await BookOpener.open(data: data, format: format).0
        let warmService = TypesetService(document: warmDocument, settings: settings, columnSize: column,
                                         bookKey: "bench", diskCache: cache)
        let warmChapter = try await warmService.chapter(at: place.spine)
        render(warmChapter.pages[Paginator.pageIndex(for: place.offset, in: warmChapter.pages)], of: warmChapter, into: context)
        add("Открытие до первой страницы, с кэшем", "< 400 мс", 400, warmClock.elapsed,
            note: warmChapter.pagesFromCache ? "страницы из кэша" : "кэш не сработал")

        // 4. Смена кегля: новая страница на том же месте.
        var bigger = settings
        bigger.fontSize += 2
        let resizeClock = Clock()
        await service.update(settings: bigger, columnSize: column)
        let resized = try await service.chapter(at: place.spine)
        render(resized.pages[Paginator.pageIndex(for: place.offset, in: resized.pages)], of: resized, into: context)
        add("Смена кегля до первой страницы", "< 400 мс", 400, resizeClock.elapsed)
        // Дальше читалка считает страницы всей книги в фоне — это тоже память чтения.
        await service.indexBook { _ in }
        add("Пик памяти: чтение", "< 150 МБ", 150, (memory.take(), 0),
            note: "открытие, листание, смена кегля, фоновая пагинация")
    }

    /// Вторая часть прогона: вся книга — страницы, главы, поиск, индекс библиотеки.
    static func measureBook(
        _ document: any BookDocument, url: URL, data: Data, format: BookFormat, settings: ReaderSettings,
        cache: PaginationCache, root: URL, memory: MemoryPeak, queries: [String],
        emit: (String, String, Double?, (wall: Double, cpu: Double), String) -> Void
    ) async throws {
        func add(_ name: String, _ budget: String, _ limit: Double?, _ value: (wall: Double, cpu: Double), note: String = "") {
            emit(name, budget, limit, value, note)
        }
        func pair(_ values: [(wall: Double, cpu: Double)], _ p: Double) -> (wall: Double, cpu: Double) {
            (percentile(values.map(\.wall), p), percentile(values.map(\.cpu), p))
        }

        // 1. Пагинация всей книги в фоне — с нуля, с записью в кэш на диске.
        let indexer = TypesetService(document: document, settings: settings, columnSize: column,
                                     bookKey: "bench", diskCache: cache)
        let indexClock = Clock()
        await indexer.indexBook { _ in }
        let pages = await indexer.knownPageCounts().pageCounts.values.reduce(0, +)
        add("Пагинация всей книги", "< 20 с", 20_000, indexClock.elapsed, note: "\(pages) стр.")

        // 2. Смена кегля: вся книга заново (кэш переносов уже прогрет — как в читалке).
        var bigger = settings
        bigger.fontSize += 2
        let resizeClock = Clock()
        await indexer.update(settings: bigger, columnSize: column)
        await indexer.indexBook { _ in }
        add("Смена кегля, вся книга", "< 20 с", 20_000, resizeClock.elapsed)

        // 3. Вёрстка каждой главы без кэша: разбор, строка, пагинация.
        do {
            var chapterTimes: [(wall: Double, cpu: Double)] = []
            for item in document.spine {
                let fresh = TypesetService(document: document, settings: settings, columnSize: column)
                let itemClock = Clock()
                _ = try await fresh.chapter(at: item.index)
                chapterTimes.append(itemClock.elapsed)
            }
            let worst = chapterTimes.indices.max { chapterTimes[$0].cpu < chapterTimes[$1].cpu } ?? 0
            add("Вёрстка главы, медиана", "—", nil, pair(chapterTimes, 0.5), note: "\(chapterTimes.count) глав")
            add("Вёрстка главы, p95", "< 250 мс", 250, pair(chapterTimes, 0.95))
            add("Вёрстка главы, худшая", "< 400 мс", 400, chapterTimes[worst],
                note: "глава \(worst), \(document.spine[worst].characterCount / 1000) тыс. знаков")
        }

        // 4. Поиск по книге: первые совпадения на экране и вся книга.
        for query in queries {
            let search = BookSearchService(document: document, settings: settings)
            let searchClock = Clock()
            var first: (wall: Double, cpu: Double)?
            var found = 0
            for await progress in await search.search(query, limit: .max) {
                if first == nil, !progress.hits.isEmpty { first = searchClock.elapsed }
                found = progress.hits.count
            }
            add("Поиск в книге «\(query)», вся книга", "< 2 с", 2_000, searchClock.elapsed,
                note: String(format: "%d совп., первые за %.0f мс ЦП", found, first?.cpu ?? 0))
        }

        // 5. Поиск по библиотеке (ADR-051): индексация книги в FTS5 и запрос.
        let textIndex = LibraryTextIndex(url: root.appendingPathComponent("fulltext.sqlite"))
        let record = BookRecord(title: document.metadata.title, authors: document.metadata.authors, format: format,
                                fileName: url.lastPathComponent, fileSize: data.count,
                                contentHash: LibraryStore.contentHash(of: data), hasCover: false)
        let ftsClock = Clock()
        _ = try await LibraryIndexer(index: textIndex).index(record, document: document)
        add("Индексация для поиска по библиотеке", "< 20 с", 20_000, ftsClock.elapsed)
        for query in queries {
            let parsed = LibraryQuery(query)
            _ = await textIndex.search(parsed)
            var times: [(wall: Double, cpu: Double)] = []
            var places = 0
            for _ in 0..<5 {
                let queryClock = Clock()
                places = await textIndex.search(parsed).reduce(0) { $0 + $1.count }
                times.append(queryClock.elapsed)
            }
            add("Поиск по библиотеке «\(query)»", "< 100 мс", 100, pair(times, 0.5), note: "\(places) мест")
        }
        await textIndex.reset()
        add("Пик памяти: вся книга", "—", nil, (memory.take(), 0), note: "пагинация, главы, поиск, индекс библиотеки")
    }

    /// Таблица: медиана прогонов, вердикт по процессору (память — по самому пику).
    static func report(_ samples: [Sample], book: String, runs: Int) {
        var order: [String] = []
        var rows: [String: [Sample]] = [:]
        for sample in samples {
            if rows[sample.name] == nil { order.append(sample.name) }
            rows[sample.name, default: []].append(sample)
        }
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        print("\nЗамер: \(book), прогонов \(runs), load average \(String(format: "%.0f", load[0])) "
              + "на \(ProcessInfo.processInfo.activeProcessorCount) ядер")
        print("Медиана прогонов; вердикт — по времени процессора (ЦП): на загруженной машине стена меряет очередь.")
        print(pad("замер", 40) + pad("бюджет", 11) + pad("ЦП", 10) + pad("стена", 10) + pad("разброс стены", 16) + "  примечание")
        for name in order {
            guard let row = rows[name], let first = row.first else { continue }
            let isMemory = name.hasPrefix("Пик памяти")
            let walls = row.map(\.wall)
            let seconds = !isMemory && ((first.limit ?? 0) >= 10_000 || walls.max() ?? 0 >= 10_000)
            func show(_ value: Double) -> String {
                seconds ? String(format: "%.1f", value / 1000) : String(format: value < 10 ? "%.1f" : "%.0f", value)
            }
            let unit = isMemory ? "МБ" : seconds ? "с" : "мс"
            let cpu = percentile(row.map(\.cpu), 0.5)
            let wall = percentile(walls, 0.5)
            let note = row.first { $0.wall == wall }?.note ?? first.note
            let spread = row.count > 1 ? "\(show(walls.min()!))–\(show(walls.max()!))" : ""
            let verdict = first.limit.map { (isMemory ? wall : cpu) < $0 ? "✓" : "✗" } ?? " "
            print(pad(name, 40) + pad(first.budget, 11) + pad(isMemory ? "" : "\(show(cpu)) \(unit)", 10)
                  + pad("\(show(wall)) \(unit)", 10) + pad(spread, 16) + "\(verdict) \(note)")
        }
    }

    static func countTOC(_ entries: [TOCEntry]) -> Int {
        entries.reduce(0) { $0 + 1 + countTOC($1.children) }
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }
}
