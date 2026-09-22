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

    public init() {}
}
