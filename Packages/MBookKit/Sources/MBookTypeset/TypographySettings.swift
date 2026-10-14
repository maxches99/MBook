import CoreText
import Foundation

/// Вёрстка строк (ADR-105).
public enum Typesetting: String, Sendable, Codable, CaseIterable {
    /// Строки ломает CoreText: жадно, строка за строкой; переносы — системный словарь.
    case ordinary
    /// Абзац целиком по Кнуту — Плассу, микротипографика, переносы по словарям Ляна,
    /// стихи с висячим отступом и строфой на одной странице, капитель книги.
    case typographic

    public var title: String {
        switch self {
        case .ordinary: String(localized: "Обычная")
        case .typographic: String(localized: "Типографская")
        }
    }
}

/// Лигатуры шрифта (ADR-105): `kCTLigatureAttributeName` — 1, 0 или 2.
public enum LigatureStyle: String, Sendable, Codable, CaseIterable {
    /// Как задумал шрифт: fi, fl и прочие обязательные.
    case standard
    /// Без лигатур, кроме тех, без которых письмо не читается.
    case none
    /// Ещё и дискреционные: ct, st и подобные — если они в шрифте есть.
    case rich

    public var title: String {
        switch self {
        case .standard: String(localized: "Стандартные")
        case .none: String(localized: "Без лигатур")
        case .rich: String(localized: "Все, со старинными")
        }
    }

    var attributeValue: Int {
        switch self {
        case .standard: 1
        case .none: 0
        case .rich: 2
        }
    }
}

extension ReaderSettings {
    /// Версия типографской вёрстки: меняется вместе с её параметрами (допуски, штрафы,
    /// микротипографика) — старые страницы под новые разрывы не годятся.
    public static let typographyVersion = 1

    /// Часть ключа кэша пагинации. Обычная вёрстка без OpenType-фич ключ не меняет:
    /// кэш, посчитанный до этих настроек, остаётся годным.
    var typographySignature: [String] {
        var parts: [String] = []
        if typesetting == .typographic { parts.append("kp\(Self.typographyVersion)") }
        if oldstyleFigures { parts.append("onum") }
        if ligatures != .standard { parts.append("lig\(ligatures.attributeValue)") }
        return parts
    }
}

/// OpenType-фичи шрифта (ADR-105). Шрифт с фичей — копия исходного; копии кэшируются,
/// чтобы у каждого прогона был один и тот же объект шрифта, а не тысячи одинаковых.
enum OpenTypeFeatures {
    private static let cache = LockedBox<[String: CTFont]>([:])

    /// Старостильные цифры (`onum`), если включены и шрифт их умеет; иначе — тот же шрифт.
    static func font(_ font: CTFont, oldstyleFigures: Bool) -> CTFont {
        guard oldstyleFigures else { return font }
        let name = CTFontCopyPostScriptName(font) as String
        let key = "\(name)|\(CTFontGetSize(font))|onum"
        if let cached = cache.read({ $0[key] }) { return cached }
        // Фича «строчные цифры»: AAT-селектор (его понимают шрифты Apple) и OpenType-тег
        // `onum` (его — шрифты книги). Обе просьбы безвредны для шрифта без этой фичи.
        let base = CTFontCopyFontDescriptor(font)
        let aat = CTFontDescriptorCreateCopyWithFeature(
            base, kNumberCaseType as CFNumber, kLowerCaseNumbersSelector as CFNumber
        )
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(aat, [
            kCTFontFeatureSettingsAttribute: ((CTFontDescriptorCopyAttribute(aat, kCTFontFeatureSettingsAttribute) as? [[String: Any]]) ?? []) + [[
                kCTFontOpenTypeFeatureTag: "onum",
                kCTFontOpenTypeFeatureValue: 1,
            ]],
        ] as CFDictionary)
        let featured = CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
        cache.mutate { cache in
            if cache.count > 512 { cache.removeAll() }
            cache[key] = featured
        }
        return featured
    }
}

// MARK: - Капитель книги

extension SmallCaps {
    /// Капитель, которую просит книга (`font-variant: small-caps`, ADR-105): строчные —
    /// капителью, а при `all` (`all-small-caps`) и прописные (`c2sc`). Настоящая — если
    /// шрифт умеет для всех букв куска, иначе уменьшенными прописными, как у капители
    /// начала главы (ADR-090).
    static func applyBook(to paragraph: NSMutableAttributedString, range: NSRange, all: Bool) {
        guard all else {
            apply(to: paragraph, range: range)
            return
        }
        guard range.length > 0 else { return }
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
        let text = paragraph.string as NSString
        paragraph.addAttribute(NSAttributedString.Key(kCTLigatureAttributeName as String), value: 0, range: range)
        var runs: [(NSRange, CTFont)] = []
        paragraph.enumerateAttribute(fontKey, in: range) { value, run, _ in
            guard let value, CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { return }
            runs.append((run, value as! CTFont))
        }
        for (run, font) in runs {
            let piece = text.substring(with: run)
            if let caps = trueAllSmallCaps(font, for: piece) {
                paragraph.addAttribute(fontKey, value: caps, range: run)
                continue
            }
            let scaled = fallbackFont(for: font)
            let marker = SmallCapsFallback(font: scaled)
            for index in run.location..<NSMaxRange(run) {
                let unit = text.character(at: index)
                guard let scalar = Unicode.Scalar(unit), Character(scalar).isLetter else { continue }
                let upper = Array(String(Character(scalar)).uppercased().utf16)
                guard upper.count == 1,
                      let ownAdvance = advance(of: unit, font: font),
                      let upperAdvance = advance(of: upper[0], font: scaled) else { continue }
                let one = NSRange(location: index, length: 1)
                paragraph.addAttribute(kernKey, value: upperAdvance - ownAdvance, range: one)
                paragraph.addAttribute(smallCapsAttributeName, value: marker, range: one)
            }
        }
    }

    /// Шрифт с `smcp` и `c2sc`, если обе фичи меняют все буквы куска.
    static func trueAllSmallCaps(_ font: CTFont, for text: String) -> CTFont? {
        let lower = String(Set(text.filter { $0.isLowercase }).sorted())
        let upper = String(Set(text.filter { $0.isUppercase }).sorted())
        guard !lower.isEmpty || !upper.isEmpty else { return nil }
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFeatureSettingsAttribute: [
                [kCTFontOpenTypeFeatureTag: "smcp", kCTFontOpenTypeFeatureValue: 1],
                [kCTFontOpenTypeFeatureTag: "c2sc", kCTFontOpenTypeFeatureValue: 1],
            ],
        ] as CFDictionary)
        let caps = CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
        for letters in [lower, upper] where !letters.isEmpty {
            let plain = glyphs(of: letters, font: font)
            let shaped = glyphs(of: letters, font: caps)
            guard !plain.isEmpty, plain.count == shaped.count else { return nil }
            for (a, b) in zip(plain, shaped) where a == b { return nil }
        }
        return caps
    }

    private static func glyphs(of text: String, font: CTFont) -> [CGGlyph] {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTLigatureAttributeName as String): 0,
        ]))
        var result: [CGGlyph] = []
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            result += glyphs
        }
        return result
    }
}
