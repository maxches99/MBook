import CoreText
import Foundation
import MBookDomain

/// Создание CTFont — операция недешёвая, а запрашиваются одни и те же несколько
/// вариантов на всю книгу. Кэш обязателен.
final class FontProvider {
    private struct Key: Hashable {
        let family: String
        let size: Double
        let bold: Bool
        let italic: Bool
        let monospaced: Bool
    }

    private var cache: [Key: CTFont] = [:]

    func font(family: String, size: Double, weight: FontWeight, italic: Bool, monospaced: Bool) -> CTFont {
        let key = Key(family: family, size: size, bold: weight == .bold, italic: italic, monospaced: monospaced)
        if let cached = cache[key] { return cached }

        let baseName = monospaced ? "Menlo" : family
        let base = CTFontCreateWithName(baseName as CFString, size, nil)
        var traits: CTFontSymbolicTraits = []
        if key.bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }

        let font: CTFont
        if traits.isEmpty {
            font = base
        } else {
            font = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base
        }
        cache[key] = font
        return font
    }
}
