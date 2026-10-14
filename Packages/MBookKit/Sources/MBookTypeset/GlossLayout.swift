import CoreGraphics
import CoreText
import Foundation

// MARK: - Подстрочник (ADR-107)

/// Как глоссы подстрочника ложатся в зазор между строками. Место то же, что у
/// подсказок Word Wise (ADR-065): вёрстка держит зазор над каждой строкой, глосса
/// рисуется поверх страницы и строку не двигает. Отличие — плотность: у Word Wise
/// подсказка над редким словом и лишняя просто не рисуется, а глосса стоит над
/// каждым словом, поэтому делит строку с соседками и при нехватке места сначала
/// мельчает, потом обрезается — но не пропадает.
public enum GlossLayout {
    /// Кегль глоссы относительно кегля строки: обычный — как у подсказки, самый мелкий —
    /// когда глоссе тесно между соседками. Меньше 0,42 на телефоне не читается.
    public static let fontScale = WordWiseLayout.fontScale
    public static let minimumFontScale = 0.42
    /// Между глоссами соседних слов — не меньше этого, иначе они слипаются в строку.
    public static let spacing: CGFloat = 3
    /// Уже места глосса не рисуется: из «…» и одной буквы ничего не понять.
    public static let minimumCharacters = 2
}

extension PageLayout {
    /// Расставить глоссы страницы. Каждой глоссе — своя полоса над строкой: от середины
    /// промежутка с левой соседкой до середины промежутка с правой (у крайних — до края
    /// колонки). Внутри полосы глосса центрируется над своим словом; не влезает — кегль
    /// меньше, всё равно не влезает — текст обрезается с «…». Полосы не пересекаются,
    /// поэтому глоссы не налезают друг на друга при любой ширине перевода.
    func glossPlacements(_ hints: [WordHint], in chapter: TypesetChapter) -> [HintPlacement] {
        let visible = visibleRange
        let string = chapter.attributed
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let lineRanges = lines.map { CTLineGetStringRange($0) }

        // Слова по строкам: где каждое начинается и кончается по горизонтали.
        struct Word {
            let hint: WordHint
            let start: CGFloat
            let end: CGFloat
            let font: CTFont
        }
        var byLine: [Int: [Word]] = [:]
        for hint in hints {
            let location = hint.range.location
            guard hint.range.length > 0, !hint.text.isEmpty, location >= visible.location,
                  location < visible.location + visible.length, location < string.length,
                  let lineIndex = lineRanges.firstIndex(where: { location >= $0.location && location < $0.location + $0.length })
            else { continue }
            let line = lines[lineIndex]
            let lineEnd = lineRanges[lineIndex].location + lineRanges[lineIndex].length
            let start = CTLineGetOffsetForStringIndex(line, location, nil)
            let end = CTLineGetOffsetForStringIndex(line, min(location + hint.range.length, lineEnd), nil)
            guard end > start,
                  let raw = string.attribute(fontKey, at: location, effectiveRange: nil),
                  CFGetTypeID(raw as CFTypeRef) == CTFontGetTypeID() else { continue }
            let x = origins[lineIndex].x
            byLine[lineIndex, default: []].append(Word(hint: hint, start: x + start, end: x + end, font: raw as! CTFont))
        }

        var result: [HintPlacement] = []
        for lineIndex in byLine.keys.sorted() {
            let words = byLine[lineIndex]!.sorted { $0.start < $1.start }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(lines[lineIndex], &ascent, &descent, nil)
            let lineTop = origins[lineIndex].y + ascent
            let ceiling: CGFloat
            if lineIndex > 0 {
                var previousDescent: CGFloat = 0
                CTLineGetTypographicBounds(lines[lineIndex - 1], nil, &previousDescent, nil)
                ceiling = origins[lineIndex - 1].y - previousDescent
            } else {
                ceiling = columnSize.height
            }
            let free = ceiling - lineTop

            for (index, word) in words.enumerated() {
                let left = index == 0 ? 0 : (words[index - 1].end + word.start) / 2 + GlossLayout.spacing / 2
                let right = index == words.count - 1 ? columnSize.width : (word.end + words[index + 1].start) / 2 - GlossLayout.spacing / 2
                guard right - left > 1,
                      let fitted = Self.fitGloss(word.hint.text, wordFont: word.font, width: right - left)
                else { continue }
                let font = fitted.font
                let glyphAscent = CTFontGetAscent(font)
                let glyphDescent = CTFontGetDescent(font)
                let box = glyphAscent + glyphDescent
                // Строка без зазора (картинка, код) — глоссе негде стоять.
                guard free >= box * 0.9 else { continue }
                let center = (word.start + word.end) / 2
                let x = min(max(center - fitted.width / 2, left), right - fitted.width)
                let baseline = lineTop + glyphDescent + max(free - box, 0) * 0.35
                let hitBottom = lineTop - 2
                let hitTop = baseline + glyphAscent + 2
                let hitLeft = min(x, word.start)
                let hitRight = max(x + fitted.width, word.end)
                result.append(HintPlacement(
                    hint: word.hint, label: fitted.label, origin: CGPoint(x: x, y: baseline), width: fitted.width,
                    ascent: glyphAscent, descent: glyphDescent,
                    hitRect: CGRect(x: hitLeft, y: hitBottom, width: hitRight - hitLeft, height: hitTop - hitBottom),
                    font: font
                ))
            }
        }
        return result
    }

    /// Глосса под ширину полосы: обычным кеглем, мельче, мельче и обрезанная. nil — не
    /// помещаются даже две буквы.
    static func fitGloss(_ text: String, wordFont: CTFont, width: CGFloat) -> (label: String, font: CTFont, width: CGFloat)? {
        let size = CTFontGetSize(wordFont)
        func font(_ scale: Double) -> CTFont {
            CTFontCreateCopyWithSymbolicTraits(wordFont, size * scale, nil, [], [.traitBold, .traitItalic])
                ?? CTFontCreateCopyWithAttributes(wordFont, size * scale, nil, nil)
        }
        func measure(_ label: String, _ font: CTFont) -> CGFloat {
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: label, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            ))
            return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        let regular = font(GlossLayout.fontScale)
        let regularWidth = measure(text, regular)
        if regularWidth <= width { return (text, regular, regularWidth) }
        let small = font(GlossLayout.minimumFontScale)
        let smallWidth = measure(text, small)
        if smallWidth <= width { return (text, small, smallWidth) }
        // Обрезаем по знакам: самый длинный префикс, который с «…» помещается.
        let characters = Array(text)
        var low = 0
        var high = characters.count - 1
        var best: (String, CGFloat)?
        while low <= high {
            let middle = (low + high) / 2
            let candidate = String(characters[..<middle]).trimmingCharacters(in: .whitespaces) + "…"
            let candidateWidth = measure(candidate, small)
            if candidateWidth <= width {
                if middle >= GlossLayout.minimumCharacters { best = (candidate, candidateWidth) }
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best.map { ($0.0, small, $0.1) }
    }
}
