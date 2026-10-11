import Foundation
import MBookDomain

/// Подписка на набор правил (ADR-075): адрес JSON в формате `.mbookrules`, где у
/// каждого правила есть версия и дата. Обновляется вместе с остальными
/// обновлениями. Новые версии правил ложатся сами только на источники, которые
/// вы не правили; правленые ждут вашего решения («есть обновление правил»).
public struct RuleSubscription: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var url: URL
    public var title: String
    public var checkedAt: Date?
    public var lastError: String?
    public var etag: String?
    public var lastModified: String?
    /// Источники, пришедшие из набора: `id` источника → что из набора взято.
    public var origins: [String: Origin]
    /// Подписались или переименовали — для синхронизации профиля (ADR-074).
    public var modifiedAt: Date?

    public struct Origin: Codable, Sendable, Hashable {
        /// Отпечаток правил, взятых из набора последними. Отпечаток ваших правил
        /// не совпадает с ним — вы их правили.
        public var fingerprint: String?
        public var version: Int?
        public var updated: String?
        /// Новые правила из набора, которые не применились: вы правили свои, или
        /// источник с таким `id` добавлен не из набора.
        public var pending: RuleSource?
        /// «Оставить мои»: эти правила набора больше не предлагать.
        public var declined: String?

        public init(fingerprint: String?, version: Int? = nil, updated: String? = nil) {
            self.fingerprint = fingerprint
            self.version = version
            self.updated = updated
        }

        init(_ rules: RuleSource) {
            self.init(fingerprint: rules.fingerprint, version: rules.version, updated: rules.updated)
        }
    }

    public init(id: UUID = UUID(), url: URL, title: String, origins: [String: Origin] = [:], at date: Date = Date()) {
        self.id = id
        self.url = url
        self.title = title
        self.origins = origins
        modifiedAt = date
    }

    public var updatedAt: Date { modifiedAt ?? .distantPast }

    /// Что взято из набора, по двум устройствам (ADR-074): для каждого источника —
    /// запись поновее (версия, потом дата правил), при равных — та, где вы уже
    /// решили («оставить мои» сильнее «ждёт решения»), потом — по байтам.
    /// Коммутативно и идемпотентно.
    public static func mergedOrigins(_ a: [String: Origin], _ b: [String: Origin]) -> [String: Origin] {
        var result = a
        for (id, other) in b {
            guard let mine = result[id], mine != other else { result[id] = other; continue }
            func rank(_ o: Origin) -> (Int, String, Int, Int, String) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let bytes = (try? encoder.encode(o)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                return (o.version ?? -1, o.updated ?? "", o.declined == nil ? 0 : 1, o.pending == nil ? 0 : 1, bytes)
            }
            if rank(other) > rank(mine) { result[id] = other }
        }
        return result
    }

    /// Источники набора, взятые как есть, — при подписке.
    public mutating func adopt(_ sources: [RuleSource]) {
        for source in sources { origins[source.id] = Origin(source) }
    }

    /// Обновление правил, которое ждёт решения, — у источника `id`.
    public func pending(for id: String) -> RuleSource? { origins[id]?.pending }

    /// «Применить новые правила»: ваши правки уходят, источник снова следует набору.
    public mutating func accept(_ id: String) -> RuleSource? {
        guard let rules = origins[id]?.pending else { return nil }
        origins[id] = Origin(rules)
        return rules
    }

    /// «Оставить мои»: это обновление больше не предлагать; следующее — предложить.
    public mutating func decline(_ id: String) {
        guard var origin = origins[id], let rules = origin.pending else { return }
        origin.declined = rules.fingerprint
        origin.pending = nil
        origins[id] = origin
    }

    /// Свежий набор → что сохранить и что предложить. Чистая функция: сеть и диск
    /// снаружи.
    ///
    /// - нового источника нет у вас — добавляется; если вы его удалили, не возвращается;
    /// - источник взят из набора и вы его не правили — заменяется новыми правилами;
    /// - правили (или источник с таким `id` ваш собственный) — обновление ждёт решения;
    /// - правила в наборе старее взятых (откат версии) — пропускаются;
    /// - сломанные правила набора не трогают ничего.
    public mutating func absorb(_ package: RuleSourcePackage, local: [RuleSource], at date: Date = Date()) -> RuleSubscriptionChanges {
        var changes = RuleSubscriptionChanges()
        let byID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in package.entries {
            guard entry.isValid, let incoming = entry.rules else {
                changes.invalid.append(entry.label)
                continue
            }
            let fingerprint = incoming.fingerprint
            guard let mine = byID[incoming.id] else {
                // Источник из набора, которого у вас нет: новый — добавить, а
                // удалённый вами — не возвращать.
                if origins[incoming.id] == nil {
                    origins[incoming.id] = Origin(incoming)
                    changes.save.append(incoming)
                    changes.added.append(incoming.title)
                }
                continue
            }
            guard var origin = origins[incoming.id] else {
                // Ваш собственный источник с тем же `id`: те же правила — теперь он из
                // набора; другие — предложить, но не заменять.
                if mine.fingerprint == fingerprint {
                    origins[incoming.id] = Origin(incoming)
                } else {
                    var origin = Origin(fingerprint: nil)
                    origin.pending = incoming
                    origins[incoming.id] = origin
                    changes.pending.append(incoming.title)
                }
                continue
            }
            // Ничего нового: те же правила, что взяты, что уже ждут или от которых отказались.
            if fingerprint == origin.fingerprint || fingerprint == origin.declined
                || fingerprint == origin.pending?.fingerprint { continue }
            if let taken = origin.version, let version = incoming.version, version < taken { continue }
            let edited = origin.fingerprint != mine.fingerprint
            if edited {
                origin.pending = incoming
                origins[incoming.id] = origin
                changes.pending.append(incoming.title)
            } else {
                origins[incoming.id] = Origin(incoming)
                changes.save.append(incoming)
                changes.updated.append(incoming.title)
            }
        }
        if let title = package.title, !title.isEmpty { self.title = title }
        checkedAt = date
        lastError = nil
        return changes
    }
}

/// Что принесло обновление набора.
public struct RuleSubscriptionChanges: Sendable, Equatable {
    /// Правила к сохранению — новые и обновлённые.
    public var save: [RuleSource] = []
    public var added: [String] = []
    public var updated: [String] = []
    /// Ждут решения: «есть обновление правил».
    public var pending: [String] = []
    /// Сломанные правила в наборе — пропущены.
    public var invalid: [String] = []

    public init() {}

    public var isEmpty: Bool { save.isEmpty && pending.isEmpty }
}

public actor RuleSubscriptionStore {
    private let url: URL
    private let deletedURL: URL
    private var cache: [RuleSubscription]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    public init(root: URL) {
        url = root.appendingPathComponent("rule-subscriptions.json")
        deletedURL = root.appendingPathComponent("rule-subscriptions-deleted.json")
    }

    public func all() -> [RuleSubscription] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([RuleSubscription].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    public func save(_ subscription: RuleSubscription) throws {
        var list = all()
        if let index = list.firstIndex(where: { $0.id == subscription.id }) {
            list[index] = subscription
        } else {
            list.append(subscription)
        }
        try write(list)
    }

    public func remove(_ id: UUID, at date: Date = Date()) throws {
        try write(all().filter { $0.id != id })
        var deleted = deleted()
        deleted[id] = date
        try ProfileFiles.write(deleted, to: deletedURL)
        ProfileFiles.announce()
    }

    /// Отписки: id → когда.
    public func deleted() -> [UUID: Date] {
        ProfileFiles.read([UUID: Date].self, from: deletedURL) ?? [:]
    }

    /// Итог слияния с другими устройствами.
    public func replace(_ list: [RuleSubscription], deleted: [UUID: Date]) throws {
        try write(list)
        try ProfileFiles.write(deleted, to: deletedURL)
    }

    private func write(_ list: [RuleSubscription]) throws {
        cache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(list).write(to: url, options: .atomic)
    }
}

/// Набор правил по адресу: только https, не больше 2 МБ, условный запрос по
/// `ETag` и `Last-Modified` прошлого ответа.
public struct RuleSubscriptionClient: Sendable {
    public enum Result: Sendable {
        case notModified
        case package(RuleSourcePackage, etag: String?, lastModified: String?)
    }

    private let configuration: URLSessionConfiguration

    /// `configuration` — для тестов с подменой протокола.
    public init(configuration: URLSessionConfiguration = .ephemeral) {
        self.configuration = configuration
    }

    public static func isAllowed(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host() != nil
    }

    public func fetch(_ url: URL, etag: String? = nil, lastModified: String? = nil) async throws -> Result {
        guard Self.isAllowed(url) else { throw RuleSourcePackage.Failure.insecure }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("MBook/1.0 (comic rules)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        // Перенаправление на http — не наш набор: по такому адресу его могли подменить.
        if let final = response.url, !Self.isAllowed(final) { throw RuleSourcePackage.Failure.insecure }
        let http = response as? HTTPURLResponse
        if http?.statusCode == 304 { return .notModified }
        if let code = http?.statusCode, !(200..<300).contains(code) { throw RuleSourceClient.Failure.http(code) }
        let package = try RuleSourcePackage.parse(data)
        return .package(
            package, etag: http?.value(forHTTPHeaderField: "ETag"),
            lastModified: http?.value(forHTTPHeaderField: "Last-Modified")
        )
    }
}
