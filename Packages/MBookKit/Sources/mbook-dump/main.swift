import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookTypeset
import MBookFormatFB2
import MBookXML
import MBookCheck
import MBookSearch
import MBookUpdates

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
            let kind = entry.isBook ? (entry.preferredFormat?.title ?? "не наш формат") : "раздел"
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

// mbook-dump --opds-all "запрос" URL1 URL2 … [--merged] — общий поиск по каталогам (ADR-114):
// статусы по мере ответа, итог по каталогам и, с --merged, одним списком (одна книга из
// разных каталогов схлопнута по названию и фамилии автора, форматы — лучший первым).
if arguments.first == "--opds-all", arguments.count >= 3 {
    let query = arguments[1]
    let merged = arguments.contains("--merged")
    let catalogs = arguments.dropFirst(2).filter { $0 != "--merged" }.compactMap(URL.init(string:))
        .map { OPDSCatalog(title: $0.host() ?? $0.absoluteString, url: $0) }
    let targets = catalogs.map { FederatedSearch.Target(catalog: $0, transport: OPDSClient(timeout: 15)) }
    var board = FederatedSearch.Board(catalogs: catalogs)
    let started = ContinuousClock.now
    for await update in FederatedSearch.run(targets, query: query) {
        board.apply(update)
        guard update.status.isFinished, let group = board.groups.first(where: { $0.catalog.id == update.catalogID }) else { continue }
        print("[\(ContinuousClock.now - started)] \(group.catalog.title): \(update.status)")
    }
    for group in board.groups {
        print("\n«\(group.catalog.title)» — \(group.status)")
        for entry in group.entries.filter(\.isBook).prefix(10) {
            print("  [\(entry.preferredFormat?.title ?? "не наш формат")] \(entry.title)\(entry.authors.isEmpty ? "" : " — " + entry.authors.joined(separator: ", "))")
        }
    }
    if merged {
        let items = board.merged { hits in
            Duplicates.clusters(hits) { Duplicates.MatchKey(title: $0.entry.title, authors: $0.entry.authors) }
        }
        print("\nОдним списком: \(items.count) книг из \(board.hitCount) выдач")
        for item in items.prefix(25) {
            let offers = item.offers.map { "\($0.format.title)@\($0.catalog.title)" }.joined(separator: ", ")
            print("  \(item.title) — \(item.authors.joined(separator: ", ")) [\(offers.isEmpty ? "скачать нечего" : offers)]")
        }
    }
    exit(0)
}

// mbook-dump --metadata fantlab|openlibrary "название автор" — живой поиск сведений (ADR-059):
// выдача, сведения о первой книге и её цикл по порядку. Комиксы и манга (ADR-092):
// mangaupdates|anilist "серия", metron|comicvine "Saga #12" — токен и ключ из
// MBOOK_METRON_TOKEN и MBOOK_COMICVINE_KEY.
if arguments.first == "--metadata", arguments.count >= 3, let source = [
    "fantlab": MetadataSource.fantLab, "openlibrary": MetadataSource.openLibrary, "metron": MetadataSource.metron,
    "comicvine": MetadataSource.comicVine, "mangaupdates": MetadataSource.mangaUpdates, "anilist": MetadataSource.aniList,
][arguments[1].lowercased()] {
    let environment = ProcessInfo.processInfo.environment
    let lookup = MetadataLookup(client: MetadataClient(cacheDirectory: nil), credentials: ComicCredentials(
        metronToken: environment["MBOOK_METRON_TOKEN"], comicVineKey: environment["MBOOK_COMICVINE_KEY"]
    ))
    let found = try await lookup.search(arguments[2], in: source)
    print("\(source.title): найдено \(found.count)")
    for candidate in found.prefix(8) {
        let facts = [candidate.kind, candidate.year.map(String.init), candidate.series].compactMap { $0 }.joined(separator: " · ")
        print("  [\(candidate.remoteID)] \(candidate.title) — \(candidate.authors.joined(separator: ", ")) \(facts) (\(candidate.popularity))")
    }
    if let first = found.first {
        let details = try await lookup.details(first)
        print("\n«\(details.title)» — \(details.authors.joined(separator: ", ")), \(details.year.map(String.init) ?? "год ?")")
        print("Обложка: \(details.coverURL?.absoluteString ?? "—"), ISBN: \(details.isbn ?? "—"), изданий с ISBN: \(details.isbns.count)")
        print("Жанры: \(details.tags.joined(separator: ", "))")
        if !details.credits.isEmpty { print("Участники: \(BookCredit.line(details.credits))") }
        if let publisher = details.publisher { print("Издатель: \(publisher)") }
        if let rating = details.ageRating { print("Рейтинг: \(rating)") }
        print("Аннотация: \(details.annotation.map { String($0.prefix(200)) } ?? "—")")
        if let ref = details.series {
            print("Цикл «\(ref.name)», номер \(details.seriesIndex.map { String($0) } ?? "—")")
            for entry in try await lookup.series(ref).entries.prefix(15) {
                print("  \(entry.index.map { String(Int($0)) } ?? "•") \(entry.title) \(entry.year.map(String.init) ?? "")\(entry.isUnpublished ? " (не издана)" : "")")
            }
        }
    }
    exit(0)
}

// mbook-dump --new-releases --author "Сергей Лукьяненко" [--author …] [--series "Цикл" "Книга с полки" номер "Автор"]
//     --catalog URL [--catalog URL …] — проверка новинок (ADR-116) вживую, как первая в приложении:
// библиография автора с FantLab и что из неё «новое», состав цикла и что ждём, поиск в
// каталогах (движок общего поиска, ADR-114) и что нашлось — с каталогом и форматом.
if arguments.first == "--new-releases" {
    var rest = arguments.dropFirst()
    var authors: [String] = []
    var series: [SeriesTarget] = []
    var catalogURLs: [URL] = []
    while let flag = rest.popFirst() {
        switch flag {
        case "--author": if let name = rest.popFirst() { authors.append(name) }
        case "--catalog": if let url = rest.popFirst().flatMap(URL.init(string:)) { catalogURLs.append(url) }
        case "--series":
            let values = Array(rest.prefix(4))
            rest = rest.dropFirst(4)
            guard values.count == 4, let key = Shelf.seriesKey(values[0]) else { continue }
            series.append(SeriesTarget(name: values[0], key: key, authors: [values[3]],
                                       books: [SeriesTarget.Book(title: values[1], authors: [values[3]], index: Double(values[2]))]))
        default: print("Не понял «\(flag)»")
        }
    }
    guard !catalogURLs.isEmpty, !(authors.isEmpty && series.isEmpty) else {
        print("Нужны --catalog и --author или --series")
        exit(1)
    }
    let cache = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-dump-releases", isDirectory: true)
    let bibliography = FantLabBibliography(client: MetadataClient(cacheDirectory: cache, maxAge: 3600))
    let targets = ReleaseTargets(authors: authors.map { AuthorTarget(name: $0, variants: [$0], why: .chosen) }, series: series)
    let year = Calendar(identifier: .gregorian).component(.year, from: Date())
    for target in targets.authors {
        guard let found = try await bibliography.author(named: target.name, id: nil) else {
            print("«\(target.name)»: FantLab такого автора не знает")
            continue
        }
        let fresh = ReleaseMatching.newWorks(found, for: target, known: nil, year: year)
        print("«\(target.name)» → \(found.author.name) [\(found.author.id)]: произведений \(found.works.count), циклов \(found.cycles.count)")
        for candidate in fresh.candidates {
            print("  новое: \(candidate.title) — \(candidate.reasons.map(\.text).joined(separator: "; "))")
        }
    }
    let catalogs = catalogURLs.map { OPDSCatalog(title: $0.host() ?? $0.absoluteString, url: $0) }
    let checker = ReleaseChecker(
        catalogs: catalogs.map { FederatedSearch.Target(catalog: $0, transport: OPDSClient(timeout: 15)) },
        bibliography: bibliography, options: ReleaseChecker.Options(budget: .seconds(300))
    )
    let started = ContinuousClock.now
    let report = await checker.run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: Duplicates.ShelfIndex([]))
    print("\nПроход: \(ContinuousClock.now - started), запросов в каталоги: \(report.queries), всё проверено: \(report.isComplete ? "да" : "нет")")
    for target in targets.series {
        if let wait = report.state.waiting[target.key] {
            print("Цикл «\(target.name)»: ждём № \(wait.index) из \(wait.total.map(String.init) ?? "?") — «\(wait.title)»\(wait.isPublished ? "" : " (не издана)")")
        } else {
            print("Цикл «\(target.name)»: на FantLab не нашёлся или дочитан")
        }
    }
    print("Нашлось: \(report.findings.count)")
    for finding in report.findings {
        print("  \(finding.noticeLine)")
        for offer in finding.offers { print("    \(offer.format) @ \(offer.catalog.title): \(offer.url.absoluteString)") }
    }
    for problem in report.problems { print("! \(problem)") }
    exit(0)
}

// mbook-dump --rules правила.json latest [страница] | search запрос | series URL | pages URL [папка] | check
// — проверка правил источника комиксов на живом сайте; с папкой — картинки главы на диск.
// Правила — JSON одного источника или файл `.mbookrules` с набором (ADR-075); `check` —
// та же проверка исправности, что приложение делает раз в сутки: правила и лента, у всех
// источников набора.
if arguments.first == "--rules", arguments.count >= 3 {
    let package = try RuleSourcePackage.parse(Data(contentsOf: URL(fileURLWithPath: arguments[1])))
    if arguments[2] == "check" {
        var broken = false
        for entry in package.entries {
            guard let rules = entry.rules else {
                print("✗ \(entry.label): \(entry.problem ?? "")")
                broken = true
                continue
            }
            let outcome = await RuleSourceProbe.run(rules, client: RuleSourceClient(rules: rules))
            broken = broken || outcome.isFailure
            print("\(outcome.isFailure ? "✗" : "✓") \(rules.title) [\(rules.id)]: \(outcome.message)")
        }
        exit(broken ? 1 : 0)
    }
    for entry in package.entries where entry.problem != nil {
        print("\(entry.label): \(entry.problem ?? "")")
    }
    guard let rules = package.entries.first?.rules else { exit(1) }
    try rules.validate()
    if package.entries.count > 1 { print("В наборе \(package.entries.count) источников, беру первый: \(rules.title)") }
    let client = RuleSourceClient(rules: rules)
    func show(_ result: (entries: [RuleSourceEntry], next: URL?)) {
        print("Серий: \(result.entries.count), дальше: \(result.next?.absoluteString ?? "—")")
        for entry in result.entries {
            print("  \(entry.title)\n    \(entry.url.absoluteString)\(entry.cover.map { "\n    обложка: \($0.absoluteString)" } ?? "")")
        }
    }
    let argument = arguments.count >= 4 ? arguments[3] : nil
    switch arguments[2] {
    case "latest":
        show(try await client.latest(page: argument.flatMap(Int.init) ?? 1))
    case "search":
        guard let query = argument else { print("нужен запрос"); exit(2) }
        show(try await client.search(query))
    case "sections":
        for (index, section) in (rules.sections ?? []).enumerated() {
            print("  \(index + 1). \(section.group.map { "\($0) / " } ?? "")\(section.title) — \(section.url)")
        }
    case "filters":
        // Подразделы раздела (ADR-128): группы и первые значения.
        let sections = rules.sections ?? []
        guard let key = argument,
              let section = Int(key).flatMap({ sections.indices.contains($0 - 1) ? sections[$0 - 1] : nil })
                ?? sections.first(where: { $0.title.localizedCaseInsensitiveCompare(key) == .orderedSame })
        else { print("нужен номер или название раздела — список: sections"); exit(2) }
        for group in try await client.filters(for: section) {
            print("\(group.title): \(group.values.count)")
            for value in group.values.prefix(10) { print("  \(value.title) — \(value.value)") }
        }
    case "section":
        // Раздел по номеру из `sections` или по названию (ADR-126).
        let sections = rules.sections ?? []
        guard let key = argument,
              let section = Int(key).flatMap({ sections.indices.contains($0 - 1) ? sections[$0 - 1] : nil })
                ?? sections.first(where: { $0.title.localizedCaseInsensitiveCompare(key) == .orderedSame })
        else { print("нужен номер или название раздела — список: sections"); exit(2) }
        show(try await client.section(section, page: arguments.count >= 5 ? Int(arguments[4]) ?? 1 : 1))
    case "series":
        guard let url = argument.flatMap(URL.init(string:)) else { print("нужен адрес серии"); exit(2) }
        let series = try await client.series(url)
        print("«\(series.title)»\(series.authors.isEmpty ? "" : " — " + series.authors.joined(separator: ", "))")
        print("Обложка: \(series.cover?.absoluteString ?? "—")")
        if let description = series.description { print(description.prefix(300)) }
        print("Глав: \(series.chapters.count)")
        for chapter in series.chapters { print("  \(chapter.title) — \(chapter.url.absoluteString)") }
    case "pages":
        guard let url = argument.flatMap(URL.init(string:)) else { print("нужен адрес главы"); exit(2) }
        let images = try await client.pages(of: url)
        print("Страниц: \(images.count)")
        for image in images { print("  \(image.absoluteString)") }
        if arguments.count >= 5 {
            let folder = URL(fileURLWithPath: arguments[4], isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (index, image) in images.enumerated() {
                let data = try await client.image(image, chapter: url)
                let ext = image.pathExtension.isEmpty ? "img" : image.pathExtension
                try data.write(to: folder.appendingPathComponent(String(format: "%03d.%@", index + 1, ext)))
                print("  сохранено \(index + 1)/\(images.count): \(data.count) байт")
            }
        }
    default:
        print("команды: latest [страница], search запрос, sections, section номер|название [страница], filters номер|название, series URL, pages URL [папка], check")
        exit(2)
    }
    exit(0)
}

if arguments.first?.hasPrefix("--perf-") == true {
    // Память и время на синтетических комиксах, PDF и полке (ADR-068).
    try await PerfBench.run(arguments)
    exit(0)
}

if arguments.first == "--read-next" {
    // «Что почитать» (ADR-121): выдача с причинами и время подбора — на библиотеке или синтетике.
    try await ReadNextDump.run(arguments)
    exit(0)
}

if arguments.first == "--autotoc", arguments.count >= 2 {
    // Оглавление PDF или DjVu по тексту страниц (ADR-113): содержание, заголовки, печатные номера, время.
    try AutoTOCBench.run(path: arguments[1], hash: arguments.count >= 3 ? arguments[2] : nil)
    exit(0)
}

if arguments.first == "--references" {
    // Список литературы и ссылки на него в тексте (ADR-118): раздел, записи, сколько ссылок нашли записи.
    try await ReferencesBench.run(arguments)
    exit(0)
}

if arguments.first == "--arxiv-html" {
    // HTML-версия статьи arXiv (ADR-123): главы, формулы, картинки, ошибки LaTeXML, годится ли вместо PDF.
    try await ArXivHTMLDump.run(arguments)
    exit(0)
}

if arguments.first == "--version-diff" {
    // Сравнение версий по абзацам (ADR-111): время, перенос мест, сводка.
    try await VersionDiffBench.run(arguments)
    exit(0)
}

if arguments.first == "--bench", arguments.count >= 2 {
    // mbook-dump --bench книга [--runs N] [--query слово]… — таблица против бюджетов §4.6 (ADR-061).
    var runs = 3
    var queries: [String] = []
    var rest = arguments.dropFirst(2)
    while let argument = rest.popFirst() {
        switch argument {
        case "--runs": runs = rest.popFirst().flatMap(Int.init) ?? runs
        case "--query": if let query = rest.popFirst() { queries.append(query) }
        default: break
        }
    }
    try await Bench.run(path: arguments[1], runs: max(runs, 1), queries: queries.isEmpty ? ["Наташа"] : queries)
    exit(0)
}

if arguments.first == "--typography" {
    // mbook-dump --typography книга [--chapters N] — обычная и типографская вёрстка рядом (ADR-105).
    try await TypographyCompare.run(arguments)
    exit(0)
}

if arguments.first == "--bench-run", arguments.count >= 2 {
    // Один прогон замера в своём процессе — его запускает `--bench`.
    var run = 1
    var part = Bench.Part.reader
    var queries: [String] = []
    var rest = arguments.dropFirst(2)
    while let argument = rest.popFirst() {
        switch argument {
        case "--run": run = rest.popFirst().flatMap(Int.init) ?? run
        case "--part": part = rest.popFirst().flatMap(Bench.Part.init(rawValue:)) ?? part
        case "--query": if let query = rest.popFirst() { queries.append(query) }
        default: break
        }
    }
    try await Bench.runOnce(path: arguments[1], run: run, part: part, queries: queries)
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

if arguments.first == "--xml-digest" {
    // Отпечаток дерева разбора: сверка парсера до и после изменений.
    func serialize(_ element: MarkupElement, into out: inout String) {
        out += "<\(element.name)"
        for key in element.attributes.keys.sorted() { out += " \(key)=\(element.attributes[key]!)" }
        out += ">"
        for child in element.children {
            switch child {
            case .text(let text): out += "[\(text)]"
            case .element(let inner): serialize(inner, into: &out)
            }
        }
        out += "</>"
    }
    for file in arguments.dropFirst() {
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        var out = ""
        serialize(XMLReader.parse(String(decoding: data, as: UTF8.self)), into: &out)
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in out.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        print(String(format: "%016llx %8d %@", hash, out.utf8.count, (file as NSString).lastPathComponent))
    }
    exit(0)
}

if arguments.first == "--snapshot", arguments.count == 2 {
    // mbook-dump --snapshot книга — дерево разбора в JSON, как в снапшот-тестах.
    print(await DocumentSnapshot.json(for: URL(fileURLWithPath: arguments[1])), terminator: "")
    exit(0)
}

if arguments.first == "--check" {
    // mbook-dump --check книга… — строка JSON на книгу, для scripts/corpus.sh.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    for file in arguments.dropFirst() {
        let report = await BookCheck.run(URL(fileURLWithPath: file))
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }
    exit(0)
}

if arguments.first == "--fulltext" {
    // mbook-dump --fulltext книга… [--query запрос]… [--index путь] — поиск по библиотеке
    // (ADR-051): индексация книг во временную базу, её размер, время запросов.
    var files: [String] = []
    var queries: [String] = []
    var indexPath: String?
    var rest = arguments.dropFirst()
    while let argument = rest.popFirst() {
        switch argument {
        case "--query": if let query = rest.popFirst() { queries.append(query) }
        case "--index": indexPath = rest.popFirst()
        default: files.append(argument)
        }
    }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-fulltext-\(UUID().uuidString).sqlite")
    let index = LibraryTextIndex(url: indexPath.map { URL(fileURLWithPath: $0) } ?? temporary)
    let indexer = LibraryIndexer(index: index)
    var titles: [UUID: String] = [:]
    var totalMs = 0.0
    for file in files {
        let url = URL(fileURLWithPath: file)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let format = try BookFormatDetector.detect(url: url, data: data)
        let (document, openMs) = try await measure { try await BookOpener.open(data: data, format: format, name: url.lastPathComponent).0 }
        let record = BookRecord(title: document.metadata.title, authors: document.metadata.authors, format: format,
                                fileName: url.lastPathComponent, fileSize: data.count,
                                contentHash: LibraryStore.contentHash(of: data), hasCover: false)
        titles[record.id] = record.title
        let (outcome, indexMs) = try await measure { try await indexer.index(record, document: document) }
        totalMs += openMs + indexMs
        var characters = 0
        if case .indexed(let count) = outcome { characters = count }
        print(String(format: "«%@»: %d глав, %d символов — открытие %.0f мс, индекс %.0f мс (%.1f млн симв/с) %@",
                     record.title, document.spine.count, characters, openMs, indexMs,
                     Double(characters) / max(indexMs, 1) / 1000, "\(outcome)"))
    }
    let statistics = await index.statistics()
    print(String(format: "Итого: %d книг, %d символов, %d кусков, база %.1f МБ (%.2f байта на символ), %.1f с",
                 statistics.books, statistics.characters, statistics.chunks, Double(statistics.fileSize) / 1_048_576,
                 Double(statistics.fileSize) / Double(max(statistics.characters, 1)), totalMs / 1000))
    for text in queries.isEmpty ? ["любовь", "\"он сказал\""] : queries {
        let query = LibraryQuery(text)
        // Первый прогон — холодный кэш страниц SQLite, дальше медиана из пяти.
        let (results, firstMs) = await measure { await index.search(query) }
        var runs: [Double] = []
        for _ in 0..<5 { runs.append(await measure { _ = await index.search(query) }.1) }
        let median = runs.sorted()[runs.count / 2]
        let places = results.reduce(0) { $0 + $1.count }
        print(String(format: "\nЗапрос «%@» → %@: %d книг, %d мест; первый раз %.1f мс, дальше %.1f мс",
                     text, query.matchExpression, results.count, places, firstMs, median))
        for result in results.prefix(3) {
            print("  \(titles[result.bookID] ?? "?"): \(result.count)")
            for hit in result.hits { print("    [\(hit.spineIndex)@\(hit.characterOffset)] \(hit.snippet)") }
        }
        if let first = results.first {
            let (all, allMs) = await measure { await index.hits(bookID: first.bookID, query: query) }
            print(String(format: "  все места первой книги (до 200): %d за %.1f мс", all.count, allMs))
        }
    }
    if indexPath == nil { await index.reset() }
    exit(0)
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

if let anchorArgument = value(after: "--anchors"), let index = Int(anchorArgument) {
    let node = try await document.content(of: document.spine[index])
    let chapter = AttributedBuilder(settings: settings).build(.init(
        node: node, spineIndex: index, columnWidth: column.width, columnHeight: column.height
    ))
    print("\nЯкоря главы \(index) (\(document.spine[index].id)): \(chapter.anchors.keys.sorted().prefix(20))")
    func outline(_ node: DocumentNode, _ depth: Int) {
        guard depth < 4 else { return }
        switch node {
        case .block(let kind, let attrs, let children):
            print(String(repeating: "  ", count: depth) + "block \(kind) id=\(attrs.id ?? "-")")
            children.prefix(4).forEach { outline($0, depth + 1) }
        case .inline(let kind, let children):
            print(String(repeating: "  ", count: depth) + "inline \(kind)")
            children.prefix(3).forEach { outline($0, depth + 1) }
        case .text(let text): print(String(repeating: "  ", count: depth) + "text \(text.prefix(30))")
        default: break
        }
    }
    outline(node, 0)
}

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

if arguments.contains("--open-profile"), format == .fb2 {
    // Из чего складывается открытие FB2: кодировка, XML, модель документа.
    func time(_ label: String, _ body: () -> Void) {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        print(String(format: "  %-26@ %6.0f мс", label as NSString, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
    }
    print("\nОткрытие FB2 по фазам:")
    var text = ""
    time("кодировка → строка") { text = FB2Encoding.decode(data) }
    var root: MarkupElement?
    time("XML-разбор") { root = XMLReader.parse(text) }
    var joined = 0
    time("текст всех секций") {
        let sections = root?.firstDescendant(named: "fictionbook")?.children(named: "body").flatMap { $0.children(named: "section") } ?? []
        joined = sections.reduce(0) { $0 + $1.text.count }
    }
    time("normalize всех секций") {
        let sections = root?.firstDescendant(named: "fictionbook")?.children(named: "body").flatMap { $0.children(named: "section") } ?? []
        _ = sections.reduce(0) { $0 + TextNormalizer.normalize($1.text).count }
    }
    time("FB2Document целиком") { _ = try? FB2Document(data: data) }
    print("  (символов текста: \(joined))")
}

if arguments.contains("--memory") {
    // Сколько памяти занимает сверстанная глава: строка с атрибутами, страницы.
    let service = TypesetService(document: document, settings: settings, columnSize: column)
    let base = Trace.footprintMB()
    print("\nПамять: до вёрстки \(base) МБ")
    var kept: [TypesetService.Chapter] = []
    for index in document.spine.indices.prefix(12) {
        guard let chapter = try? await service.chapter(at: index) else { continue }
        kept.append(chapter)
        let chars = chapter.typeset.length
        print(String(format: "  глава %2d: %6d символов, %3d стр. → %4d МБ", index, chars, chapter.pages.count, Trace.footprintMB()))
    }
    let total = kept.reduce(0) { $0 + $1.typeset.length }
    let grown = Trace.footprintMB() - base
    print(String(format: "Итого %d символов в %d главах: +%d МБ (%.0f байт на символ)",
                 total, kept.count, grown, Double(grown << 20) / Double(max(total, 1))))
    kept.removeAll()
    // Индексация всей книги: сверстанные главы не держит, только счётчики страниц.
    let beforeIndex = Trace.footprintMB()
    let indexer = TypesetService(document: document, settings: settings, columnSize: column)
    await indexer.indexBook { _ in }
    print("Индексация всей книги: \(beforeIndex) → \(Trace.footprintMB()) МБ")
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
    run("только текст (как поиск)", { $0.hyphenation = false }, textOnly: true)
    run("атрибуты, без переносов", { $0.hyphenation = false })
    run("атрибуты + переносы", { $0.hyphenation = true })
    run("атрибуты + переносы +пагинация", { $0.hyphenation = true })
}
