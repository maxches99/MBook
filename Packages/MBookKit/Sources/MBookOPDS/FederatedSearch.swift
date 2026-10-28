import Foundation

/// Чем ходить в каталог: фид по адресу и адрес выдачи поиска. `OPDSClient` — настоящая
/// сеть; в тестах — подставной транспорт без сети.
public protocol CatalogTransport: Sendable {
    func feed(at url: URL) async throws -> OPDSFeed
    func searchURL(for search: OPDSSearch, query: String, feedURL: URL?) async throws -> URL?
}

extension OPDSClient: CatalogTransport {}

/// Поиск сразу по всем каталогам (ADR-114): один запрос уходит параллельно во все
/// каталоги, у которых есть поиск, а выдача приходит по мере ответа — у каждого
/// каталога свой статус. Каталог без поиска не трогаем (если это уже известно),
/// без сохранённого пароля — не спрашиваем пароль, а помечаем «нужен вход».
///
/// Вежливость к серверам — как у лент (ADR-067): не больше `perHost` запросов к одному
/// хосту и `maxConcurrent` всего, у каждого каталога свой срок ответа.
public enum FederatedSearch {
    public struct Target: Sendable {
        public let catalog: OPDSCatalog
        public let transport: any CatalogTransport
        /// Логин указан, а пароля на этом устройстве нет (каталог пришёл с другого,
        /// ADR-074): идти в каталог незачем — ответ известен, а спрашивать пароль
        /// посреди общего поиска нельзя.
        public let lacksPassword: Bool

        public init(catalog: OPDSCatalog, transport: any CatalogTransport, lacksPassword: Bool = false) {
            self.catalog = catalog
            self.transport = transport
            self.lacksPassword = lacksPassword
        }
    }

    public enum Status: Sendable, Equatable {
        /// Ждёт своей очереди: заняты все места или хост каталога.
        case waiting
        case searching
        case found(Int)
        /// Каталог ответил 401/403 или пароля на устройстве нет.
        case needsLogin
        /// Ни OpenSearch-шаблона (1.2), ни `search` (2.0).
        case unsupported
        case timedOut
        case failed(String)

        public var isFinished: Bool {
            switch self {
            case .waiting, .searching: false
            default: true
            }
        }
    }

    public struct Update: Sendable {
        public let catalogID: UUID
        public let status: Status
        public let entries: [OPDSEntry]

        public init(catalogID: UUID, status: Status, entries: [OPDSEntry] = []) {
            self.catalogID = catalogID
            self.status = status
            self.entries = entries
        }
    }

    public struct Options: Sendable {
        /// Срок на каталог целиком: корень, описание OpenSearch, выдача.
        public var timeout: Duration
        public var maxConcurrent: Int
        public var perHost: Int
        /// Книг из одного каталога, не больше.
        public var limit: Int
        /// Выдача из одних ссылок на карточки книг (Project Gutenberg): сколько карточек
        /// открыть, по одной, — каждая стоит запроса к тому же каталогу.
        public var resolveLinks: Int

        public init(
            timeout: Duration = .seconds(20), maxConcurrent: Int = 4, perHost: Int = 2, limit: Int = 30, resolveLinks: Int = 8
        ) {
            self.timeout = timeout
            self.maxConcurrent = max(1, maxConcurrent)
            self.perHost = max(1, perHost)
            self.limit = limit
            self.resolveLinks = resolveLinks
        }
    }

    /// Что каталог умеет искать, — запоминается после первого запроса к его корню:
    /// следующий запрос корень уже не грузит, а каталог без поиска не трогает совсем.
    /// Ключ — id и адрес: поменяли адрес каталога — узнаём заново.
    public actor Capabilities {
        private struct Known {
            let url: URL
            let search: OPDSSearch?
        }

        private var known: [UUID: Known] = [:]

        public init() {}

        /// `nil` — ещё не знаем; `.some(nil)` — поиска нет.
        public func search(for catalog: OPDSCatalog) -> OPDSSearch?? {
            guard let entry = known[catalog.id], entry.url == catalog.url else { return nil }
            return .some(entry.search)
        }

        public func remember(_ search: OPDSSearch?, for catalog: OPDSCatalog) {
            known[catalog.id] = Known(url: catalog.url, search: search)
        }
    }

    struct TimedOut: Error {}

    /// Запустить поиск. Поток кончается, когда ответили все каталоги; отмена задачи,
    /// которая его читает (новый запрос), отменяет и запросы к каталогам.
    public static func run(
        _ targets: [Target], query: String, options: Options = Options(), capabilities: Capabilities = Capabilities()
    ) -> AsyncStream<Update> {
        let (stream, continuation) = AsyncStream.makeStream(of: Update.self)
        let task = Task {
            await drive(targets, query: query, options: options, capabilities: capabilities) { continuation.yield($0) }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// Очередь каталогов: свободное место берёт первый в очереди, чей хост не занят
    /// сверх `perHost`. Порядок очереди — порядок каталогов в списке.
    static func drive(
        _ targets: [Target], query: String, options: Options, capabilities: Capabilities,
        emit: @escaping @Sendable (Update) -> Void
    ) async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var queue: [Target] = []
        for target in targets {
            let id = target.catalog.id
            if target.lacksPassword {
                emit(Update(catalogID: id, status: .needsLogin))
            } else if case .some(nil) = await capabilities.search(for: target.catalog) {
                emit(Update(catalogID: id, status: .unsupported))
            } else if text.isEmpty {
                emit(Update(catalogID: id, status: .found(0)))
            } else {
                emit(Update(catalogID: id, status: .waiting))
                queue.append(target)
            }
        }
        await withTaskGroup(of: String.self) { group in
            var busy: [String: Int] = [:]
            var running = 0
            while true {
                var index = 0
                while index < queue.count, running < options.maxConcurrent, !Task.isCancelled {
                    let target = queue[index]
                    let host = Self.host(target.catalog.url)
                    guard busy[host, default: 0] < options.perHost else {
                        index += 1
                        continue
                    }
                    queue.remove(at: index)
                    busy[host, default: 0] += 1
                    running += 1
                    emit(Update(catalogID: target.catalog.id, status: .searching))
                    group.addTask {
                        let update = await search(target, query: text, options: options, capabilities: capabilities)
                        if !Task.isCancelled { emit(update) }
                        return host
                    }
                }
                guard let host = await group.next() else { break }
                busy[host, default: 1] -= 1
                running -= 1
            }
        }
    }

    static func host(_ url: URL) -> String {
        (url.host() ?? url.absoluteString).lowercased()
    }

    /// Один каталог — со сроком: не ответил вовремя — `timedOut`, остальные не ждут.
    static func search(_ target: Target, query: String, options: Options, capabilities: Capabilities) async -> Update {
        let id = target.catalog.id
        do {
            return try await withDeadline(options.timeout) {
                try await perform(target, query: query, limit: options.limit, resolveLinks: options.resolveLinks,
                                  capabilities: capabilities)
            }
        } catch is TimedOut {
            return Update(catalogID: id, status: .timedOut)
        } catch OPDSError.unauthorized {
            return Update(catalogID: id, status: .needsLogin)
        } catch {
            return Update(catalogID: id, status: .failed(error.localizedDescription))
        }
    }

    static func perform(_ target: Target, query: String, limit: Int, resolveLinks: Int, capabilities: Capabilities) async throws -> Update {
        let catalog = target.catalog
        let search: OPDSSearch
        if case .some(let known) = await capabilities.search(for: catalog) {
            guard let known else { return Update(catalogID: catalog.id, status: .unsupported) }
            search = known
        } else {
            let root = try await target.transport.feed(at: catalog.url)
            await capabilities.remember(root.search, for: catalog)
            guard let found = root.search else { return Update(catalogID: catalog.id, status: .unsupported) }
            search = found
        }
        guard let url = try await target.transport.searchURL(for: search, query: query, feedURL: catalog.url) else {
            return Update(catalogID: catalog.id, status: .failed(String(localized: "Каталог не сообщил, как у него искать.")))
        }
        let books = Array(try await CatalogSearch.booksInResults(url, client: target.transport, resolving: resolveLinks).prefix(limit))
        return Update(catalogID: catalog.id, status: .found(books.count), entries: books)
    }

    /// Работа со сроком. Работа должна откликаться на отмену (сеть откликается):
    /// группа задач дожидается её и после срока.
    static func withDeadline<T: Sendable>(
        _ timeout: Duration, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}

// MARK: - Выдача

extension FederatedSearch {
    /// Найденная книга — в каком каталоге.
    public struct Hit: Sendable, Identifiable, Hashable {
        public let catalog: OPDSCatalog
        public let entry: OPDSEntry
        public var id: String { "\(catalog.id.uuidString)|\(entry.id)" }

        public init(catalog: OPDSCatalog, entry: OPDSEntry) {
            self.catalog = catalog
            self.entry = entry
        }
    }

    /// Откуда скачать: каталог, запись и одна из её ссылок с форматом.
    public struct Offer: Sendable, Identifiable, Hashable {
        public let catalog: OPDSCatalog
        public let entry: OPDSEntry
        public let acquisition: OPDSAcquisition
        public let format: OPDSAcquisition.Format
        public var id: String { "\(catalog.id.uuidString)|\(acquisition.url.absoluteString)" }
    }

    /// Пометки найденного: уже на полке, уже качается.
    public struct Marks: Sendable, Equatable {
        public var onShelf: Bool
        public var downloading: Bool

        public init(onShelf: Bool = false, downloading: Bool = false) {
            self.onShelf = onShelf
            self.downloading = downloading
        }
    }

    /// Одна книга из нескольких каталогов — в режиме «одним списком».
    public struct Merged: Sendable, Identifiable {
        public let hits: [Hit]
        public var id: String { hits[0].id }
        public var title: String { hits[0].entry.title }
        /// Авторы — у первой выдачи, где они есть.
        public var authors: [String] { hits.first { !$0.entry.authors.isEmpty }?.entry.authors ?? [] }
        /// Каталоги, где нашлась, — без повторов, в порядке выдачи.
        public var catalogs: [OPDSCatalog] {
            var seen: Set<UUID> = []
            return hits.map(\.catalog).filter { seen.insert($0.id).inserted }
        }

        /// Всё, что можно скачать: сначала лучший формат (EPUB, FB2.ZIP, FB2, CBZ), при
        /// равном — каталог раньше в выдаче. У одной записи один формат — один раз.
        public var offers: [Offer] {
            var result: [(Offer, Int)] = []
            for (order, hit) in hits.enumerated() {
                var formats: Set<OPDSAcquisition.Format> = []
                let isComic = hit.entry.pageStream != nil
                for acquisition in hit.entry.acquisitions where acquisition.isOpenAccess {
                    guard let format = acquisition.format(isComic: isComic), formats.insert(format).inserted else { continue }
                    result.append((Offer(catalog: hit.catalog, entry: hit.entry, acquisition: acquisition, format: format), order))
                }
            }
            return result.sorted { ($0.0.format.rank, $0.1) < ($1.0.format.rank, $1.1) }.map(\.0)
        }

        public init(hits: [Hit]) {
            precondition(!hits.isEmpty)
            self.hits = hits
        }

        /// Пометки по полке и очереди загрузок: на полке — если любая из выдач совпала
        /// с книгой полки; качается — если идёт загрузка любой из ссылок.
        public func marks(onShelf: (Hit) -> Bool, isDownloading: (URL) -> Bool) -> Marks {
            Marks(onShelf: hits.contains(where: onShelf),
                  downloading: hits.contains { $0.entry.acquisitions.contains { isDownloading($0.url) } })
        }
    }

    /// Состояние общего поиска: по группе на каталог, в порядке списка каталогов.
    /// Обновления приходят в любом порядке — доска раскладывает их по своим группам.
    public struct Board: Sendable {
        public struct Group: Sendable, Identifiable {
            public let catalog: OPDSCatalog
            public var status: Status
            public var entries: [OPDSEntry]
            public var id: UUID { catalog.id }
        }

        public private(set) var groups: [Group]

        public init(catalogs: [OPDSCatalog]) {
            groups = catalogs.map { Group(catalog: $0, status: .waiting, entries: []) }
        }

        public mutating func apply(_ update: Update) {
            guard let index = groups.firstIndex(where: { $0.catalog.id == update.catalogID }) else { return }
            // Итог каталога не откатывается промежуточным статусом, пришедшим позже.
            if groups[index].status.isFinished, !update.status.isFinished { return }
            groups[index].status = update.status
            groups[index].entries = update.entries
        }

        public var isRunning: Bool { groups.contains { !$0.status.isFinished } }
        public var finishedCount: Int { groups.filter(\.status.isFinished).count }

        /// Группы с выдачей или ещё в работе — и те, что ответили ничем или ошибкой.
        /// Каталоги без поиска и без входа — отдельно: у них выдачи не будет.
        public var searchable: [Group] {
            groups.filter { $0.status != .unsupported && $0.status != .needsLogin }
        }

        public var skipped: [Group] {
            groups.filter { $0.status == .unsupported || $0.status == .needsLogin }
        }

        /// Только книги: разделы выдачи (авторы, серии) сюда не попадают.
        public var hits: [Hit] {
            groups.flatMap { group in group.entries.filter(\.isBook).map { Hit(catalog: group.catalog, entry: $0) } }
        }

        public var hitCount: Int { groups.reduce(0) { $0 + $1.entries.filter(\.isBook).count } }

        /// «Одним списком»: книги, которые `clusters` считает одной, схлопнуты. `clusters`
        /// получает все выдачи и возвращает группы их номеров (ключ сопоставления —
        /// у библиотеки, `Duplicates.clusters`). Порядок — по первой выдаче группы.
        public func merged(clusters: ([Hit]) -> [[Int]]) -> [Merged] {
            let all = hits
            return clusters(all)
                .filter { !$0.isEmpty }
                .sorted { $0.min()! < $1.min()! }
                .map { Merged(hits: $0.sorted().map { all[$0] }) }
        }
    }
}
