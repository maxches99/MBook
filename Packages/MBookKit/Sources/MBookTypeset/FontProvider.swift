import CoreText
import Foundation
import MBookDomain

/// Создание CTFont — операция недешёвая, а запрашиваются одни и те же несколько
/// вариантов на всю книгу. Кэш обязателен и общий на процесс: каждый новый шрифт —
/// синхронный запрос к демону шрифтов по XPC, а главы верстаются параллельно
/// (текущая, соседние, индексация). С кэшем на сборщик каждая глава заново
/// спрашивала демона, и параллельная вёрстка вставала в очередь к нему.
/// `CTFont` неизменяем и потокобезопасен.
///
/// Создание — под одним замком: одновременные первые запросы к демону шрифтов из
/// нескольких потоков на macOS зависают намертво (восемь параллельных тестов
/// корпуса вставали в `XTCopyFontWithName` навсегда), а по одному он отвечает
/// мгновенно. Каждый шрифт создаётся один раз, так что замок почти не ждут.
final class FontProvider {
    private static let shared = LockedBox<[Key: CTFont]>([:])
    private static let creation = NSLock()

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
        if let shared = Self.shared.value[key] {
            cache[key] = shared
            return shared
        }
        Self.creation.lock()
        defer { Self.creation.unlock() }
        // Пока ждали замок, этот шрифт мог создать другой поток.
        if let shared = Self.shared.value[key] {
            cache[key] = shared
            return shared
        }

        let baseName = monospaced ? "Menlo" : family
        var traits: CTFontSymbolicTraits = []
        if key.bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        // Свой шрифт ищем по семейству: имя семейства — не PostScript-имя, и
        // CTFontCreateWithName по нему подставил бы системный шрифт.
        if !monospaced, FontLibrary.shared.contains(family: family) {
            let attributes: [CFString: Any] = [
                kCTFontFamilyNameAttribute: family,
                kCTFontTraitsAttribute: [kCTFontSymbolicTrait: traits.rawValue],
            ]
            let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
            let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
            cache[key] = font
            Self.shared.mutate { $0[key] = font }
            return font
        }
        let base = CTFontCreateWithName(baseName as CFString, size, nil)

        let font: CTFont
        if traits.isEmpty {
            font = base
        } else {
            font = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base
        }
        cache[key] = font
        Self.shared.mutate { $0[key] = font }
        return font
    }
}
