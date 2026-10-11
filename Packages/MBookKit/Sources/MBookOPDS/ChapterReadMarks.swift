import Foundation
import MBookDomain

/// Прочитанные главы потоковых комиксов — OPDS-PSE и источников по правилам
/// (ADR-075). Ключ — источник и канонический адрес главы, как у места чтения
/// потоковых комиксов. Хранится отдельным файлом `read-chapters.json` с явной
/// моделью (id и дата правки у каждой отметки), чтобы его можно было отдать
/// синхронизации без переделки: слияние — `ChapterReadMarks.merge`.
public struct ChapterReadMark: Codable, Sendable, Hashable, Identifiable {
    /// `источник|адрес главы`.
    public let id: String
    /// `rules:<id правил>` или `opds:<id каталога>`.
    public let source: String
    /// Канонический адрес главы (`ChapterReadMarks.canonical`); у OPDS-PSE — шаблон потока страниц.
    public let chapter: String
    /// Последняя открытая страница, с нуля.
    public var page: Int
    public var pageCount: Int
    /// Дочитана до последней страницы. Однажды дочитанная остаётся прочитанной,
    /// даже если её листают заново; снять отметку можно только вручную.
    public var finished: Bool
    public var modifiedAt: Date

    public init(source: String, chapter: String, page: Int, pageCount: Int, finished: Bool, modifiedAt: Date) {
        self.source = source
        self.chapter = chapter
        id = ChapterReadMarks.id(source: source, chapter: chapter)
        self.page = page
        self.pageCount = pageCount
        self.finished = finished
        self.modifiedAt = modifiedAt
    }

    /// Начата, но не дочитана.
    public var isStarted: Bool { !finished && page > 0 }
}

public enum ChapterReadMarks {
    public static func id(source: String, chapter: String) -> String { source + "|" + chapter }

    public static func ruleSource(_ id: String) -> String { "rules:" + id }
    public static func catalog(_ id: UUID) -> String { "opds:" + id.uuidString.lowercased() }

    /// Канонический адрес главы: без фрагмента, схема и хост в нижнем регистре,
    /// без порта по умолчанию и косой черты в конце пути. Шаблон OPDS-PSE с
    /// `{pageNumber}` — тоже адрес: фигурные скобки не мешают.
    public static func canonical(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        guard let schemeEnd = text.range(of: "://") else { return text }
        let scheme = text[..<schemeEnd.lowerBound].lowercased()
        let rest = text[schemeEnd.upperBound...]
        let hostEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        var host = rest[..<hostEnd].lowercased()
        if (scheme == "https" && host.hasSuffix(":443")) || (scheme == "http" && host.hasSuffix(":80")) {
            host = String(host[..<host.lastIndex(of: ":")!])
        }
        var tail = String(rest[hostEnd...])
        if let query = tail.firstIndex(of: "?") {
            let path = tail[..<query]
            tail = (path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : String(path)) + tail[query...]
        } else if tail.count > 1, tail.hasSuffix("/") {
            tail.removeLast()
        }
        return "\(scheme)://\(host)\(tail)"
    }

    public static func canonical(_ url: URL) -> String { canonical(url.absoluteString) }

    /// Отметка после перелистывания: новая или поправленная. Последняя страница —
    /// глава прочитана.
    public static func mark(
        _ existing: ChapterReadMark?, source: String, chapter: String, page: Int, pageCount: Int, at date: Date = Date()
    ) -> ChapterReadMark {
        let reachedEnd = pageCount > 0 && page >= pageCount - 1
        var mark = existing ?? ChapterReadMark(
            source: source, chapter: chapter, page: page, pageCount: pageCount, finished: false, modifiedAt: date
        )
        mark.page = page
        mark.pageCount = pageCount
        mark.finished = mark.finished || reachedEnd
        mark.modifiedAt = date
        return mark
    }

    /// Слияние двух копий: по каждой отметке побеждает более поздняя правка; при
    /// равных датах — «прочитана», потом дальняя страница (ADR-074: слияние не
    /// должно зависеть от того, какая копия своя).
    public static func merge(_ local: [ChapterReadMark], _ remote: [ChapterReadMark]) -> [ChapterReadMark] {
        func rank(_ m: ChapterReadMark) -> (Date, Int, Int, Int) { (m.modifiedAt, m.finished ? 1 : 0, m.page, m.pageCount) }
        var byID: [String: ChapterReadMark] = [:]
        for mark in local + remote {
            if let known = byID[mark.id], rank(known) >= rank(mark) { continue }
            byID[mark.id] = mark
        }
        return byID.values.sorted { $0.id < $1.id }
    }

    /// С чего продолжать серию: глава, которую открывали последней; если она
    /// дочитана — следующая за ней. `chapters` — канонические адреса по порядку.
    /// Ничего не начато или дочитана последняя глава — `nil`.
    public static func continuation(chapters: [String], marks: [String: ChapterReadMark]) -> (index: Int, page: Int)? {
        let touched = chapters.enumerated().compactMap { index, chapter in marks[chapter].map { (index, $0) } }
        guard let (index, mark) = touched.max(by: { $0.1.modifiedAt < $1.1.modifiedAt }) else { return nil }
        if !mark.finished { return (index, mark.page) }
        // Дочитана — первая непрочитанная после неё.
        guard let next = chapters.indices.dropFirst(index + 1).first(where: { marks[chapters[$0]]?.finished != true }) else {
            return nil
        }
        return (next, marks[chapters[next]]?.page ?? 0)
    }
}

/// Отметки на диске: `read-chapters.json` рядом с библиотекой.
public actor ChapterReadStore {
    private let url: URL
    private var cache: [String: ChapterReadMark]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    struct File: Codable {
        var version: Int
        var marks: [ChapterReadMark]
    }

    public init(root: URL) {
        url = root.appendingPathComponent("read-chapters.json")
    }

    public func all() -> [ChapterReadMark] { Array(load().values) }

    /// Отметки одного источника по каноническому адресу главы.
    public func marks(source: String) -> [String: ChapterReadMark] {
        var result: [String: ChapterReadMark] = [:]
        for mark in load().values where mark.source == source { result[mark.chapter] = mark }
        return result
    }

    @discardableResult
    public func record(source: String, chapter: String, page: Int, pageCount: Int, at date: Date = Date()) -> ChapterReadMark {
        var list = load()
        let id = ChapterReadMarks.id(source: source, chapter: chapter)
        let mark = ChapterReadMarks.mark(list[id], source: source, chapter: chapter, page: page, pageCount: pageCount, at: date)
        list[id] = mark
        write(list)
        ProfileFiles.announce()
        return mark
    }

    /// «Отметить прочитанной» и «непрочитанной» вручную.
    @discardableResult
    public func setFinished(_ finished: Bool, source: String, chapter: String, at date: Date = Date()) -> ChapterReadMark {
        var list = load()
        let id = ChapterReadMarks.id(source: source, chapter: chapter)
        var mark = list[id] ?? ChapterReadMark(source: source, chapter: chapter, page: 0, pageCount: 0, finished: false, modifiedAt: date)
        mark.finished = finished
        if !finished { mark.page = 0 }
        mark.modifiedAt = date
        list[id] = mark
        write(list)
        ProfileFiles.announce()
        return mark
    }

    /// Итог слияния профиля с другими устройствами (ADR-074).
    public func replace(_ marks: [ChapterReadMark]) {
        write(Dictionary(marks.map { ($0.id, $0) }, uniquingKeysWith: { $1 }))
    }

    /// Чужая копия (с другого устройства) — слить с своей.
    public func merge(_ remote: [ChapterReadMark]) {
        let merged = ChapterReadMarks.merge(Array(load().values), remote)
        write(Dictionary(merged.map { ($0.id, $0) }, uniquingKeysWith: { $1 }))
    }

    private func load() -> [String: ChapterReadMark] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(File.self, from: $0) }
        let loaded = Dictionary((file?.marks ?? []).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        cache = loaded
        return loaded
    }

    private func write(_ list: [String: ChapterReadMark]) {
        cache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let file = File(version: 1, marks: list.values.sorted { $0.id < $1.id })
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? encoder.encode(file).write(to: url, options: .atomic)
    }
}
