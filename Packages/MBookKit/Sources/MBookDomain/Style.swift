import Foundation

public enum FontWeight: Sendable, Hashable {
    case regular, bold
}

public enum TextAlignment: Sendable, Hashable {
    case inherited, leading, center, trailing, justified
}

/// Уже разрешённый стиль блока: каскад CSS остаётся в парсере EPUB,
/// вёрстка про CSS не знает (ARCHITECTURE §2).
public struct ComputedStyle: Sendable, Hashable {
    public var fontScale: Double = 1.0
    public var weight: FontWeight = .regular
    public var italic: Bool = false
    public var alignment: TextAlignment = .inherited
    public var firstLineIndent: Double?
    public var spaceBefore: Double = 0
    public var spaceAfter: Double = 0
    public var marginLeading: Double = 0
    public var marginTrailing: Double = 0
    public var monospaced: Bool = false
    public var keepWithNext: Bool = false
    /// Гарнитура из `font-family` книги, уже разрешённая парсером; nil — наследуется.
    public var fontFamily: BookFontFamily?
    /// Книга оформляет первую букву абзаца буквицей (ADR-090): `span.dropcap`,
    /// `::first-letter` с крупным кеглем или `float: left`. Рисует её вёрстка —
    /// своей буквицей, если читатель оставил «буквицы книги».
    public var initialLetter: Bool = false
    /// Капитель (`font-variant: small-caps`, `font-variant-caps`, ADR-105).
    public var caps: FontCaps = .normal
    /// `text-decoration: underline` / `line-through` из CSS книги — рисует вёрстка.
    public var underline: Bool = false
    public var strikethrough: Bool = false
    /// `vertical-align: super | sub` — для инлайнов разбор ставит индекс; у блока не значит ничего.
    public var verticalAlign: VerticalAlign = .baseline
    /// `text-transform` — разбор меняет регистр самого текста, вёрстке он уже не нужен.
    public var textTransform: TextTransform = .none

    public init() {}
}

/// Сдвиг по вертикали из CSS книги.
public enum VerticalAlign: Sendable, Hashable {
    case baseline, superscript, subscriptText
}

/// Регистр из CSS книги (`text-transform`).
public enum TextTransform: Sendable, Hashable {
    case none, uppercase, lowercase, capitalize

    /// Текст в нужном регистре, знак за знаком и без смены длины: «ß» не становится
    /// «SS» — иначе позиции заметок и чтения в главе съехали бы. `atWordStart` —
    /// начало слова для `capitalize`, переносится между кусками текста.
    public func apply(_ text: String, atWordStart: inout Bool) -> String {
        guard self != .none else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for character in text {
            let original = String(character)
            let changed: String
            switch self {
            case .uppercase: changed = original.uppercased()
            case .lowercase: changed = original.lowercased()
            case .capitalize: changed = atWordStart && character.isLetter ? original.uppercased() : original
            case .none: changed = original
            }
            result += changed.utf16.count == original.utf16.count ? changed : original
            if character.isLetter || character.isNumber {
                atWordStart = false
            } else if character.isWhitespace || character == "-" || character == "\u{2014}" || character == "\u{2013}" {
                atWordStart = true
            }
        }
        return result
    }
}

/// Капитель из CSS книги (ADR-105).
public enum FontCaps: Sendable, Hashable {
    case normal
    /// Строчные — капителью (`small-caps`).
    case small
    /// Все буквы — капителью (`all-small-caps`).
    case allSmall
}

/// Шрифт, который просит книга (ADR «Встроенные шрифты EPUB»). Разрешается в
/// парсере: из списка `font-family` берётся первое семейство, которое есть среди
/// встроенных в книгу или родовых. Применяет его вёрстка — и только если читатель
/// оставил «как в книге».
public enum BookFontFamily: Sendable, Hashable {
    case serif, sansSerif, monospace
    /// Встроенный в книгу шрифт: начертания, зарегистрированные в `EmbeddedFontStore`.
    case embedded([EmbeddedFontFace])
    /// Книга назвала семейство, которого у нас нет, — шрифт читателя.
    case reader
}

/// Одно начертание встроенного шрифта: ключ в `EmbeddedFontStore` и признаки
/// из `@font-face` (им верим больше, чем таблицам самого шрифта).
public struct EmbeddedFontFace: Sendable, Hashable {
    public let key: String
    public let bold: Bool
    public let italic: Bool

    public init(key: String, bold: Bool, italic: Bool) {
        self.key = key
        self.bold = bold
        self.italic = italic
    }
}
