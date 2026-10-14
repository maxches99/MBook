import CoreGraphics
import CoreText
import Foundation

// MARK: - Подсказки над строкой (ADR-065)

/// Подсказка над трудным словом: короткий перевод мелким шрифтом. Подсказка — не
/// часть строки вёрстки, а рисуется поверх страницы в месте, которое вёрстка
/// заранее оставила пустым: строка главы, смещения и страницы от неё не зависят.
public struct WordHint: Sendable, Hashable {
    /// Слово в строке вёрстки главы (вместе с мягкими переносами внутри него).
    public let range: NSRange
    /// Что написано над словом.
    public let text: String
    /// Словарная форма слова — по ней «знаю», кэш переводов и карточка.
    public let lemma: String
    /// Слово так, как стоит в тексте.
    public let surface: String
    /// Глосса подстрочника (ADR-107): стоит над каждым словом, а не над трудным, —
    /// расставляется плотнее и при нехватке места сжимается, а не пропадает.
    public let isGloss: Bool

    public init(range: NSRange, text: String, lemma: String, surface: String, isGloss: Bool = false) {
        self.range = range
        self.text = text
        self.lemma = lemma
        self.surface = surface
        self.isGloss = isGloss
    }
}

/// Что режим подсказок требует от вёрстки.
public enum WordWiseLayout {
    /// Кегль подсказки относительно кегля строки.
    public static let fontScale = 0.5

    /// Межстрочный интервал с местом под подсказку. CoreText кладёт добавочную
    /// высоту строки над ней, так что подсказка встаёт ровно в этот зазор. Читательский
    /// интервал уважаем: к нему прибавляем немного и не даём стать меньше порога,
    /// при котором подсказка (полкегля) гарантированно помещается. Функция чистая:
    /// при включённом режиме страницы зависят только от интервала, а не от того,
    /// какие слова подсказываются, — приход перевода их не сдвигает.
    public static func lineHeightMultiple(_ base: Double) -> Double {
        max(base + 0.2, 1.6)
    }

    /// Версия правил зазора: входит в сигнатуру кэша страниц, чтобы смена
    /// `lineHeightMultiple` не оставила на диске страницы со старым зазором.
    public static let signatureVersion = 1

    /// Длиннее подсказку не рисуем: обрезаем по границе слова и ставим «…».
    public static let maxCharacters = 18

    /// Из ответа переводчика — короткая подсказка: первый из вариантов через
    /// запятую или точку с запятой, без скобок и лишних пробелов.
    public static func shorten(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let end = text.firstIndex(where: { ",;/(".contains($0) }), end != text.startIndex {
            text = String(text[..<end])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard text.count > maxCharacters else { return text }
        let cut = text.prefix(maxCharacters)
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) >= maxCharacters / 2 {
            return String(cut[..<space]) + "…"
        }
        return String(cut) + "…"
    }
}

/// Где подсказка нарисована на странице, в координатах колонки (ось Y вверх).
public struct HintPlacement: @unchecked Sendable {
    public let hint: WordHint
    /// Что нарисовано: текст подсказки, у глоссы — может быть обрезан под место (ADR-107).
    public let label: String
    /// Левый край текста подсказки и его базовая линия.
    public let origin: CGPoint
    public let width: CGFloat
    public let ascent: CGFloat
    public let descent: CGFloat
    /// Зона попадания: от подсказки вниз до верха слова.
    public let hitRect: CGRect
    /// Кегль подсказки и шрифт слова, от которого он взят.
    let font: CTFont

    /// Прямоугольник самого текста подсказки.
    public var textRect: CGRect {
        CGRect(x: origin.x, y: origin.y - descent, width: width, height: ascent + descent)
    }
}

extension PageLayout {
    /// Расставить подсказки страницы. Слово, которое переносится на другую строку,
    /// подсказывается над первой своей частью. Подсказка, которой не хватило места
    /// (строка без межстрочного зазора — картинка, код) или которая налезает на
    /// соседнюю слева, не рисуется: порядок слева направо, побеждает та, что левее.
    public func hintPlacements(_ hints: [WordHint], in chapter: TypesetChapter) -> [HintPlacement] {
        guard !hints.isEmpty, !lines.isEmpty else { return [] }
        if hints.contains(where: \.isGloss) { return glossPlacements(hints, in: chapter) }
        let visible = visibleRange
        let string = chapter.attributed
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let lineRanges = lines.map { CTLineGetStringRange($0) }
        let metrics = lines.map { line -> (ascent: CGFloat, descent: CGFloat) in
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return (ascent, descent)
        }

        var result: [HintPlacement] = []
        var lastRight: [Int: CGFloat] = [:]
        for hint in hints.sorted(by: { $0.range.location < $1.range.location }) {
            let location = hint.range.location
            guard hint.range.length > 0, location >= visible.location,
                  location < visible.location + visible.length, location < string.length,
                  let lineIndex = lineRanges.firstIndex(where: { location >= $0.location && location < $0.location + $0.length })
            else { continue }

            let line = lines[lineIndex]
            let lineEnd = lineRanges[lineIndex].location + lineRanges[lineIndex].length
            let start = CTLineGetOffsetForStringIndex(line, location, nil)
            let end = CTLineGetOffsetForStringIndex(line, min(location + hint.range.length, lineEnd), nil)
            guard end > start else { continue }

            // Шрифт подсказки — гарнитура слова, но без жирного и курсива («опорные
            // буквы» не должны делать подсказку жирной).
            guard let raw = string.attribute(fontKey, at: location, effectiveRange: nil),
                  CFGetTypeID(raw as CFTypeRef) == CTFontGetTypeID() else { continue }
            let wordFont = raw as! CTFont
            let size = CTFontGetSize(wordFont) * WordWiseLayout.fontScale
            let font = CTFontCreateCopyWithSymbolicTraits(wordFont, size, nil, [], [.traitBold, .traitItalic])
                ?? CTFontCreateCopyWithAttributes(wordFont, size, nil, nil)
            let ascent = CTFontGetAscent(font)
            let descent = CTFontGetDescent(font)

            let label = CTLineCreateWithAttributedString(NSAttributedString(
                string: hint.text, attributes: [fontKey: font]
            ))
            let width = CGFloat(CTLineGetTypographicBounds(label, nil, nil, nil))
            guard width > 0 else { continue }

            // Зазор над строкой: до низа предыдущей строки (у первой — до верха колонки).
            let lineTop = origins[lineIndex].y + metrics[lineIndex].ascent
            let ceiling = lineIndex > 0
                ? origins[lineIndex - 1].y - metrics[lineIndex - 1].descent
                : columnSize.height
            let free = ceiling - lineTop
            let box = ascent + descent
            guard free >= box * 0.9 else { continue }

            let center = origins[lineIndex].x + (start + end) / 2
            let x = min(max(center - width / 2, 0), max(columnSize.width - width, 0))
            if let right = lastRight[lineIndex], x < right + 3 { continue }
            lastRight[lineIndex] = x + width

            // Ближе к слову, чем к предыдущей строке: подсказка читается как приставка к слову.
            let baseline = lineTop + descent + max(free - box, 0) * 0.35
            // От верха слова до верха подсказки: палец, попавший в зазор, — тап по подсказке.
            let hitBottom = lineTop - 2
            let hitTop = baseline + ascent + 2
            let hit = CGRect(
                x: min(x, origins[lineIndex].x + start) - 4,
                y: hitBottom,
                width: max(x + width, origins[lineIndex].x + end) - min(x, origins[lineIndex].x + start) + 8,
                height: hitTop - hitBottom
            )
            result.append(HintPlacement(
                hint: hint, label: hint.text, origin: CGPoint(x: x, y: baseline), width: width,
                ascent: ascent, descent: descent, hitRect: hit, font: font
            ))
        }
        return result
    }

    /// Подсказка под пальцем.
    public func hint(at point: CGPoint, among hints: [WordHint], in chapter: TypesetChapter) -> WordHint? {
        hintPlacements(hints, in: chapter)
            .filter { $0.hitRect.contains(point) }
            .min { hypot($0.textRect.midX - point.x, $0.textRect.midY - point.y)
                < hypot($1.textRect.midX - point.x, $1.textRect.midY - point.y) }?
            .hint
    }
}

extension PageRenderer {
    /// Подсказки — мелким тихим цветом, тем же, что вставленный перевод (ADR-050).
    func drawHints(_ hints: [WordHint], layout: PageLayout, chapter: TypesetChapter, context: CGContext, theme: ReaderTheme) {
        let placements = layout.hintPlacements(hints, in: chapter)
        guard !placements.isEmpty else { return }
        context.saveGState()
        for placement in placements {
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: placement.label,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): placement.font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.translation,
                ]
            ))
            context.textPosition = placement.origin
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }
}

extension TypesetChapter {
    /// Слово, заданное смещением и длиной в единицах читателя (без мягких переносов
    /// и вставленного перевода), — в строке вёрстки. Начало — после скрытого куска,
    /// который стоит вплотную перед ним; длина считает только знаки читателя, поэтому
    /// мягкий перенос внутри слова входит в диапазон. nil — слово не помещается в главу.
    public func typesetRange(plainOffset: Int, plainLength: Int) -> NSRange? {
        guard plainOffset >= 0, plainLength > 0, plainOffset + plainLength <= self.plainLength else { return nil }
        // Начало — первый знак слова, конец — сразу за последним: скрытые знаки
        // внутри (мягкий перенос, соединители формулы) входят в диапазон.
        let start = index(forPlainOffset: plainOffset)
        let last = index(forPlainOffset: plainOffset + plainLength - 1)
        return NSRange(location: start, length: last + 1 - start)
    }
}
