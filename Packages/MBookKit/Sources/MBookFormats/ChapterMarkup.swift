import Foundation
import MBookDomain

/// Разметка глав поверх файла (ADR-085): какие строки книги — заголовки глав.
/// Файл не переписывается: разметка лежит рядом с книгой (`chapters.json`) и
/// применяется при открытии — `ChapterMarkupDocument` режет те же блоки текста
/// на другие главы. Блок — абзац, заголовок, стих, картинка: всё, что лежит в
/// главе файла на верхнем уровне (секции раскрываются). Номер блока — по порядку
/// во всей книге; отметка вручную держится за номер и начало текста, поэтому
/// новая версия файла с другими номерами её не перепутает.
public struct ChapterMarkup: Codable, Hashable, Sendable {
    /// Отметка строки вручную: номер блока и начало его текста — для проверки.
    public struct Mark: Codable, Hashable, Sendable {
        public var unit: Int
        public var text: String

        public init(unit: Int, text: String) {
            self.unit = unit
            self.text = text
        }
    }

    /// Подсказки, которые включены.
    public var patterns: [HeadingPattern]
    /// Своё регулярное выражение; пустое — нет.
    public var regex: String?
    /// Оставить начала глав из самого файла (главы из его оглавления).
    public var keepFileChapters: Bool
    public var added: [Mark]
    public var removed: [Mark]
    /// Меняется при каждой правке: копии синхронизации в разной разметке
    /// местами не обмениваются (как `spineVersion`, ADR-061).
    public var revision: UUID
    public var updatedAt: Date

    public init(
        patterns: [HeadingPattern] = [], regex: String? = nil, keepFileChapters: Bool = true,
        added: [Mark] = [], removed: [Mark] = [], revision: UUID = UUID(), updatedAt: Date = Date()
    ) {
        self.patterns = patterns
        self.regex = regex
        self.keepFileChapters = keepFileChapters
        self.added = added
        self.removed = removed
        self.revision = revision
        self.updatedAt = updatedAt
    }

    /// Ничего не размечено — книга режется на главы, как в файле. Такая разметка
    /// всё равно хранится: «вернуть как в файле» тоже должно доехать до других устройств.
    public var isOriginal: Bool {
        patterns.isEmpty && (regex ?? "").trimmingCharacters(in: .whitespaces).isEmpty && added.isEmpty && removed.isEmpty
    }

    /// Ревизия нарезки: nil — нарезка файла.
    public var effectiveRevision: UUID? { isOriginal ? nil : revision }

    /// Новая правка: новая ревизия и время.
    public func edited(at date: Date = Date()) -> ChapterMarkup {
        var copy = self
        copy.revision = UUID()
        copy.updatedAt = date
        return copy
    }

    /// Чтение терпимо к будущим версиям: незнакомая подсказка пропускается.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decodeIfPresent([String].self, forKey: .patterns) ?? []
        patterns = raw.compactMap(HeadingPattern.init(rawValue:))
        regex = try container.decodeIfPresent(String.self, forKey: .regex)
        keepFileChapters = try container.decodeIfPresent(Bool.self, forKey: .keepFileChapters) ?? true
        added = try container.decodeIfPresent([Mark].self, forKey: .added) ?? []
        removed = try container.decodeIfPresent([Mark].self, forKey: .removed) ?? []
        revision = try container.decode(UUID.self, forKey: .revision)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(patterns.map(\.rawValue), forKey: .patterns)
        try container.encodeIfPresent(regex, forKey: .regex)
        try container.encode(keepFileChapters, forKey: .keepFileChapters)
        try container.encode(added, forKey: .added)
        try container.encode(removed, forKey: .removed)
        try container.encode(revision, forKey: .revision)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case patterns, regex, keepFileChapters, added, removed, revision, updatedAt
    }

    /// Файл разметки рядом с файлом книги.
    public static let fileName = "chapters.json"

    public static func load(from url: URL) -> ChapterMarkup? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ChapterMarkup.self, from: data)
    }

    /// Разметка книги по пути её файла — так её находят те, у кого нет хранилища
    /// (индекс поиска по библиотеке).
    public static func load(nextTo bookFile: URL) -> ChapterMarkup? {
        load(from: bookFile.deletingLastPathComponent().appendingPathComponent(fileName))
    }

    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Можно ли размечать книгу этого формата: книги-макеты, комиксы, сканы и
    /// аудио не верстаются, резать их не на что.
    public static func supports(_ format: BookFormat) -> Bool {
        [.txt, .md, .html, .rtf, .docx, .odt, .doc, .epub, .fb2, .mobi].contains(format)
    }
}

/// Виды строк-заголовков, которые узнаются сами.
public enum HeadingPattern: String, Codable, CaseIterable, Sendable, Identifiable {
    /// «Глава 1», «ГЛАВА ПЕРВАЯ», «Chapter 12».
    case chapter
    /// «Часть II», «Книга вторая», «Том 1», «Part One».
    case part
    /// «Пролог», «Эпилог», «Предисловие», «Послесловие».
    case frontBack
    /// Римское число одной строкой: «XIV».
    case roman
    /// Номер одной строкой: «12», «12.».
    case number
    /// «* * *», «***», «———»: разрыв сцены.
    case stars
    /// Короткая строка заглавными: «ДОРОГА НА СЕВЕР».
    case capitals
    /// Короткая строка по центру.
    case centered

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chapter: String(localized: "«Глава 1», «Глава первая»")
        case .part: String(localized: "«Часть II», «Книга вторая»")
        case .frontBack: String(localized: "Пролог, эпилог, предисловие")
        case .roman: String(localized: "Римские цифры отдельной строкой")
        case .number: String(localized: "Номер отдельной строкой")
        case .stars: String(localized: "Звёздочки «* * *»")
        case .capitals: String(localized: "Строки заглавными буквами")
        case .centered: String(localized: "Короткие строки по центру")
        }
    }

    /// Уровень в оглавлении: часть и книга — выше глав.
    var level: Int { self == .part ? 0 : 1 }
}

/// Подсказки и совпадения по блокам книги — чистые функции, без вёрстки.
public enum ChapterDetector {
    /// Строка длиннее — не заголовок, кто бы что ни писал.
    public static let maxHeadingLength = 90

    /// Найдено одной подсказкой: сколько и первые строки — для предпросмотра.
    public struct Suggestion: Sendable, Identifiable, Hashable {
        public var pattern: HeadingPattern
        public var units: [Int]
        public var id: HeadingPattern { pattern }
        public var count: Int { units.count }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static let chapterRegex = regex(#"^(глава|главa|chapter|розділ|раздел)(\s+|\.|$)\S*"#)
    private static let partRegex = regex(#"^(часть|книга|том|part|book|volume)\s+\S+"#)
    private static let frontBackRegex = regex(
        #"^(пролог|эпилог|предисловие|послесловие|вступление|введение|заключение|от автора|prologue|epilogue|preface|foreword|introduction|afterword|interlude|интерлюдия)\b"#
    )
    private static let romanRegex = try! NSRegularExpression(pattern: #"^[IVXLCDM]{1,8}\.?$"#)
    private static let numberRegex = try! NSRegularExpression(pattern: #"^\d{1,3}\.?$"#)
    private static let starsRegex = try! NSRegularExpression(pattern: #"^([*•~#=\-—–_]\s*){3,}$"#)

    /// Подходит ли блок под подсказку.
    public static func matches(_ unit: ChapterUnits.Unit, _ pattern: HeadingPattern) -> Bool {
        guard unit.isHeadingCandidate else { return false }
        let text = unit.text
        if pattern == .stars { return text.count <= 20 && test(starsRegex, text) || unit.isRule }
        guard !text.isEmpty, text.count <= maxHeadingLength else { return false }
        switch pattern {
        case .chapter: return text.count <= 80 && test(chapterRegex, text)
        case .part: return text.count <= 80 && test(partRegex, text)
        case .frontBack: return text.count <= 60 && test(frontBackRegex, text)
        case .roman: return test(romanRegex, text)
        case .number: return test(numberRegex, text)
        case .stars: return false
        case .capitals:
            let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
            guard letters.count >= 3, text.count <= 60, !text.hasSuffix(",") else { return false }
            let upper = String(String.UnicodeScalarView(letters))
            return upper == upper.uppercased() && upper != upper.lowercased()
        case .centered:
            return unit.centered && text.count <= 60
        }
    }

    private static func test(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// Все подсказки, у которых нашлось хоть что-то, — по убыванию «узнаваемости»:
    /// сначала явные «Глава», потом догадки вроде заглавных.
    public static func suggestions(_ units: ChapterUnits) -> [Suggestion] {
        HeadingPattern.allCases.compactMap { pattern in
            let found = units.units.indices.filter { matches(units.units[$0], pattern) }
            return found.isEmpty ? nil : Suggestion(pattern: pattern, units: found)
        }
    }

    /// Своё выражение: регистр не важен, ищется в начале строки и где угодно — как
    /// написано. Ошибка — описание для читателя.
    public static func compile(_ pattern: String) throws -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines])
        } catch {
            throw BookError.corrupted(String(localized: "выражение не разбирается"))
        }
    }

    public static func matches(_ regex: NSRegularExpression, in units: ChapterUnits) -> [Int] {
        units.units.indices.filter { index in
            let unit = units.units[index]
            guard unit.isHeadingCandidate, !unit.text.isEmpty, unit.text.count <= maxHeadingLength else { return false }
            return test(regex, unit.text)
        }
    }

    /// Начала глав по разметке: блоки-заголовки в порядке книги. Нулевой блок —
    /// всегда начало первой главы, даже если он не заголовок.
    public static func headings(_ markup: ChapterMarkup, units: ChapterUnits) -> [Int: Int] {
        var levels: [Int: Int] = [:]
        if markup.keepFileChapters {
            for start in units.fileChapterStarts { levels[start.unit] = levels[start.unit] ?? 1 }
        }
        for pattern in markup.patterns {
            for (index, unit) in units.units.enumerated() where matches(unit, pattern) {
                levels[index] = min(levels[index] ?? pattern.level, pattern.level)
            }
        }
        if let source = markup.regex?.trimmingCharacters(in: .whitespaces), !source.isEmpty,
           let regex = try? compile(source) {
            for index in matches(regex, in: units) { levels[index] = levels[index] ?? 1 }
        }
        for mark in markup.added {
            if let unit = units.resolve(mark) { levels[unit] = levels[unit] ?? 1 }
        }
        for mark in markup.removed {
            if let unit = units.resolve(mark) { levels[unit] = nil }
        }
        return levels
    }
}
