import CoreGraphics
import CoreText
import Foundation

/// Кегль перевода в рамке реплики (ADR-091): самый крупный, при котором текст
/// по словам помещается в рамку, но не крупнее оригинала. Не поместился и при самом
/// мелком — мелкий (показ дожмёт его сам и обрежет хвост многоточием).
public enum ComicTextFitter {
    /// Размер текста при ширине строки `width` и кегле `fontSize`, и ширина самого длинного слова.
    public typealias Measure = (_ text: String, _ fontSize: CGFloat, _ width: CGFloat) -> (size: CGSize, longestWord: CGFloat)

    public struct Fit: Equatable, Sendable {
        public var fontSize: CGFloat
        /// Поместился ли текст целиком.
        public var fits: Bool
    }

    /// `maxFont` — потолок (размер знака оригинала), `minFont` — пол.
    public static func fit(_ text: String, in size: CGSize, maxFont: CGFloat, minFont: CGFloat = 6,
                           measure: Measure = coreTextMeasure) -> Fit {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let top = max(maxFont, minFont)
        guard !text.isEmpty, size.width > 1, size.height > 1 else { return Fit(fontSize: top, fits: true) }
        func fits(_ font: CGFloat) -> Bool {
            let measured = measure(text, font, size.width)
            return measured.size.height <= size.height + 0.5 && measured.longestWord <= size.width + 0.5
        }
        if fits(top) { return Fit(fontSize: top, fits: true) }
        guard fits(minFont) else { return Fit(fontSize: minFont, fits: false) }
        // Двоичный поиск с точностью до четверти пункта.
        var low = minFont, high = top
        while high - low > 0.25 {
            let middle = (low + high) / 2
            if fits(middle) { low = middle } else { high = middle }
        }
        return Fit(fontSize: (low * 4).rounded(.down) / 4, fits: true)
    }

    /// Замер системным шрифтом через Core Text — тем же, каким рисует показ
    /// (полужирный, выравнивание по центру).
    public static func coreTextMeasure(_ text: String, _ fontSize: CGFloat, _ width: CGFloat) -> (size: CGSize, longestWord: CGFloat) {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let attributed = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil
        )
        var longest: CGFloat = 0
        for word in text.split(whereSeparator: { $0.isWhitespace }) where word.count > 1 {
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: String(word), attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            ))
            longest = max(longest, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        }
        // У японского и китайского слов через пробел нет — переносить можно где угодно.
        if ComicBubbleGrouper.isCJK(text) { longest = 0 }
        return (CGSize(width: ceil(size.width), height: ceil(size.height)), longest)
    }
}
