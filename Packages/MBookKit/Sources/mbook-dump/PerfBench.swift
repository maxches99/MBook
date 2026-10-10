import CoreGraphics
import Foundation
import ImageIO
import MBookDomain
import MBookFormats
import MBookFormatEPUB
import MBookLibrary
import PDFKit
import UniformTypeIdentifiers

/// Замеры памяти и времени на синтетических книгах (ADR-068): комиксы и PDF на сотни
/// мегабайт, полка на тысячи книг. Каждый режим — отдельный процесс, чтобы пик и остаток
/// были чистыми.
///
///     mbook-dump --perf-synth comic|pdf|shelf путь [--pages N] [--size WxH] [--count N]
///     mbook-dump --perf-import корень файл          книга в библиотеку (корень — папка)
///     mbook-dump --perf-open корень [--read]        открыть первую книгу, пик и остаток
///     mbook-dump --perf-shelf корень                полка: записи, обложки, сохранение
///     mbook-dump --perf-glance файл [--full]        «взгляд» Quick Look (ADR-070) или полное открытие
enum PerfBench {
    static func mb(_ bytes: Int) -> String { String(format: "%.0f МБ", Double(bytes) / 1_048_576) }

    static func run(_ arguments: [String]) async throws {
        var rest = arguments.dropFirst()
        let mode = arguments.first ?? ""
        var pages = 200
        var size = CGSize(width: 2400, height: 3600)
        var count = 3000
        var positional: [String] = []
        var readPages = false
        var full = false
        while let argument = rest.popFirst() {
            switch argument {
            case "--pages": pages = rest.popFirst().flatMap(Int.init) ?? pages
            case "--count": count = rest.popFirst().flatMap(Int.init) ?? count
            case "--size":
                let parts = (rest.popFirst() ?? "").split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 { size = CGSize(width: parts[0], height: parts[1]) }
            case "--read": readPages = true
            case "--full": full = true
            default: positional.append(argument)
            }
        }
        switch mode {
        case "--perf-synth": try synth(kind: positional[0], path: positional[1], pages: pages, size: size, count: count)
        case "--perf-import": try await importBook(root: positional[0], file: positional[1])
        case "--perf-open": try await open(root: positional[0], read: readPages)
        case "--perf-shelf": try await shelf(root: positional[0])
        case "--perf-archive": try archive(path: positional[0])
        case "--perf-glance": try await glance(path: positional[0], full: full)
        default: print("режим не задан")
        }
    }

    // MARK: - Синтетика

    /// Картинка с шумом: JPEG получается тяжёлым, как скан.
    static func noisyJPEG(_ size: CGSize, seed: Int, quality: Double = 0.85) -> Data {
        let width = Int(size.width), height = Int(size.height)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var generator = SplitMix(seed: UInt64(seed) &+ 1)
        context.setFillColor(CGColor(red: 0.95, green: 0.93, blue: 0.88, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for _ in 0..<600 {
            context.setFillColor(CGColor(red: .random(in: 0...1, using: &generator), green: .random(in: 0...1, using: &generator),
                                         blue: .random(in: 0...1, using: &generator), alpha: 1))
            let w = CGFloat.random(in: 8...size.width / 6, using: &generator)
            let h = CGFloat.random(in: 8...size.height / 8, using: &generator)
            context.fill(CGRect(x: .random(in: 0...size.width, using: &generator), y: .random(in: 0...size.height, using: &generator), width: w, height: h))
        }
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return output as Data
    }

    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static func synth(kind: String, path: String, pages: Int, size: CGSize, count: Int) throws {
        let url = URL(fileURLWithPath: path)
        switch kind {
        case "comic":
            var zip = ZIPWriter()
            let variants = (0..<4).map { noisyJPEG(size, seed: $0) }
            for index in 0..<pages { zip.add(String(format: "page-%04d.jpg", index + 1), variants[index % variants.count]) }
            try zip.finish().write(to: url)
        case "pdf":
            var box = CGRect(x: 0, y: 0, width: 595, height: 842)
            let context = CGContext(url as CFURL, mediaBox: &box, nil)!
            let pictures = (0..<min(pages, 60)).compactMap { seed in
                CGImageSourceCreateWithData(noisyJPEG(CGSize(width: 1400, height: 2000), seed: 9 + seed) as CFData, nil)
                    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            }
            for index in 0..<pages {
                context.beginPDFPage(nil)
                context.draw(pictures[index % pictures.count], in: CGRect(x: 20, y: 20, width: 555, height: 800))
                context.endPDFPage()
            }
            context.closePDF()
        case "epub":
            // Иллюстрированная книга: текст и картинки на десятки мегабайт.
            var writer = EPUBWriter(identifier: "perf-epub", title: "Иллюстрированная")
            let variants = (0..<3).map { noisyJPEG(size, seed: 50 + $0) }
            for index in 0..<40 {
                let paragraphs = (0..<30).map { "<p>Глава \(index), абзац \($0). Дождь не прекращался ни на день, никто не знал, куда ушли лодки.</p>" }
                writer.chapters.append(.init(title: "Глава \(index + 1)", body: paragraphs.joined() + "<img src=\"../images/\(index).jpg\" alt=\"\"/>"))
                writer.resources.append(.init(path: "images/\(index).jpg", data: variants[index % 3], mediaType: "image/jpeg"))
            }
            try writer.data().write(to: url)
        case "shelf":
            try makeShelf(root: url, count: count, cover: size)
        default:
            print("неизвестный вид: \(kind)")
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        print("готово: \(path) \(mb((attributes?[.size] as? Int) ?? 0))")
    }

    /// Библиотека на N книг: записи в library.json и cover.dat у каждой.
    static func makeShelf(root: URL, count: Int, cover: CGSize) throws {
        let covers = (0..<6).map { noisyJPEG(cover, seed: 100 + $0, quality: 0.8) }
        var records: [BookRecord] = []
        let fm = FileManager.default
        for index in 0..<count {
            let id = UUID()
            let directory = root.appendingPathComponent("Books/\(id.uuidString)")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try covers[index % covers.count].write(to: directory.appendingPathComponent("cover.dat"))
            var record = BookRecord(
                id: id, title: "Книга номер \(index) с длинным названием для полки", authors: ["Автор \(index % 300)"],
                series: index % 5 == 0 ? "Серия \(index % 40)" : nil, format: .epub, fileName: "original.epub", fileSize: 500_000,
                contentHash: "hash\(index)", hasCover: true, addedAt: Date(timeIntervalSince1970: Double(1_600_000_000 + index * 3600)),
                openedAt: index % 3 == 0 ? Date(timeIntervalSince1970: Double(1_700_000_000 + index * 60)) : nil,
                progression: Double(index % 100) / 100
            )
            record.annotation = String(repeating: "Аннотация книги. ", count: 12)
            records.append(record)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: root.appendingPathComponent("library.json"))
    }

    // MARK: - Открытие

    static func importBook(root: String, file: String) async throws {
        let store = LibraryStore(root: URL(fileURLWithPath: root))
        let result = try await store.importBook(from: URL(fileURLWithPath: file))
        print("импорт: \(result)")
    }

    final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var running = true
        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    let now = Trace.footprintBytes()
                    lock.withLock { value = max(value, now) }
                    usleep(1_000)
                }
            }
        }
        func stop() -> Int { lock.withLock { running = false; return value } }
    }

    static func open(root: String, read: Bool) async throws {
        let store = LibraryStore(root: URL(fileURLWithPath: root))
        guard let record = await store.books().first else { print("пусто"); return }
        let base = Trace.footprintBytes()
        let peak = Peak()
        let started = DispatchTime.now().uptimeNanoseconds
        let document = try await store.open(record)
        let opened = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        let afterOpen = Trace.footprintBytes()
        var afterRead = afterOpen
        var readMs = 0.0
        if read {
            let start = DispatchTime.now().uptimeNanoseconds
            var total = 0
            // Комикс: страница — картинка; читаем каждую, как листание с начала до конца.
            for index in 0..<document.spine.count {
                if let data = try? await document.resource(ResourceRef(String(format: "page-%04d.jpg", index + 1))) {
                    total += data.count
                }
            }
            readMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            afterRead = Trace.footprintBytes()
            _ = total
        }
        let top = peak.stop()
        print("\(record.format.rawValue): открытие \(String(format: "%.0f", opened)) мс; память: старт \(mb(base)), после открытия \(mb(afterOpen)), "
              + (read ? "после чтения страниц \(mb(afterRead)) (\(String(format: "%.0f", readMs)) мс), " : "")
              + "пик \(mb(top))")
        withExtendedLifetime(document) {}
    }

    /// То, что делает миниатюра Quick Look: сведения, обложка в 512 пикселей, страница
    /// предпросмотра — против полного открытия книги с той же обложкой (ADR-070).
    static func glance(path: String, full: Bool) async throws {
        let url = URL(fileURLWithPath: path)
        let base = Trace.footprintBytes()
        let peak = Peak()
        let start = DispatchTime.now().uptimeNanoseconds
        var cover: Data?
        var title = ""
        if full {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let format = try BookFormatDetector.detect(url: url, data: data)
            let (document, data2) = try await BookOpener.open(data: data, format: format, name: url.lastPathComponent)
            cover = data2
            title = document.metadata.title
        } else {
            let glance = try BookGlancer.glance(url: url, coverSide: 512)
            cover = glance.coverData
            title = glance.metadata.title
            _ = GlancePage.html(glance, coverName: "cover.jpg")
        }
        let image = cover.flatMap { GlanceCover.image($0, maxPixelSize: 512) }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        print("\(full ? "полное открытие" : "взгляд"): «\(title)», обложка \(image.map { "\($0.width)×\($0.height)" } ?? "нет"), "
              + "\(String(format: "%.0f", elapsed)) мс, память +\(mb(Trace.footprintBytes() - base)), пик +\(mb(peak.stop() - base))")
    }

    /// Распаковка архива (RAR, 7z, tar) отдельно от документа: время и память.
    static func archive(path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        let base = Trace.footprintBytes()
        let peak = Peak()
        let start = DispatchTime.now().uptimeNanoseconds
        let archive = try PackedArchive(data: data, extracting: { $0.hasSuffix(".jpg") })
        let unpacked = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let afterUnpack = Trace.footprintBytes()
        var bytes = 0
        let readStart = DispatchTime.now().uptimeNanoseconds
        for name in archive.fileNames { bytes += (try? archive.data(for: name).count) ?? 0 }
        let read = Double(DispatchTime.now().uptimeNanoseconds - readStart) / 1e6
        print("архив \(archive.fileNames.count) файлов, \(mb(bytes)): распаковка \(String(format: "%.0f", unpacked)) мс, память +\(mb(afterUnpack - base)); чтение всех файлов \(String(format: "%.0f", read)) мс; пик +\(mb(peak.stop() - base))")
    }

    // MARK: - Полка

    /// То же, что `WidgetPublisher.thumbnail`: обложка Spotlight и виджета.
    static func spotlightThumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 400,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    static func shelf(root: String) async throws {
        let store = LibraryStore(root: URL(fileURLWithPath: root))
        var clock = DispatchTime.now().uptimeNanoseconds
        func lap() -> String {
            let now = DispatchTime.now().uptimeNanoseconds
            defer { clock = now }
            return String(format: "%.0f мс", Double(now - clock) / 1e6)
        }
        let base = Trace.footprintBytes()
        let books = await store.books()
        print("книг \(books.count): загрузка списка \(lap()), память +\(mb(Trace.footprintBytes() - base))")
        // Запуск: `refresh` ждал, пока прочитаются обложки всех книг (UIImage(data:) раскодирует позже,
        // при отрисовке), и только потом читалка получала управление: открыть книгу, разобрать входящие.
        _ = lap()
        var held: [Data] = []
        for record in books { if let data = await store.coverData(for: record) { held.append(data) } }
        print("refresh как раньше: чтение всех обложек до возврата управления \(lap()), в памяти \(mb(held.reduce(0) { $0 + $1.count }))")
        held.removeAll()
        // Как полка: обложки всех книг подряд, полным раскодированием.
        var kept: [CGImage] = []
        var bytes = 0
        for record in books {
            guard let data = await store.coverData(for: record) else { continue }
            bytes += data.count
            if let source = CGImageSourceCreateWithData(data as CFData, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
                kept.append(image)
            }
        }
        print("обложки как сейчас (все раскодированы и держатся): \(kept.count) шт. \(lap()), сжатых \(mb(bytes)), память +\(mb(Trace.footprintBytes() - base))")
        kept.removeAll()
        // Как теперь: обложка читается, когда ячейка на экране, и раскодируется сразу в размер ячейки;
        // «прокрутка» — все книги подряд, кэш с потолком по стоимости.
        let cache = CoverCache()
        let visible = books.prefix(24)
        _ = lap()
        for record in visible { _ = await cache.image(for: record, store: store) }
        print("обложки как теперь, первый экран (24): \(lap()), память +\(mb(Trace.footprintBytes() - base))")
        let peak = Peak()
        for record in books { _ = await cache.image(for: record, store: store) }
        print("обложки как теперь, прокрутка через все \(books.count): \(lap()), память +\(mb(Trace.footprintBytes() - base)), пик +\(mb(peak.stop() - base))")
        // Тело полки: `visibleBooks` пересчитывается при каждом обращении к `body`.
        func arrangeCPU(_ label: String, sort: Shelf.Sort, query: String = "") {
            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            var count = 0
            for _ in 0..<5 { count = Shelf.arrange(books, sort: sort, query: query).count }
            print(String(format: "  Shelf.arrange(%@): %.1f мс ЦП (%d книг)", label, Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 5e6, count))
        }
        arrangeCPU("недавние", sort: .recent)
        arrangeCPU("по названию", sort: .title)
        arrangeCPU("по автору", sort: .author)
        arrangeCPU("недавние, поиск «книга 12»", sort: .recent, query: "книга 12")
        // Запуск и уход в фон: Spotlight читал обложку каждой книги, сжимал её в 400 пикселей
        // и заново кодировал в JPEG, плюс файл цитат каждой книги.
        _ = lap()
        let startCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        var thumbs = 0
        for record in books {
            if let data = await store.coverData(for: record), let jpeg = spotlightThumbnail(data) { thumbs += jpeg.count }
            _ = await store.annotations(for: record.id).highlights
        }
        print(String(format: "Spotlight, как раньше (обложка → JPEG 400 px + цитаты, все %d книг): %@, ЦП %.0f мс, миниатюр %@",
                     books.count, lap(), Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - startCPU) / 1e6, mb(thumbs)))
        // Как теперь: подписи элементов и разница с прошлым состоянием.
        let planCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        _ = lap()
        let items = await SpotlightPlan.items(in: store)
        let saved = SpotlightPlan.state(of: items)
        let planMs = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - planCPU) / 1e6
        let planWall = lap()
        let same = SpotlightPlan.diff(items, saved: saved)
        var touched = saved
        for item in items.prefix(5) { touched[item.id] = "старая" }
        let five = SpotlightPlan.diff(items, saved: touched)
        print(String(format: "Spotlight, как теперь (подписи %d элементов): %@, ЦП %.0f мс; без изменений — к индексации %d, изменились 5 — %d",
                     items.count, planWall, planMs, same.changed.count, five.changed.count))
        // Сохранение списка: сериализация целиком — то, что делает каждый сдвиг места.
        for _ in 0..<5 {
            await store.updateProgress(bookID: books[0].id, locator: ReadingLocator(spineIndex: 1, characterOffset: 5, progression: 0.3))
        }
        print("сохранение списка после сдвига места, 5 раз: \(lap())")
        // Только сериализация, по времени процессора (не стены — машина занята).
        func cpu(_ label: String, _ configure: (JSONEncoder) -> Void) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            configure(encoder)
            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            var size = 0
            for _ in 0..<5 { size = (try? encoder.encode(books).count) ?? 0 }
            let ms = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 5e6
            print(String(format: "  %@: %.1f мс ЦП, %.1f МБ", label, ms, Double(size) / 1_048_576))
        }
        cpu("prettyPrinted + sortedKeys") { $0.outputFormatting = [.prettyPrinted, .sortedKeys] }
        cpu("sortedKeys") { $0.outputFormatting = [.sortedKeys] }
        cpu("компактно") { _ in }
    }
}
