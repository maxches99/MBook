import Foundation
import MBookTypeset

// MARK: - Быстрое чтение по слову (ADR-079): абзацы из сверстанной главы

/// Абзацы для нарезки — из той же строки вёрстки, что на странице. Поэтому смещения
/// кадров — ровно смещения читателя (`plainOffset`, ARCHITECTURE §5): место, где
/// вышли из режима, встаёт в книгу без пересчёта. Мягкие переносы из текста
/// выкидываются (ADR-007), но их места запоминаются — по ним дробится длинное слово.
/// Вставленный перевод (ADR-050) пропускается молча: его нет и в тексте читателя.
public enum RapidSource {
    public static func paragraphs(of chapter: TypesetChapter) -> [RapidParagraph] {
        let attributed = chapter.attributed
        let string = attributed.string as NSString
        let length = string.length
        var result: [RapidParagraph] = []
        var start = 0
        while start < length {
            var end = start
            while end < length, string.character(at: end) != 0x0A { end += 1 }
            if let paragraph = paragraph(in: NSRange(location: start, length: end - start), of: chapter) {
                // Строки таблицы — одной плашкой на всю таблицу.
                // Между строками — только перевод строки.
                if case .skipped(.table) = paragraph.role, let last = result.last, case .skipped(.table) = last.role,
                   paragraph.start - (last.start + last.plainLength) <= 1 {
                    result[result.count - 1].plainLength = paragraph.start + paragraph.plainLength - last.start
                } else {
                    result.append(paragraph)
                }
            }
            start = end + 1
        }
        return result
    }

    static func paragraph(in range: NSRange, of chapter: TypesetChapter) -> RapidParagraph? {
        guard range.length > 0 else { return nil }
        let attributed = chapter.attributed
        let string = attributed.string as NSString
        // Абзац перевода целиком (режим «после абзаца») — не текст читателя.
        if chapter.isTranslation(range) { return nil }
        let start = chapter.plainOffset(for: range.location)
        let plainLength = chapter.plainOffset(for: NSMaxRange(range)) - start
        guard plainLength > 0 else { return nil }

        if chapter.images[range.location] != nil {
            return RapidParagraph(role: .skipped(.image), text: "", start: start, plainLength: plainLength)
        }
        if let formula = chapter.formulaRange(containing: range.location), NSMaxRange(formula) >= NSMaxRange(range) {
            return RapidParagraph(role: .skipped(.formula), text: "", start: start, plainLength: plainLength)
        }
        let role = attributed.attribute(blockRoleAttributeName, at: range.location, effectiveRange: nil) as? String
        if role == BlockRole.table.rawValue {
            return RapidParagraph(role: .skipped(.table), text: "", start: start, plainLength: plainLength)
        }

        var units: [UInt16] = []
        var breaks: [Int] = []
        var cuts: [RapidParagraph.Cut] = []
        var footnotes: [Int: Int] = [:]
        attributed.enumerateAttribute(footnoteAttributeName, in: range) { value, run, _ in
            if value != nil { footnotes[run.location] = NSMaxRange(run) }
        }
        var images: Set<Int> = []
        attributed.enumerateAttribute(imageAttributeName, in: range) { value, run, _ in
            if value != nil { images.formUnion(run.location..<NSMaxRange(run)) }
        }
        var index = range.location
        let end = NSMaxRange(range)
        while index < end {
            if let translation = chapter.translationRange(containing: index) {
                index = NSMaxRange(translation)
                continue
            }
            if let formula = chapter.formulaRange(containing: index) {
                let stop = min(NSMaxRange(formula), end)
                cuts.append(.init(at: units.count, kind: .formula,
                                  plainLength: chapter.plainOffset(for: stop) - chapter.plainOffset(for: index)))
                index = stop
                continue
            }
            if let stop = footnotes[index] {
                cuts.append(.init(at: units.count, kind: .footnote,
                                  plainLength: chapter.plainOffset(for: stop) - chapter.plainOffset(for: index)))
                index = stop
                continue
            }
            if images.contains(index) {
                cuts.append(.init(at: units.count, kind: .image, plainLength: 1))
                index += 1
                continue
            }
            let unit = string.character(at: index)
            if unit == 0x00AD {
                breaks.append(units.count)
            } else {
                units.append(unit)
            }
            index += 1
        }
        let text = String(decoding: units, as: UTF16.self)
        guard !text.allSatisfy(\.isWhitespace) || !cuts.isEmpty else { return nil }
        return RapidParagraph(
            role: role == BlockRole.heading.rawValue ? .heading : .text,
            text: text, softBreaks: breaks, start: start, plainLength: plainLength, cuts: cuts
        )
    }
}
