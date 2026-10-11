import CryptoKit
import Foundation

/// Файл правил `.mbookrules` (ADR-075): один источник или набор. Тот же формат
/// отдаёт адрес подписки на набор правил — тогда у каждого правила есть версия
/// и дата правки (`version`, `updated`).
///
///     {"mbookrules": 1, "title": "Набор", "updated": "2026-10-10", "sources": [{…}, {…}]}
///
/// Читаются и правила одного источника как есть (объект с `baseURL`), и массив
/// правил. Одно сломанное правило не роняет набор: оно показывается с ошибкой
/// и не добавляется.
public struct RuleSourcePackage: Sendable {
    public static let fileExtension = "mbookrules"
    public static let typeIdentifier = "com.maxchesnikov.mbook.rules"
    /// Версия формата файла. Новее известной — честная ошибка «обновите приложение».
    public static let formatVersion = 1
    /// Больше набор правил не бывает: это текст, а не книга.
    public static let maxSize = 2 << 20

    public var title: String?
    public var updated: String?
    public var entries: [Entry]

    /// Одно правило набора: разобранное и проверенное или с ошибкой.
    public struct Entry: Sendable, Identifiable {
        public let id: Int
        public let rules: RuleSource?
        /// Ошибка разбора JSON или проверки селекторов; `nil` — правила годятся.
        public let problem: String?
        /// Название для списка, даже если правила не разобрались.
        public let label: String

        public var isValid: Bool { rules != nil && problem == nil }
    }

    public enum Failure: LocalizedError, Equatable {
        case notRules
        case newerFormat(Int)
        case tooLarge
        case insecure

        public var errorDescription: String? {
            switch self {
            case .notRules: String(localized: "Это не правила источника: в файле нет ни одного правила.")
            case .newerFormat: String(localized: "Правила записаны более новой версией MBook — обновите приложение.")
            case .tooLarge: String(localized: "Файл правил слишком большой.")
            case .insecure: String(localized: "Правила берутся только по защищённому адресу (https).")
            }
        }
    }

    /// Правила, которые можно добавить.
    public var sources: [RuleSource] { entries.filter(\.isValid).compactMap(\.rules) }

    public init(title: String? = nil, updated: String? = nil, entries: [Entry]) {
        self.title = title
        self.updated = updated
        self.entries = entries
    }

    public static func isPackage(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == fileExtension
    }

    // MARK: - Чтение

    public static func parse(_ data: Data) throws -> RuleSourcePackage {
        guard data.count <= maxSize else { throw Failure.tooLarge }
        guard let root = try? JSONSerialization.jsonObject(with: data) else { throw Failure.notRules }
        var title: String?
        var updated: String?
        let items: [Any]
        if let object = root as? [String: Any], let sources = object["sources"] as? [Any] {
            if let version = (object["mbookrules"] as? NSNumber)?.intValue, version > formatVersion {
                throw Failure.newerFormat(version)
            }
            title = (object["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            updated = object["updated"] as? String
            items = sources
        } else if let object = root as? [String: Any], object["baseURL"] != nil {
            items = [object]
        } else if let array = root as? [Any] {
            items = array
        } else {
            throw Failure.notRules
        }
        guard !items.isEmpty else { throw Failure.notRules }
        let entries = items.enumerated().map { index, item in entry(item, index: index) }
        return RuleSourcePackage(title: title, updated: updated, entries: entries)
    }

    static func entry(_ item: Any, index: Int) -> Entry {
        let object = item as? [String: Any]
        let label = (object?["title"] as? String) ?? (object?["id"] as? String) ?? String(localized: "Правило \(index + 1)")
        guard JSONSerialization.isValidJSONObject(item), let data = try? JSONSerialization.data(withJSONObject: item) else {
            return Entry(id: index, rules: nil, problem: String(localized: "Не объект с правилами."), label: label)
        }
        do {
            let rules = try RuleSource.decode(data)
            do {
                try rules.validate()
                return Entry(id: index, rules: rules, problem: nil, label: rules.title)
            } catch {
                return Entry(id: index, rules: rules, problem: RuleSource.describe(error), label: rules.title)
            }
        } catch {
            return Entry(id: index, rules: nil, problem: RuleSource.describe(error), label: label)
        }
    }

    // MARK: - Запись

    /// Файл с правилами: один источник — его правила, несколько — набор.
    public static func encode(_ sources: [RuleSource], title: String? = nil) throws -> Data {
        struct Wrapped: Encodable {
            let mbookrules: Int
            let title: String?
            let sources: [RuleSource]
        }
        return try RuleSourceStore.encode(Wrapped(mbookrules: formatVersion, title: title, sources: sources))
    }

    /// Файл во временной папке для «Поделиться»: «Название.mbookrules».
    public static func write(_ sources: [RuleSource], title: String? = nil) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = sources.count == 1 ? sources[0].title : (title ?? String(localized: "Источники комиксов"))
        let file = folder.appendingPathComponent(RuleSourceClient.fileName(name) + "." + fileExtension)
        try encode(sources, title: sources.count == 1 ? nil : title).write(to: file, options: .atomic)
        return file
    }
}

// MARK: - Сведения о правилах

extension RuleSource {
    /// Домены, к которым пойдут запросы по этим правилам: сайт и все адреса,
    /// записанные в правилах прямо (шаблоны списков, приставки картинок,
    /// Referer). Картинки, на которые сошлётся сам сайт, сюда не попадают.
    public var requestHosts: [String] {
        var hosts: [String] = []
        if let host = baseURL.host()?.lowercased() { hosts.append(host) }
        let text = prettyJSON
        guard let expression = try? NSRegularExpression(pattern: #"(?:https?:)?//([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})"#) else {
            return hosts
        }
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let host = text[range].lowercased()
            if !hosts.contains(host) { hosts.append(host) }
        }
        return hosts
    }

    /// Отпечаток правил: по нему видно, правили ли их после того, как взяли из
    /// подписки. Порядок ключей и отступы роли не играют.
    public var fingerprint: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(self)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Дата правки из `updated`: день или день со временем.
    public var updatedDate: Date? {
        guard let updated = updated?.trimmingCharacters(in: .whitespaces), !updated.isEmpty else { return nil }
        let full = ISO8601DateFormatter()
        if let date = full.date(from: updated) { return date }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        return day.date(from: String(updated.prefix(10)))
    }

    /// Эти правила новее `other`: по версии, а если версии нет или она та же —
    /// по дате правки. Ни того ни другого — не новее.
    public func isNewer(than other: RuleSource) -> Bool {
        if let mine = version, let theirs = other.version, mine != theirs { return mine > theirs }
        if let mine = updatedDate, let theirs = other.updatedDate { return mine > theirs }
        if version != nil, other.version == nil { return true }
        return false
    }

    /// Ошибка разбора или проверки правил по-человечески: «series.chapters.link:
    /// нет обязательного ключа…».
    public static func describe(_ error: Error) -> String {
        guard let error = error as? DecodingError else { return String(describing: error) }
        func path(_ context: DecodingError.Context) -> String {
            let keys = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
            return keys.isEmpty ? "" : keys.joined(separator: ".") + ": "
        }
        switch error {
        case .keyNotFound(let key, let context):
            return path(context) + String(localized: "нет обязательного ключа «\(key.stringValue)»")
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return path(context) + context.debugDescription
        case .dataCorrupted(let context):
            let underlying = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
            return path(context) + (underlying ?? context.debugDescription)
        @unknown default:
            return error.localizedDescription
        }
    }
}

// MARK: - Импорт

/// Что делать с правилом из файла, если источник с таким `id` уже есть.
public enum RuleImportResolution: String, Sendable, Hashable, CaseIterable {
    /// Нового `id` нет — просто добавить.
    case add
    /// Заменить прежние правила.
    case replace
    /// Оставить оба: новое получает свободный `id` и «(2)» в названии.
    case keepBoth
    case skip
}

public enum RuleImport {
    /// Решение по умолчанию: новое — добавить, совпавшее с уже добавленным байт в
    /// байт — пропустить, совпавшее по `id` — спросить (по умолчанию заменить).
    public static func defaultResolution(for source: RuleSource, existing: [RuleSource]) -> RuleImportResolution {
        guard let old = existing.first(where: { $0.id == source.id }) else { return .add }
        return old.fingerprint == source.fingerprint ? .skip : .replace
    }

    /// Правила к сохранению по решениям. `keepBoth` выбирает свободный `id`.
    public static func resolve(_ choices: [(RuleSource, RuleImportResolution)], existing: [RuleSource]) -> [RuleSource] {
        var taken = Set(existing.map(\.id))
        var result: [RuleSource] = []
        for (source, resolution) in choices {
            switch resolution {
            case .skip:
                continue
            case .add, .replace:
                var source = source
                if resolution == .add, taken.contains(source.id) { source = renamed(source, taken: taken) }
                taken.insert(source.id)
                result.append(source)
            case .keepBoth:
                let copy = renamed(source, taken: taken)
                taken.insert(copy.id)
                result.append(copy)
            }
        }
        return result
    }

    static func renamed(_ source: RuleSource, taken: Set<String>) -> RuleSource {
        var number = 2
        while taken.contains("\(source.id)-\(number)") { number += 1 }
        var copy = source
        copy.id = "\(source.id)-\(number)"
        copy.title = "\(source.title) (\(number))"
        return copy
    }
}
