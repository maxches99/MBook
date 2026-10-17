import CoreText
import Foundation

/// Знак ударения (U+0301) над гласной. Не во всех шрифтах он «комбинирующий»: у
/// Georgia, например, это обычный знак с шириной, и он встаёт после буквы с зазором
/// («То´му»). Для такого шрифта знак подтягиваем на середину буквы кернингом и
/// возвращаем общую ширину, чтобы строка не поехала.
enum StressMarks {
    private static let marks: Set<UInt16> = [0x0301, 0x0300]
    /// Лишняя ширина знака, начиная с которой он считается «не комбинирующим», в кеглях.
    private static let spacingThreshold: CGFloat = 0.3

    private struct Key: Hashable {
        let font: UnsafeMutableRawPointer
        let base: UInt16
        let mark: UInt16
    }

    /// Поправка для пары «буква + знак»: на сколько сдвинуть знак влево и сколько
    /// ширины ему вернуть. `nil` — шрифт справляется сам.
    private struct Fix {
        let shift: CGFloat
        let restore: CGFloat
    }

    private static let cache = LockedBox<[Key: Fix?]>([:])

    static func fix(_ text: NSMutableAttributedString, range: NSRange) {
        let units = text.string as NSString
        guard range.length > 1 else { return }
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
        for index in (range.location + 1)..<NSMaxRange(range) {
            let mark = units.character(at: index)
            guard marks.contains(mark) else { continue }
            let base = units.character(at: index - 1)
            guard base != 0x00AD, let scalar = Unicode.Scalar(base), Character(scalar).isLetter,
                  let value = text.attribute(fontKey, at: index - 1, effectiveRange: nil),
                  CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { continue }
            let font = value as! CTFont
            guard let fix = correction(font: font, base: base, mark: mark) else { continue }
            addKern(text, at: index - 1, key: kernKey, amount: -fix.shift)
            addKern(text, at: index, key: kernKey, amount: fix.shift - fix.restore)
        }
    }

    private static func addKern(_ text: NSMutableAttributedString, at index: Int, key: NSAttributedString.Key, amount: CGFloat) {
        let current = (text.attribute(key, at: index, effectiveRange: nil) as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
        text.addAttribute(key, value: current + amount, range: NSRange(location: index, length: 1))
    }

    private static func correction(font: CTFont, base: UInt16, mark: UInt16) -> Fix? {
        let key = Key(font: Unmanaged.passUnretained(font).toOpaque(), base: base, mark: mark)
        if let known = cache.value[key] { return known }
        let result = measure(font: font, base: base, mark: mark)
        cache.mutate { $0[key] = result }
        return result
    }

    private static func measure(font: CTFont, base: UInt16, mark: UInt16) -> Fix? {
        let size = CTFontGetSize(font)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        func width(_ units: [UInt16]) -> CGFloat {
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: String(decoding: units, as: UTF16.self), attributes: attributes))
            return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        let baseWidth = width([base])
        let extra = width([base, mark]) - baseWidth
        guard extra > size * spacingThreshold else { return nil }

        var characters = [base, mark]
        var glyphs = [CGGlyph](repeating: 0, count: 2)
        guard CTFontGetGlyphsForCharacters(font, &characters, &glyphs, 2), glyphs[0] != 0, glyphs[1] != 0 else { return nil }
        var boxes = [CGRect](repeating: .zero, count: 2)
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyphs, &boxes, 2)
        guard !boxes[0].isNull, !boxes[1].isNull else { return nil }
        // Знак стоит там, где кончилась буква: его середина — на `baseWidth + midX(знак)`,
        // а должна быть над серединой буквы.
        let shift = baseWidth + boxes[1].midX - boxes[0].midX
        return Fix(shift: shift, restore: extra)
    }
}
