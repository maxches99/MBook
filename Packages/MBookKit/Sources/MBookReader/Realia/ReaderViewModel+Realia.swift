import Foundation
import MBookTypeset

// MARK: - «Объяснить реалию» (ADR-120)

extension ReaderViewModel {
    /// Пункт «Объяснить реалию» в меню выделения: книга по-русски, выделено одно-два слова.
    public func offersRealiaExplanation(for range: NSRange) -> Bool {
        guard realia.isAvailable, let chapter, range.length > 0, range.location + range.length <= chapter.typeset.length
        else { return false }
        let text = chapter.typeset.plainText(in: range).trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.count <= 60 && text.split(whereSeparator: \.isWhitespace).count <= 4
    }

    /// Выделенное слово (`range` — в строке вёрстки) — словарю или модели, с предложением вокруг.
    public func explainRealia(range: NSRange) {
        guard let chapter, range.length > 0, range.location + range.length <= chapter.typeset.length else { return }
        let typeset = chapter.typeset
        let word = typeset.plainText(in: range)
        let string = typeset.attributed.string as NSString
        let paragraph = string.paragraphRange(for: NSRange(location: range.location, length: 0))
        let text = typeset.plainText(in: paragraph)
        let local = typeset.plainOffset(for: range.location) - typeset.plainOffset(for: paragraph.location)
        realia.explain(word: word, context: Self.sentence(in: text, around: local))
    }

    /// Предложение вокруг смещения — контекст для модели, без соседних абзацев.
    static func sentence(in text: String, around offset: Int) -> String {
        let string = text as NSString
        guard string.length > 0 else { return "" }
        var result = text
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .bySentences) { sentence, range, _, stop in
            if NSLocationInRange(min(max(offset, 0), string.length - 1), range), let sentence {
                result = sentence
                stop.pointee = true
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
