import CoreGraphics
import Foundation

// MARK: - Чтение по методу Франка (ADR-050)

/// Куда вставлять перевод: под абзацем или после каждого предложения.
public enum TranslationGranularity: String, Sendable, Codable, CaseIterable, Hashable {
    case paragraph, sentence

    public var title: String {
        switch self {
        case .paragraph: String(localized: "После абзаца")
        case .sentence: String(localized: "После предложения")
        }
    }
}

/// Как выглядит вставленный перевод. Всегда мельче оригинала — чтобы глаз
/// отличал его сразу, — а дальше цветом или начертанием.
public enum InterlinearAppearance: String, Sendable, Codable, CaseIterable, Hashable {
    /// Мельче и приглушённым цветом.
    case quiet
    /// Мельче, приглушённым цветом и курсивом.
    case italic
    /// Мельче и цветом ссылок.
    case accent

    public var title: String {
        switch self {
        case .quiet: String(localized: "Мельче, серым")
        case .italic: String(localized: "Курсивом")
        case .accent: String(localized: "Цветом")
        }
    }
}

/// То, что в режиме перевода влияет на разбивку: язык (переносы), куда
/// вставлять и как выглядит. Входит в сигнатуру макета — кэш страниц у режима свой.
public struct InterlinearLayout: Sendable, Hashable, Codable {
    public var targetLanguage: String
    public var granularity: TranslationGranularity
    public var appearance: InterlinearAppearance

    public init(targetLanguage: String, granularity: TranslationGranularity = .paragraph, appearance: InterlinearAppearance = .quiet) {
        self.targetLanguage = targetLanguage
        self.granularity = granularity
        self.appearance = appearance
    }

    /// Кусок сигнатуры макета.
    public var signature: String {
        "tr-\(targetLanguage)-\(granularity.rawValue)-\(appearance.rawValue)"
    }

    /// Кегль перевода относительно оригинала.
    static let fontScale = 0.84
}

/// Переводы одной главы для вёрстки: исходный кусок (абзац или предложение,
/// как его отдаёт `AttributedBuilder.translationUnits`) → перевод.
public struct InterlinearInsert: Sendable, Hashable {
    public var layout: InterlinearLayout
    public var translations: [String: String]
    /// Куски, перевод которых читатель скрыл: вместо перевода — значок «⋯».
    public var hidden: Set<String>

    public init(layout: InterlinearLayout, translations: [String: String], hidden: Set<String> = []) {
        self.layout = layout
        self.translations = translations
        self.hidden = hidden
    }
}

/// Вставленный перевод: значение — исходный кусок, к которому он относится.
public let translationAttributeName = NSAttributedString.Key("MBookTranslation")
/// Скрытый перевод — значок «⋯» на его месте: тап показывает перевод снова.
public let translationCollapsedAttributeName = NSAttributedString.Key("MBookTranslationCollapsed")
/// Перевод цветом ссылок, а не приглушённым (`InterlinearAppearance.accent`).
public let translationAccentAttributeName = NSAttributedString.Key("MBookTranslationAccent")

/// Разбивка на куски для перевода — одна и та же при сборке ключей и при вёрстке,
/// иначе переводы не найдутся.
public enum InterlinearUnits {
    /// Можно ли переводить абзац: есть хоть одна буква.
    static func isTranslatable(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    /// Предложения абзаца (без мягких переносов): диапазоны в UTF-16 вместе с
    /// пробелами после предложения. Системная разбивка, без `.localized`: от
    /// языка интерфейса результат зависеть не должен — по нему ищется перевод.
    public static func sentences(in text: String) -> [NSRange] {
        let string = text as NSString
        var ranges: [NSRange] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .bySentences) { _, _, enclosing, _ in
            ranges.append(enclosing)
        }
        // Кусок до первого предложения (если разбивка его пропустила) — к первому.
        if let first = ranges.first, first.location > 0 {
            ranges[0] = NSRange(location: 0, length: first.location + first.length)
        }
        if ranges.isEmpty, string.length > 0 { ranges = [NSRange(location: 0, length: string.length)] }
        return ranges
    }

    /// Ключ куска: текст без пробелов по краям.
    static func key(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{2028}", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// FNV-1a: отпечаток вставок главы для кэша страниц — детерминированный, не `Hasher`.
struct FNV1a {
    private(set) var value: UInt32 = 2_166_136_261

    mutating func combine(_ number: Int) {
        var number = UInt64(bitPattern: Int64(number))
        for _ in 0..<8 {
            value ^= UInt32(number & 0xFF)
            value = value &* 16_777_619
            number >>= 8
        }
    }
}
