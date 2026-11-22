import CoreGraphics
import CoreText
import Foundation

// Начало главы (ADR-090): буквица, капитель первой строки, спуск и украшение под
// заголовком. Текст главы при этом не меняется ни на знак: буква буквицы остаётся
// буквой абзаца (поиск, цитаты, место чтения, VoiceOver), меняется только то, как
// она лежит в строке и как нарисована.

/// Буквица: значение — `InitialPlacement`, на всех знаках буквицы (кавычка или тире
/// с пробелом перед буквой и сама буква).
public let initialAttributeName = NSAttributedString.Key("MBookInitial")
/// Только на первом знаке приподнятой буквицы: здесь её рисовать.
let initialHeadAttributeName = NSAttributedString.Key("MBookInitialHead")
/// Капитель там, где в шрифте настоящей нет: значение — `SmallCapsFallback`.
let smallCapsAttributeName = NSAttributedString.Key("MBookSmallCaps")
/// Украшение под заголовком главы: значение — `OrnamentMark`, на всём заголовке.
let ornamentAttributeName = NSAttributedString.Key("MBookOrnament")

/// Как сверстана буквица. Знаки буквицы в строке — нулевой ширины (опущенная) или
/// один знак шириной во всю букву (приподнятая); сама буква рисуется отдельно,
/// кусками `pieces`, от точки привязки: у опущенной — левый край колонки на базовой
/// линии первой строки абзаца, у приподнятой — начало её знака в строке.
public final class InitialPlacement: @unchecked Sendable {
    public enum Kind: Sendable { case dropped, raised }

    struct Piece {
        let line: CTLine
        let offset: CGPoint
    }

    public let kind: Kind
    /// Высота в строках текста.
    public let lines: Int
    let pieces: [Piece]
    /// Сколько занимает нарисованное, от точки привязки (ось Y вверх).
    public let bounds: CGRect
    /// Опущенная: ширина, которую обтекает текст, от левого края колонки.
    public let wrapWidth: CGFloat
    /// Шаг базовых линий абзаца и высота прописной основного шрифта.
    public let lineAdvance: CGFloat
    public let bodyCapHeight: CGFloat
    /// Приподнятая: ширина и подъём знака в строке.
    let advance: CGFloat
    let ascent: CGFloat
    /// Подъём и спуск основного шрифта: у скрытых знаков буквицы ширины нет, а высота
    /// строки — как у текста. С нулевой высотой первой строки кадра и вырезом
    /// CoreText зацикливается.
    let bodyAscent: CGFloat
    let bodyDescent: CGFloat

    init(kind: Kind, lines: Int, pieces: [Piece], bounds: CGRect, wrapWidth: CGFloat,
         lineAdvance: CGFloat, bodyCapHeight: CGFloat, advance: CGFloat, ascent: CGFloat,
         bodyAscent: CGFloat, bodyDescent: CGFloat) {
        self.kind = kind
        self.lines = lines
        self.pieces = pieces
        self.bounds = bounds
        self.wrapWidth = wrapWidth
        self.lineAdvance = lineAdvance
        self.bodyCapHeight = bodyCapHeight
        self.advance = advance
        self.ascent = ascent
        self.bodyAscent = bodyAscent
        self.bodyDescent = bodyDescent
    }

    /// Делегат скрытых знаков буквицы: нулевая ширина, высота основного шрифта.
    func makeHiddenDelegate() -> CTRunDelegate? {
        Self.delegate(width: 0, ascent: bodyAscent, descent: bodyDescent)
    }

    /// Делегат знака приподнятой буквицы: строка резервирует ширину и высоту буквы.
    func makeDelegate() -> CTRunDelegate? {
        Self.delegate(width: advance, ascent: ascent, descent: 0)
    }

    private static func delegate(width: CGFloat, ascent: CGFloat, descent: CGFloat) -> CTRunDelegate? {
        let callbacks = CTRunDelegateCallbacks(
            version: kCTRunDelegateCurrentVersion,
            dealloc: { pointer in pointer.deallocate() },
            getAscent: { pointer in pointer.assumingMemoryBound(to: CGFloat.self)[1] },
            getDescent: { pointer in pointer.assumingMemoryBound(to: CGFloat.self)[2] },
            getWidth: { pointer in pointer.assumingMemoryBound(to: CGFloat.self)[0] }
        )
        let storage = UnsafeMutablePointer<CGFloat>.allocate(capacity: 3)
        storage[0] = width
        storage[1] = ascent
        storage[2] = descent
        guard let delegate = withUnsafePointer(to: callbacks, { CTRunDelegateCreate($0, storage) }) else {
            storage.deallocate()
            return nil
        }
        return delegate
    }

    /// Нарисовать от точки привязки цветом заливки контекста.
    func draw(at anchor: CGPoint, in context: CGContext) {
        for piece in pieces {
            context.textPosition = CGPoint(x: anchor.x + piece.offset.x, y: anchor.y + piece.offset.y)
            CTLineDraw(piece.line, context)
        }
    }
}

/// Буквица в главе: её знаки и как она сверстана.
public struct InitialMark: @unchecked Sendable {
    public let range: NSRange
    public let placement: InitialPlacement
}

/// Капитель, нарисованная уменьшенными прописными: в шрифте нет своей. Ширину знаков
/// строка уже получила через трекинг, здесь — шрифт, которым рисовать.
final class SmallCapsFallback: @unchecked Sendable {
    let font: CTFont

    init(font: CTFont) {
        self.font = font
    }
}

/// Украшение под заголовком: что рисовать и сколько места под него оставлено.
final class OrnamentMark: @unchecked Sendable {
    let kind: ChapterOrnament
    let gap: CGFloat
    let glyph: CTLine?
    let ruleWidth: CGFloat

    init(kind: ChapterOrnament, gap: CGFloat, glyph: CTLine?, ruleWidth: CGFloat) {
        self.kind = kind
        self.gap = gap
        self.glyph = glyph
        self.ruleWidth = ruleWidth
    }
}

// MARK: - Кадр страницы

extension TypesetChapter {
    /// Кадр страницы с учётом начала главы. Один и тот же для пагинатора и отрисовки —
    /// иначе разбивка и картинка разъедутся. Спуск: у первой страницы главы колонка
    /// ниже на `openingSink` (интервал перед первым абзацем кадра CoreText не ставит).
    /// Опущенная буквица: в кадр добавляется вырез слева на её строки; строки рядом
    /// становятся короче, текст обтекает букву.
    func makeFrame(_ framesetter: CTFramesetter, range: CFRange, columnSize: CGSize) -> CTFrame {
        var height = columnSize.height
        if range.location == 0, openingSink > 0, columnSize.height - openingSink >= columnSize.height * 0.5 {
            height -= openingSink
        }
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: columnSize.width, height: height), transform: nil)
        var frame = CTFramesetterCreateFrame(framesetter, range, path, nil)
        let dropped = initials.filter { $0.placement.kind == .dropped && $0.range.location >= range.location }
        guard !dropped.isEmpty else { return frame }

        // Каждый вырез может сдвинуть строки ниже — следующую буквицу ищем в новом кадре.
        var exclusions: [CGRect] = []
        var placed = 0
        while placed < dropped.count {
            let visible = CTFrameGetVisibleStringRange(frame)
            let end = visible.location + visible.length
            let mark = dropped[placed]
            guard mark.range.location < end,
                  let (_, baseline) = Self.line(containing: mark.range.location, in: frame) else { break }
            let placement = mark.placement
            let bottom = baseline - CGFloat(placement.lines - 1) * placement.lineAdvance - 1
            let top = baseline + placement.bodyCapHeight + 1
            exclusions.append(CGRect(x: -1, y: bottom, width: placement.wrapWidth + 1, height: top - bottom))
            let clipping = exclusions.map { rect in
                [kCTFramePathClippingPathAttributeName: CGPath(rect: rect, transform: nil)] as CFDictionary
            }
            let attributes = [kCTFrameClippingPathsAttributeName: clipping] as CFDictionary
            frame = CTFramesetterCreateFrame(framesetter, range, path, attributes)
            placed += 1
        }
        return frame
    }

    /// Строка кадра, в которой лежит позиция, и её базовая линия.
    static func line(containing location: Int, in frame: CTFrame) -> (index: Int, baseline: CGFloat)? {
        let lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        guard let index = lines.firstIndex(where: { line in
            let range = CTLineGetStringRange(line)
            return location >= range.location && location < range.location + max(range.length, 1)
        }) else { return nil }
        var origin = CGPoint.zero
        CTFrameGetLineOrigins(frame, CFRange(location: index, length: 1), &origin)
        return (index, origin.y)
    }
}

// MARK: - Знаки

enum OpeningText {
    /// Открывающие кавычки и скобки, которые встают перед буквой буквицы.
    static func isOpeningQuote(_ unit: unichar) -> Bool {
        [0x00AB, 0x201E, 0x201C, 0x0022, 0x2018, 0x201A, 0x2039, 0x0027, 0x0028, 0x005B].contains(unit)
    }

    static func isDash(_ unit: unichar) -> Bool {
        unit == 0x2014 || unit == 0x2013 || unit == 0x2012 || unit == 0x2015 || unit == 0x002D
    }

    static func isSpace(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x00A0 || unit == 0x2009 || unit == 0x202F || unit == 0x2007
    }

    /// Знаки буквицы в начале абзаца: кавычки (или тире прямой речи с пробелом) и
    /// буква либо цифра. nil — абзац начинается не с текста.
    static func initialUnit(in text: NSString) -> (prefix: NSRange, letter: NSRange)? {
        var index = 0
        while index < text.length, isOpeningQuote(text.character(at: index)) { index += 1 }
        if index == 0, index < text.length, isDash(text.character(at: index)) {
            index += 1
            while index < text.length, isSpace(text.character(at: index)) { index += 1 }
            while index < text.length, isOpeningQuote(text.character(at: index)) { index += 1 }
        }
        guard index < text.length, index <= 4 else { return nil }
        let letter = text.rangeOfComposedCharacterSequence(at: index)
        guard let scalar = Unicode.Scalar(text.character(at: index)),
              CharacterSet.alphanumerics.contains(scalar) else { return nil }
        return (NSRange(location: 0, length: index), letter)
    }

    /// Концы слов начиная с позиции (позиция сразу за последним знаком слова).
    /// Неразрывный пробел слово не рвёт: «1 000» — одно слово.
    static func wordEnds(in text: NSString, from start: Int, limit: Int) -> [Int] {
        var ends: [Int] = []
        var index = start
        while index < text.length, ends.count < limit {
            while index < text.length, isBreakingSpace(text.character(at: index)) { index += 1 }
            guard index < text.length else { break }
            while index < text.length, !isBreakingSpace(text.character(at: index)) { index += 1 }
            ends.append(index)
        }
        return ends
    }

    private static func isBreakingSpace(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x0A || unit == 0x2028 || unit == 0x2029 || unit == 0x09
    }

    /// Слово кончается знаком, после которого «первые слова» обрываются.
    static func endsPhrase(_ text: NSString, wordEnd: Int, wordStart: Int) -> Bool {
        var last = wordEnd - 1
        // Закрывающие кавычки и скобки не в счёт: «слово»,
        while last > wordStart, [0x00BB, 0x201D, 0x2019, 0x0022, 0x0029, 0x005D].contains(text.character(at: last)) {
            last -= 1
        }
        guard last >= wordStart else { return false }
        return [0x2C, 0x2E, 0x3B, 0x3A, 0x21, 0x3F, 0x2026].contains(text.character(at: last))
    }
}

// MARK: - Капитель

enum SmallCaps {
    /// Шрифт с настоящей капителью (`smcp`), если она в нём есть для всех строчных
    /// букв текста. Iowan Old Style умеет латиницу, но не кириллицу — тогда nil.
    static func trueSmallCaps(_ font: CTFont, for text: String) -> CTFont? {
        let letters = String(Set(text.filter { $0.isLowercase }).sorted())
        guard !letters.isEmpty else { return nil }
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFeatureSettingsAttribute: [[
                kCTFontOpenTypeFeatureTag: "smcp",
                kCTFontOpenTypeFeatureValue: 1,
            ]],
        ] as CFDictionary)
        let smallCaps = CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
        let plain = glyphs(letters, font: font)
        let shaped = glyphs(letters, font: smallCaps)
        guard !plain.isEmpty, plain.count == shaped.count else { return nil }
        for (a, b) in zip(plain, shaped) where a == b { return nil }
        return smallCaps
    }

    private static func glyphs(_ text: String, font: CTFont) -> [CGGlyph] {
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

    /// Кегль уменьшенных прописных: около высоты строчных, чуть выше — так
    /// капитель не теряется рядом со строчными.
    static func fallbackFont(for font: CTFont) -> CTFont {
        let cap = CTFontGetCapHeight(font)
        let ratio = cap > 0 ? CTFontGetXHeight(font) / cap * 1.05 : 0.75
        return CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * min(max(ratio, 0.7), 0.85), nil, nil)
    }

    /// Капитель на диапазоне абзаца. Настоящая — сменой шрифта; иначе строчные
    /// получают ширину уменьшенной прописной (трекинг), а рисует их `PageRenderer`.
    static func apply(to paragraph: NSMutableAttributedString, range: NSRange) {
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
            if let smallCaps = trueSmallCaps(font, for: text.substring(with: run)) {
                paragraph.addAttribute(fontKey, value: smallCaps, range: run)
                continue
            }
            let scaled = fallbackFont(for: font)
            let marker = SmallCapsFallback(font: scaled)
            for index in run.location..<NSMaxRange(run) {
                let unit = text.character(at: index)
                guard let scalar = Unicode.Scalar(unit), Character(scalar).isLowercase else { continue }
                let upper = Array(String(Character(scalar)).uppercased().utf16)
                guard upper.count == 1,
                      let lowerAdvance = advance(of: unit, font: font),
                      let upperAdvance = advance(of: upper[0], font: scaled) else { continue }
                let one = NSRange(location: index, length: 1)
                paragraph.addAttribute(kernKey, value: upperAdvance - lowerAdvance, range: one)
                paragraph.addAttribute(smallCapsAttributeName, value: marker, range: one)
            }
        }
    }

    static func advance(of unit: unichar, font: CTFont) -> CGFloat? {
        var character = unit
        var glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1), glyph != 0 else { return nil }
        var size = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &size, 1)
        return size.width
    }

    /// Нарисовать прогон капителью: на месте каждого строчного знака — уменьшенная
    /// прописная. Позиции — те, что строка уже посчитала (с трекингом и выключкой).
    static func draw(run: CTRun, fallback: SmallCapsFallback, string: NSString, origin: CGPoint, in context: CGContext) {
        let count = CTRunGetGlyphCount(run)
        guard count > 0 else { return }
        var positions = [CGPoint](repeating: .zero, count: count)
        var indices = [CFIndex](repeating: 0, count: count)
        CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
        CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
        // Позиции прогона с расширенными глифами (ADR-105) — в пространстве его текстовой
        // матрицы: в строку их возвращает она же.
        let matrix = CTRunGetTextMatrix(run)
        let scale = CGAffineTransform(a: matrix.a, b: matrix.b, c: matrix.c, d: matrix.d, tx: 0, ty: 0)
        for index in positions.indices { positions[index] = positions[index].applying(scale) }
        var glyphs: [CGGlyph] = []
        var points: [CGPoint] = []
        for (glyphIndex, stringIndex) in indices.enumerated() where stringIndex < string.length {
            let unit = string.character(at: stringIndex)
            guard let scalar = Unicode.Scalar(unit) else { continue }
            var upper = Array(String(Character(scalar)).uppercased().utf16)
            guard upper.count == 1 else { continue }
            var glyph: CGGlyph = 0
            guard CTFontGetGlyphsForCharacters(fallback.font, &upper[0], &glyph, 1) else { continue }
            glyphs.append(glyph)
            points.append(CGPoint(x: origin.x + positions[glyphIndex].x, y: origin.y + positions[glyphIndex].y))
        }
        guard !glyphs.isEmpty else { return }
        context.textPosition = .zero
        CTFontDrawGlyphs(fallback.font, glyphs, points, glyphs.count, context)
    }
}
