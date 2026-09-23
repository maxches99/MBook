import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookTypeset

/// Разбор книги из консоли: метаданные, оглавление, главы, замеры вёрстки, поиск.
/// Нужен, чтобы гонять реальные книги без симулятора (ROADMAP, M1).
///
///     swift run -c release mbook-dump book.epub [--typeset] [--search слово] [--chapter N]

let arguments = Array(CommandLine.arguments.dropFirst())

// mbook-dump --opds URL [запрос] — фид каталога и, если задан, поиск в нём.
if arguments.first == "--opds", arguments.count >= 2, let url = URL(string: arguments[1]) {
    let client = OPDSClient()
    func show(_ feed: OPDSFeed) {
        print("«\(feed.title)» — записей: \(feed.entries.count), дальше: \(feed.nextURL?.absoluteString ?? "—")")
        print("Поиск: \(feed.search.map { "\($0)" } ?? "нет")")
        for entry in feed.entries.prefix(6) {
            let kind = entry.isBook ? (entry.preferredAcquisition?.format?.title ?? "не наш формат") : "раздел"
            print("  [\(kind)] \(entry.title)\(entry.authors.isEmpty ? "" : " — " + entry.authors.joined(separator: ", "))")
        }
    }
    let feed = try await client.feed(at: url)
    show(feed)
    if arguments.count >= 3, let search = feed.search,
       let searchURL = try await client.searchURL(for: search, query: arguments[2]) {
        print("\nИщу «\(arguments[2])»: \(searchURL.absoluteString)")
        show(try await client.feed(at: searchURL))
    }
    exit(0)
}

guard let path = arguments.first else {
    print("usage: mbook-dump <book.epub|book.fb2> [--typeset] [--search query] [--chapter N]")
    exit(2)
}

func value(after flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func measure<T>(_ body: () async throws -> T) async rethrows -> (T, Double) {
    let start = DispatchTime.now().uptimeNanoseconds
    let result = try await body()
    return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
}

let url = URL(fileURLWithPath: path)
let data = try Data(contentsOf: url)
let format = try BookFormatDetector.detect(url: url, data: data)
let (document, openMs) = try await measure { try await BookOpener.open(data: data, format: format).0 }

let meta = document.metadata
print("Формат:  \(format.rawValue), \(data.count / 1024) КБ, открыта за \(String(format: "%.0f", openMs)) мс")
print("Название: \(meta.title)")
print("Авторы:  \(meta.authors.joined(separator: ", "))")
print("Язык:    \(meta.language ?? "—")   DRM: \(meta.isDRMProtected ? "да" : "нет")")
print("Глав в spine: \(document.spine.count), пунктов оглавления: \(document.toc.count)")
for entry in document.toc.prefix(8) {
    print("  [\(entry.spineIndex)] \(entry.title)\(entry.anchor.map { " #\($0)" } ?? "")")
}
if document.toc.count > 8 { print("  … ещё \(document.toc.count - 8)") }

// Колонка iPhone 17 с полями по умолчанию.
let column = CGSize(width: 358, height: 760)
let settings = ReaderSettings()

if let chapterArgument = value(after: "--chapter"), let index = Int(chapterArgument) {
    let node = try await document.content(of: document.spine[index])
    let chapter = AttributedBuilder(settings: settings).build(.init(
        node: node, spineIndex: index, columnWidth: column.width, columnHeight: column.height,
        bookLanguage: meta.language
    ))
    let paragraphs = chapter.breaks.count
    let longest = chapter.breaks.map(\.length).max() ?? 0
    print("\nГлава \(index): \(chapter.plainLength) символов, абзацев \(paragraphs), самый длинный \(longest)")
    let preview = chapter.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "")
    for (number, paragraph) in preview.split(separator: "\n").prefix(6).enumerated() {
        print("  ¶\(number): \(paragraph.prefix(110))")
    }
}

if arguments.contains("--typeset") {
    print("\nВёрстка (колонка \(Int(column.width))×\(Int(column.height)), кегль \(Int(settings.fontSize))):")
    var totalPages = 0
    var worst: (index: Int, ms: Double) = (0, 0)
    var totalMs = 0.0
    for item in document.spine {
        let service = TypesetService(document: document, settings: settings, columnSize: column)
        let (chapter, ms) = try await measure { try await service.chapter(at: item.index) }
        totalPages += chapter.pages.count
        totalMs += ms
        if ms > worst.ms { worst = (item.index, ms) }
        let paragraphs = chapter.typeset.breaks.count
        print(String(format: "  [%2d] %6d симв  %4d абз  %4d стр  %7.1f мс",
                     item.index, chapter.typeset.plainLength, paragraphs, chapter.pages.count, ms))
    }
    print(String(format: "Итого: %d страниц, %.1f с, худшая глава [%d] %.0f мс",
                 totalPages, totalMs / 1000, worst.index, worst.ms))
}

if let query = value(after: "--search") {
    let service = BookSearchService(document: document, settings: settings)
    let (hits, ms) = await measure { () async -> [SearchHit] in
        var last: [SearchHit] = []
        for await progress in await service.search(query) { last = progress.hits }
        return last
    }
    print("\nПоиск «\(query)»: \(hits.count) совпадений за \(String(format: "%.0f", ms)) мс")
    for hit in hits.prefix(5) {
        print("  [\(hit.spineIndex)@\(hit.characterOffset)] \(hit.snippet)")
    }
}

if arguments.contains("--profile") {
    var parseMs = 0.0, buildMs = 0.0
    var plain = settings
    plain.hyphenation = false
    for item in document.spine {
        let (node, p) = try await measure { try await document.content(of: item) }
        let (_, b) = await measure { () async -> TypesetChapter in
            AttributedBuilder(settings: plain).build(.init(
                node: node, spineIndex: item.index, columnWidth: column.width, columnHeight: column.height,
                textOnly: true
            ))
        }
        parseMs += p
        buildMs += b
    }
    print(String(format: "\nПрофиль: разбор %.0f мс, сборка строки %.0f мс", parseMs, buildMs))
}

if let notesArgument = value(after: "--notes"), let index = Int(notesArgument) {
    func ids(_ node: DocumentNode) -> [String] {
        switch node {
        case .inline(.footnote(let id), let children): return [id] + children.flatMap(ids)
        case .block(_, _, let children), .inline(_, let children): return children.flatMap(ids)
        default: return []
        }
    }
    let node = try await document.content(of: document.spine[index])
    let found = ids(node)
    print("\nСноски главы \(index): \(found.count)")
    for id in found {
        let text = await document.footnote(id).map { TextNormalizer.normalize($0.plainText).trimmed } ?? "— не найдена —"
        print("  \(id) → \(text.prefix(100))")
    }
    print("Тела сносок в тексте главы: \(node.plainText.contains("Подруги Навсегда") ? "да (ошибка)" : "нет")")
}

if arguments.contains("--cache-bench") {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-bench-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = PaginationCache(root: root)

    let indexer = TypesetService(document: document, settings: settings, columnSize: column,
                                 bookKey: "bench", diskCache: cache)
    let (_, indexMs) = await measure { await indexer.indexBook { _ in } }
    let counts = await indexer.knownPageCounts().pageCounts
    print(String(format: "\nИндексация: %d глав, %d страниц, %.1f с", counts.count, counts.values.reduce(0, +), indexMs / 1000))

    var cold = 0.0, warm = 0.0
    for item in document.spine {
        let noCache = TypesetService(document: document, settings: settings, columnSize: column)
        cold += await measure { _ = try? await noCache.chapter(at: item.index) }.1
        let withCache = TypesetService(document: document, settings: settings, columnSize: column,
                                       bookKey: "bench", diskCache: cache)
        warm += await measure { _ = try? await withCache.chapter(at: item.index) }.1
    }
    let chapters = Double(document.spine.count)
    print(String(format: "Открытие главы: без кэша %.0f мс, с кэшем %.0f мс (в среднем)", cold / chapters, warm / chapters))
    let (_, countsMs) = await measure {
        let reader = TypesetService(document: document, settings: settings, columnSize: column,
                                    bookKey: "bench", diskCache: cache)
        await reader.indexBook { _ in }
    }
    print(String(format: "Счётчики страниц из кэша для всей книги: %.0f мс", countsMs))
}

if arguments.contains("--build-profile") {
    var nodes: [(Int, DocumentNode)] = []
    for item in document.spine { nodes.append((item.index, try await document.content(of: item))) }
    func run(_ label: String, _ configure: (inout ReaderSettings) -> Void, textOnly: Bool = false) {
        var local = settings
        configure(&local)
        let builder = AttributedBuilder(settings: local)
        let start = DispatchTime.now().uptimeNanoseconds
        var paginate = 0.0
        for (index, node) in nodes {
            let chapter = builder.build(.init(node: node, spineIndex: index, columnWidth: column.width,
                                              columnHeight: column.height, bookLanguage: meta.language, textOnly: textOnly))
            if !textOnly && label.contains("+пагинация") {
                let p0 = DispatchTime.now().uptimeNanoseconds
                _ = Paginator().paginate(chapter, columnSize: column)
                paginate += Double(DispatchTime.now().uptimeNanoseconds - p0) / 1_000_000
            }
        }
        let total = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        print(String(format: "  %-34@ %6.0f мс%@", label as NSString, total,
                     paginate > 0 ? String(format: " (пагинация %.0f)", paginate) : ""))
    }
    print("\nСборка всех глав:")
    run("только текст", { _ in }, textOnly: true)
    run("атрибуты, без переносов", { $0.hyphenation = false })
    run("атрибуты + переносы", { $0.hyphenation = true })
    run("атрибуты + переносы +пагинация", { $0.hyphenation = true })
}
