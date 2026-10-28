import CoreGraphics
import CoreText
import Foundation

/// Замеры качества набора на сверстанных страницах (ADR-105): сколько переносов и
/// «лесенок» из них, насколько разные пробелы в выключенных строках, сколько «рек» —
/// пробелов, которые стоят друг под другом три строки подряд и складываются в белую
/// дорожку через абзац. Считается по тем же строкам, что рисует `PageRenderer`.
public struct TypographyMetrics: Sendable {
    public var lines = 0
    /// Строки, выключенные по формату: не последние в абзаце.
    public var justifiedLines = 0
    public var hyphenatedLines = 0
    /// Цепочки из двух и больше переносов подряд и самая длинная из них.
    public var hyphenLadders = 0
    public var longestLadder = 0
    /// Пробелы в выключенных строках: ширина относительно обычного пробела шрифта.
    public var spaces = 0
    public var spaceSum = 0.0
    public var spaceSquares = 0.0
    public var spaceMax = 0.0
    /// Строки, где пробел шире полутора обычных («дыры») и уже 0,8 обычного.
    public var looseLines = 0
    public var tightLines = 0
    /// Разница средних пробелов соседних строк абзаца, в долях обычного пробела:
    /// тесная строка под разреженной — то, против чего у Кнута — Пласса классы плотности.
    public var neighbourSum = 0.0
    public var neighbourPairs = 0
    /// Реки: цепочки пробелов, перекрывающихся по горизонтали, через три строки и больше.
    public var rivers = 0
    /// Типографская вёрстка: строки абзацев с выбранными разрывами, которые CoreText
    /// всё же разорвал по-своему (должно быть 0), и абзацы, оставленные CoreText.
    public var mismatches = 0
    public var fallbackParagraphs = 0
    public var typographicParagraphs = 0

    public init() {}

    public var spaceMean: Double { spaces > 0 ? spaceSum / Double(spaces) : 0 }
    public var spaceDeviation: Double {
        guard spaces > 1 else { return 0 }
        let mean = spaceMean
        return max(spaceSquares / Double(spaces) - mean * mean, 0).squareRoot()
    }
    public var neighbourMean: Double { neighbourPairs > 0 ? neighbourSum / Double(neighbourPairs) : 0 }

    public mutating func add(_ other: TypographyMetrics) {
        lines += other.lines
        justifiedLines += other.justifiedLines
        hyphenatedLines += other.hyphenatedLines
        hyphenLadders += other.hyphenLadders
        longestLadder = max(longestLadder, other.longestLadder)
        spaces += other.spaces
        spaceSum += other.spaceSum
        spaceSquares += other.spaceSquares
        spaceMax = max(spaceMax, other.spaceMax)
        looseLines += other.looseLines
        tightLines += other.tightLines
        neighbourSum += other.neighbourSum
        neighbourPairs += other.neighbourPairs
        rivers += other.rivers
        mismatches += other.mismatches
        fallbackParagraphs += other.fallbackParagraphs
        typographicParagraphs += other.typographicParagraphs
    }

    /// Замеры главы по её страницам.
    public static func measure(chapter: TypesetChapter, pages: [PageBox], columnSize: CGSize) -> TypographyMetrics {
        var metrics = TypographyMetrics()
        if let report = chapter.typographicReport(width: columnSize.width) {
            metrics.fallbackParagraphs = report.fallbacks
            metrics.typographicParagraphs = report.paragraphs
        }
        let string = chapter.attributed.string as NSString
        let frame = chapter.frameString(width: columnSize.width).string as NSString
        var ladder = 0
        var previous: (paragraph: Int, gaps: [(CGFloat, CGFloat, Int)], mean: Double?)?
        for page in pages {
            let layout = PageLayout(page: page, chapter: chapter, columnSize: columnSize)
            for (index, line) in layout.lines.enumerated() {
                let range = CTLineGetStringRange(line)
                guard range.length > 0 else { continue }
                let end = Int(range.location + range.length)
                let lastUnit = string.character(at: end - 1)
                let paragraph = Self.paragraphStart(string, before: Int(range.location))
                metrics.lines += 1
                let endsParagraph = lastUnit == 0x0A || end >= string.length
                let justified = !endsParagraph && Self.isJustified(chapter, at: Int(range.location))
                    && lastUnit != 0x2028

                if lastUnit == 0x00AD {
                    metrics.hyphenatedLines += 1
                    ladder += 1
                    if ladder == 2 { metrics.hyphenLadders += 1 }
                    metrics.longestLadder = max(metrics.longestLadder, ladder)
                } else {
                    ladder = 0
                }
                // Разрыв, которого Кнут — Пласс не выбирал: строка абзаца с выбранными
                // разрывами кончилась там, где в строке кадра нет U+2028.
                if chapter.typographic, justified, frame.character(at: end - 1) != 0x2028,
                   Self.hasPlannedBreaks(frame, original: string, paragraph: paragraph) {
                    metrics.mismatches += 1
                }

                guard justified else {
                    previous = nil
                    continue
                }
                metrics.justifiedLines += 1
                let gaps = Self.spaceGaps(line, origin: layout.origins[index], string: string, end: end)
                var lineMean: Double?
                if !gaps.isEmpty {
                    let ratios = gaps.map { Double($0.width / $0.natural) }
                    for ratio in ratios {
                        metrics.spaces += 1
                        metrics.spaceSum += ratio
                        metrics.spaceSquares += ratio * ratio
                        metrics.spaceMax = max(metrics.spaceMax, ratio)
                    }
                    let mean = ratios.reduce(0, +) / Double(ratios.count)
                    lineMean = mean
                    if mean > 1.5 { metrics.looseLines += 1 }
                    if mean < 0.8 { metrics.tightLines += 1 }
                }
                // Реки: пробел продолжает цепочку, если перекрывает пробел строки выше.
                var current: [(CGFloat, CGFloat, Int)] = []
                for gap in gaps {
                    var chain = 1
                    if let previous, previous.paragraph == paragraph {
                        for above in previous.gaps where max(above.0, gap.x) < min(above.1, gap.x + gap.width) {
                            chain = max(chain, above.2 + 1)
                        }
                    }
                    if chain == 3 { metrics.rivers += 1 }
                    current.append((gap.x, gap.x + gap.width, chain))
                }
                if let previous, previous.paragraph == paragraph, let above = previous.mean, let mean = lineMean {
                    metrics.neighbourSum += abs(mean - above)
                    metrics.neighbourPairs += 1
                }
                previous = (paragraph, current, lineMean)
            }
            previous = nil
        }
        return metrics
    }

    private static func paragraphStart(_ string: NSString, before location: Int) -> Int {
        let found = string.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: location))
        return found.location == NSNotFound ? 0 : found.location + 1
    }

    private static func isJustified(_ chapter: TypesetChapter, at index: Int) -> Bool {
        let key = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)
        guard let value = chapter.attributed.attribute(key, at: index, effectiveRange: nil),
              CFGetTypeID(value as CFTypeRef) == CTParagraphStyleGetTypeID() else { return false }
        var alignment = CTTextAlignment.natural
        CTParagraphStyleGetValueForSpecifier(value as! CTParagraphStyle, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        return alignment == .justified
    }

    /// Есть ли в абзаце разрывы, выбранные типографской вёрсткой.
    private static func hasPlannedBreaks(_ frame: NSString, original: NSString, paragraph: Int) -> Bool {
        var index = paragraph
        while index < frame.length, original.character(at: index) != 0x0A {
            if frame.character(at: index) == 0x2028, original.character(at: index) != 0x2028 { return true }
            index += 1
        }
        return false
    }

    /// Пробелы строки (кроме концевых): где стоят и во сколько обычных пробелов шириной.
    private static func spaceGaps(
        _ line: CTLine, origin: CGPoint, string: NSString, end: Int
    ) -> [(x: CGFloat, width: CGFloat, natural: CGFloat)] {
        var glyphs: [(index: Int, x: CGFloat, font: CTFont?, glyph: CGGlyph)] = []
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            var ids = [CGGlyph](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &ids)
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let font = attributes[kCTFontAttributeName as String].map { $0 as! CTFont }
            // Позиции прогона со шрифтом с матрицей — в пространстве его текстовой матрицы.
            let matrix = CTRunGetTextMatrix(run)
            for glyph in 0..<count { glyphs.append((indices[glyph], positions[glyph].applying(matrix).x, font, ids[glyph])) }
        }
        glyphs.sort { $0.x < $1.x }
        var lastVisible = end - 1
        while lastVisible > 0, [0x20, 0x0A, 0x2028, 0x00AD, 0xA0].contains(string.character(at: lastVisible)) { lastVisible -= 1 }
        var gaps: [(x: CGFloat, width: CGFloat, natural: CGFloat)] = []
        for (position, glyph) in glyphs.enumerated() where position + 1 < glyphs.count {
            guard glyph.index < lastVisible, string.character(at: glyph.index) == 0x20, let font = glyph.font else { continue }
            var id = glyph.glyph
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(font, .horizontal, &id, &advance, 1)
            guard advance.width > 0.5 else { continue }
            let width = glyphs[position + 1].x - glyph.x
            gaps.append((origin.x + glyph.x, width, advance.width))
        }
        return gaps
    }
}

extension TypographyMetrics {
    /// Строка отчёта для `mbook-dump --typography`.
    public func summary() -> [(String, String)] {
        func per(_ value: Int) -> String {
            lines > 0 ? String(format: "%d (%.1f на 1000 строк)", value, Double(value) * 1000 / Double(lines)) : "\(value)"
        }
        return [
            ("строк", "\(lines), выключенных \(justifiedLines)"),
            ("переносов", per(hyphenatedLines)),
            ("лесенок из 2+ переносов", "\(hyphenLadders), длиннейшая \(longestLadder)"),
            ("пробел, средний", String(format: "%.3f обычного", spaceMean)),
            ("пробел, разброс (σ)", String(format: "%.3f", spaceDeviation)),
            ("пробел, наибольший", String(format: "%.2f обычного", spaceMax)),
            ("разреженных строк (> 1,5)", per(looseLines)),
            ("тесных строк (< 0,8)", per(tightLines)),
            ("соседние строки, разница", String(format: "%.3f обычного пробела", neighbourMean)),
            ("рек (3+ строки)", per(rivers)),
            ("абзацев по Кнуту — Плассу", typographicParagraphs > 0
                ? "\(typographicParagraphs), оставлено CoreText \(fallbackParagraphs)" : "—"),
            ("разрывов не по плану", "\(mismatches)"),
        ]
    }
}
