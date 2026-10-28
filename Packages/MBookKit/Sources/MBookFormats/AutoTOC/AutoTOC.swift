import Foundation

/// Оглавление, собранное по тексту страниц (ADR-113), — у PDF без outline и DjVu без NAVM.
/// Лежит рядом с книгой (`Books/<id>/autotoc.json`), попадает в резервную копию и правится
/// руками: переименовать, удалить, добавить пункт с текущей страницы. Правки переживают
/// пересборку: распознали больше страниц — оглавление собирается заново, а переименованные,
/// удалённые и добавленные пункты остаются такими, как их оставил читатель.
public struct AutoTOC: Codable, Sendable, Equatable {
    public static let fileName = "autotoc.json"
    public static let formatVersion = 1

    public enum Source: String, Codable, Sendable {
        /// Разобрана страница «Содержание», номера сверены с заголовками.
        case contents
        /// Заголовки, найденные на страницах.
        case headings
        /// Ничего похожего на оглавление не нашлось.
        case none
    }

    public struct Entry: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        public var title: String
        public var level: Int
        /// Страница файла, с нуля.
        public var page: Int
        /// Печатный номер, если известен: «стр. 120» в оглавлении.
        public var printed: PrintedLabel?
        /// Заголовок найден на самой странице (а не только посчитан по номеру).
        public var verified: Bool
        /// Добавлен руками.
        public var manual: Bool
        /// Название, как его собрали, — у переименованного пункта: по нему правка находит
        /// пункт после пересборки.
        public var autoTitle: String?

        public init(id: UUID = UUID(), title: String, level: Int, page: Int, printed: PrintedLabel? = nil,
                    verified: Bool = false, manual: Bool = false, autoTitle: String? = nil) {
            self.id = id
            self.title = title
            self.level = level
            self.page = page
            self.printed = printed
            self.verified = verified
            self.manual = manual
            self.autoTitle = autoTitle
        }

        /// Название, по которому пункт узнаётся после пересборки.
        var originalTitle: String { autoTitle ?? title }
    }

    /// Удалённый читателем пункт: название, как собрали, и страница.
    public struct Removal: Codable, Sendable, Hashable {
        public var title: String
        public var page: Int

        public init(title: String, page: Int) {
            self.title = title
            self.page = page
        }
    }

    public var version = AutoTOC.formatVersion
    public var source: Source
    public var entries: [Entry]
    public var map: PrintedPageMap
    /// Страницы файла, на которых нашлось «Содержание».
    public var contentsPages: [Int]
    /// Сколько страниц с текстом было, когда собирали: стало больше — пора собрать заново.
    public var textPages: Int
    /// Сколько страниц скана было распознано (кэш ADR-062), когда собирали.
    public var recognizedPages = 0
    public var pageCount: Int
    public var builtAt: Date
    public var removed: [Removal]

    public init(source: Source, entries: [Entry], map: PrintedPageMap, contentsPages: [Int] = [],
                textPages: Int, pageCount: Int, builtAt: Date = Date(), removed: [Removal] = []) {
        self.source = source
        self.entries = entries
        self.map = map
        self.contentsPages = contentsPages
        self.textPages = textPages
        self.pageCount = pageCount
        self.builtAt = builtAt
        self.removed = removed
    }

    public var isEdited: Bool {
        !removed.isEmpty || entries.contains { $0.manual || $0.autoTitle != nil }
    }

    // MARK: - Правки

    public mutating func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        if !entries[index].manual, entries[index].autoTitle == nil { entries[index].autoTitle = entries[index].title }
        if entries[index].autoTitle == trimmed { entries[index].autoTitle = nil }
        entries[index].title = trimmed
    }

    public mutating func remove(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries.remove(at: index)
        if !entry.manual { removed.append(Removal(title: entry.originalTitle, page: entry.page)) }
    }

    /// Пункт с этой страницы — после последнего пункта, который стоит не дальше неё.
    @discardableResult
    public mutating func add(title: String, page: Int, level: Int = 0) -> Entry {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = Entry(title: trimmed.isEmpty ? String(localized: "Страница \(page + 1)") : trimmed, level: max(level, 0), page: page,
                          printed: map.label(forPage: page), verified: true, manual: true)
        let index = entries.lastIndex { $0.page <= page }.map { $0 + 1 } ?? 0
        entries.insert(entry, at: index)
        return entry
    }

    /// Свежая сборка `self` с правками прежнего оглавления: удалённое не возвращается,
    /// переименованное остаётся под своим именем, добавленное руками — на своём месте.
    /// Пункт узнаётся по названию (как собрали) и странице с допуском в две страницы:
    /// с новыми распознанными страницами номер мог уточниться.
    public func keepingEdits(of old: AutoTOC) -> AutoTOC {
        var result = self
        result.removed = old.removed
        func same(_ title: String, _ page: Int, _ otherTitle: String, _ otherPage: Int) -> Bool {
            abs(page - otherPage) <= 2 && TOCText.words(title) == TOCText.words(otherTitle)
        }
        result.entries.removeAll { entry in
            old.removed.contains { same($0.title, $0.page, entry.title, entry.page) }
        }
        for renamed in old.entries where renamed.autoTitle != nil && !renamed.manual {
            guard let index = result.entries.firstIndex(where: { same($0.title, $0.page, renamed.autoTitle!, renamed.page) }) else { continue }
            result.entries[index].autoTitle = result.entries[index].title
            result.entries[index].title = renamed.title
            result.entries[index].id = renamed.id
        }
        for manual in old.entries where manual.manual {
            let index = result.entries.lastIndex { $0.page <= manual.page }.map { $0 + 1 } ?? 0
            result.entries.insert(manual, at: index)
        }
        return result
    }

    // MARK: - Файл

    public static func decode(_ data: Data?) -> AutoTOC? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let toc = try? decoder.decode(AutoTOC.self, from: data), toc.version == formatVersion else { return nil }
        return toc
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
