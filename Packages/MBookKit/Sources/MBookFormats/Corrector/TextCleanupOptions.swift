import Foundation

/// Тумблеры «Исправить текст» (ADR-109). Всё выключено — книга как в файле.
public struct TextCleanupOptions: Codable, Hashable, Sendable {
    /// Версия правил: меняется вместе с правилами, и производный слой (страницы,
    /// поиск) пересобирается — отпечаток другой.
    public static let rulesVersion = 1

    /// Расклеить жёсткие переносы строк внутри абзаца (TXT из OCR, с форумов); стихи
    /// и списки остаются.
    public var unwrapLines = false
    /// Тире, кавычки по языку, многоточие, неразрывные пробелы.
    public var typography = false
    /// Ёфикатор: только однозначные слова из словаря.
    public var yo = false
    /// Дореформенная орфография → современная.
    public var prereform = false
    /// Типовые ошибки распознавания: латиница в русских словах, «rn» вместо «m».
    public var ocrFixes = false

    public init(unwrapLines: Bool = false, typography: Bool = false, yo: Bool = false,
                prereform: Bool = false, ocrFixes: Bool = false) {
        self.unwrapLines = unwrapLines
        self.typography = typography
        self.yo = yo
        self.prereform = prereform
        self.ocrFixes = ocrFixes
    }

    public var isEmpty: Bool { !(unwrapLines || typography || yo || prereform || ocrFixes) }

    /// Короткий отпечаток набора — часть ключа кэшей (`BookRecord.layoutKey`).
    public var fingerprint: String {
        var letters = ""
        if unwrapLines { letters += "u" }
        if typography { letters += "t" }
        if yo { letters += "y" }
        if prereform { letters += "p" }
        if ocrFixes { letters += "o" }
        return "c\(Self.rulesVersion)\(letters)"
    }

    /// Что предложить по умолчанию: для OCR и TXT — расклейку и ошибки распознавания,
    /// типографику — всем; дореформенную — если в тексте есть «ѣ», «і» или «ъ» на конце слов.
    public static func suggested(prereformDetected: Bool, plainText: Bool) -> TextCleanupOptions {
        TextCleanupOptions(unwrapLines: plainText, typography: true, yo: false, prereform: prereformDetected, ocrFixes: plainText)
    }
}

/// Вид правки — для счёта и примеров «было / стало».
public enum CleanupKind: String, CaseIterable, Codable, Sendable {
    case unwrap, hyphen, dash, quotes, ellipsis, nbsp, yo, prereform, latin, rnM

    public var title: String {
        switch self {
        case .unwrap: String(localized: "Склеенные строки")
        case .hyphen: String(localized: "Переносы слов")
        case .dash: String(localized: "Тире")
        case .quotes: String(localized: "Кавычки")
        case .ellipsis: String(localized: "Многоточия")
        case .nbsp: String(localized: "Неразрывные пробелы")
        case .yo: String(localized: "Буква ё")
        case .prereform: String(localized: "Дореформенная орфография")
        case .latin: String(localized: "Латиница вместо кириллицы")
        case .rnM: String(localized: "«rn» вместо «m»")
        }
    }
}

/// Пример правки: фрагмент текста до и после.
public struct CleanupExample: Hashable, Sendable {
    public var kind: CleanupKind
    public var before: String
    public var after: String

    public init(kind: CleanupKind, before: String, after: String) {
        self.kind = kind
        self.before = before
        self.after = after
    }
}

/// Сколько правок какого вида и несколько примеров каждого.
public struct CleanupTally: Sendable, Equatable {
    public static let examplesPerKind = 4

    public var counts: [CleanupKind: Int] = [:]
    public var examples: [CleanupExample] = []
    /// Собирать ли примеры: при открытии книги не нужны, только в предпросмотре.
    public var collectsExamples: Bool

    public init(collectsExamples: Bool = false) {
        self.collectsExamples = collectsExamples
    }

    public var total: Int { counts.values.reduce(0, +) }

    public subscript(kind: CleanupKind) -> Int { counts[kind] ?? 0 }

    mutating func add(_ kind: CleanupKind, before: @autoclosure () -> String, after: @autoclosure () -> String) {
        counts[kind, default: 0] += 1
        guard collectsExamples, examples.lazy.filter({ $0.kind == kind }).count < Self.examplesPerKind else { return }
        examples.append(CleanupExample(kind: kind, before: before(), after: after()))
    }

    public mutating func merge(_ other: CleanupTally) {
        for (kind, count) in other.counts { counts[kind, default: 0] += count }
        for example in other.examples where examples.filter({ $0.kind == example.kind }).count < Self.examplesPerKind {
            examples.append(example)
        }
    }
}
