import Foundation
import MBookTypeset

/// Предложение для чтения вслух: что произнести и где оно в строке вёрстки главы —
/// по этому диапазону подсвечивается текст и листаются страницы.
public struct SpokenSentence: Sendable, Equatable {
    public let range: NSRange
    public let text: String

    public init(range: NSRange, text: String) {
        self.range = range
        self.text = text
    }
}

public enum SentenceSplitter {
    /// Предложения главы, начиная с позиции `location` (обычно начало страницы).
    /// Если позиция посреди предложения, читаем с неё: страница начинается там,
    /// где начинается, а не на предложение раньше.
    public static func sentences(in chapter: TypesetChapter, from location: Int = 0) -> [SpokenSentence] {
        let string = chapter.attributed.string as NSString
        // Вставленный перевод (ADR-050) вслух не читаем: только оригинал.
        let original: (NSRange) -> [NSRange] = chapter.translationRanges.isEmpty
            ? { [$0] }
            : { chapter.isTranslation($0) ? [] : chapter.originalPieces(of: $0) }
        return pieces(in: string, from: location, original: original)
            .map { SpokenSentence(range: $0.range, text: $0.text) }
    }

    /// Предложения строки — диапазоны в ней. Та же разбивка, что у чтения вслух:
    /// по ней же сопоставляется текст с аудиокнигой (ADR-049), поэтому подсветка
    /// «читать и слушать» стоит на тех же кусках, что и у синтеза.
    public static func ranges(in string: String, from location: Int = 0) -> [NSRange] {
        pieces(in: string as NSString, from: location).map(\.range)
    }

    private static func pieces(
        in string: NSString, from location: Int,
        original: @escaping (NSRange) -> [NSRange] = { [$0] }
    ) -> [(range: NSRange, text: String)] {
        let start = min(max(location, 0), string.length)
        guard start < string.length else { return [] }
        var result: [(range: NSRange, text: String)] = []
        string.enumerateSubstrings(
            in: NSRange(location: 0, length: string.length),
            options: [.bySentences, .localized]
        ) { _, sentenceRange, _, _ in
            let end = sentenceRange.location + sentenceRange.length
            guard end > start else { return }
            let from = max(sentenceRange.location, start)
            let range = NSRange(location: from, length: end - from)
            // Длинное «предложение» без точек (стихи, списки) режем по строкам:
            // иначе подсветка стоит на полстраницы, а страница не листается вовремя.
            for piece in original(range).flatMap({ splitDialogue($0, in: string) }).flatMap({ split($0, in: string) }) {
                let text = speakable(string.substring(with: piece))
                if !text.isEmpty { result.append((piece, text)) }
            }
        }
        return result
    }

    /// Текст так, как его надо произносить: без мягких переносов, картинок и
    /// ручных переводов строк.
    static func speakable(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{00AD}", with: "")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\u{2060}", with: "")
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Реплика после точки и тире (`…прихвастнуть. – Совсем…`) — новое предложение,
    /// а системная разбивка по-русски считает её продолжением. Со строчной после
    /// тире (`— Правда? — спросила она.`) — слова автора, это то же предложение.
    private static let dialogueBreak = try! NSRegularExpression(pattern: #"[.!?…»][ \u00A0]+(?=[–—-][ \u00A0]\p{Lu})"#)

    private static func splitDialogue(_ range: NSRange, in string: NSString) -> [NSRange] {
        var pieces: [NSRange] = []
        var location = range.location
        for match in dialogueBreak.matches(in: string as String, range: range) {
            let cut = match.range.location + match.range.length
            if cut > location, cut < range.location + range.length {
                pieces.append(NSRange(location: location, length: cut - location))
                location = cut
            }
        }
        pieces.append(NSRange(location: location, length: range.location + range.length - location))
        return pieces
    }

    private static let maxPiece = 400

    private static func split(_ range: NSRange, in string: NSString) -> [NSRange] {
        guard range.length > maxPiece else { return [range] }
        var pieces: [NSRange] = []
        var location = range.location
        let end = range.location + range.length
        while location < end {
            var pieceEnd = min(location + maxPiece, end)
            if pieceEnd < end {
                // Режем по переводу строки, иначе по пробелу — не посреди слова.
                let window = NSRange(location: location, length: pieceEnd - location)
                for separator in ["\u{2028}", "\n", " "] {
                    let found = string.range(of: separator, options: .backwards, range: window)
                    if found.location != NSNotFound, found.location > location {
                        pieceEnd = found.location + found.length
                        break
                    }
                }
            }
            pieces.append(NSRange(location: location, length: pieceEnd - location))
            location = pieceEnd
        }
        return pieces
    }
}
