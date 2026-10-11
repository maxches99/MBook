import CoreGraphics
import Foundation
import MBookLibrary
import MBookSpeech
import MBookTypeset

/// Читалка и сессия «Читать вместе» (ADR-100): что нарисовать и что отправить.
/// Отметки сессии — в смещениях текста главы, страница — в строке вёрстки; перевод
/// между ними — здесь, одинаково для iOS и Mac.
extension ReaderViewModel {
    /// Отметки сессии на экране `range` главы `typeset` — для отрисовки. Только у текущей
    /// главы: соседняя получит их, когда станет текущей, как и цитаты.
    public func togetherHighlights(in typeset: TypesetChapter, range: NSRange, theme: ReaderTheme) -> [PageHighlight] {
        guard together.isActive, typeset === chapter?.typeset else { return [] }
        let dark = theme.isDarkContent
        let marks = together.marks.filter { $0.spineIndex == typeset.spineIndex }
        guard !marks.isEmpty else { return [] }
        let indices = typeset.indices(forPlainOffsets: marks.flatMap { [$0.start, $0.end] })
        var result: [PageHighlight] = []
        for (number, mark) in marks.enumerated() {
            let start = indices[number * 2]
            let end = max(indices[number * 2 + 1], start + 1)
            let span = NSRange(location: start, length: end - start)
            guard NSIntersectionRange(span, range).length > 0 || NSLocationInRange(start, range) else { continue }
            switch mark.kind {
            case .shared:
                // Заливка светлее своих цитат и подчёркивание цветом участника: видно,
                // чьё это, и не спутать со своим.
                result.append(PageHighlight(range: span, color: ReadTogetherOverlay.color(mark.colorIndex, dark: dark, alpha: 0.18)))
                result.append(PageHighlight(range: span, color: ReadTogetherOverlay.color(mark.colorIndex, dark: dark, alpha: 0.9), style: .underline))
            case .pointer:
                result.append(PageHighlight(range: span, color: ReadTogetherOverlay.color(mark.colorIndex, dark: dark, alpha: 0.22)))
            case .leaderLine:
                result.append(PageHighlight(range: NSRange(location: start, length: 1),
                                            color: ReadTogetherOverlay.color(mark.colorIndex, dark: dark, alpha: 0.1), style: .line))
            }
        }
        return result
    }

    /// Общее выделение под позицией строки вёрстки текущей главы — для тапа и меню.
    public func togetherHighlight(atTypesetIndex index: Int) -> (mark: ReadTogetherOverlay.Mark, range: NSRange)? {
        guard together.isActive, let chapter else { return nil }
        let plain = chapter.typeset.plainOffset(for: index)
        guard let mark = together.marks.first(where: {
            $0.kind == .shared && $0.spineIndex == position.spineIndex && plain >= $0.start && plain < $0.end
        }) else { return nil }
        let bounds = chapter.typeset.indices(forPlainOffsets: [mark.start, mark.end])
        return (mark, NSRange(location: bounds[0], length: max(bounds[1] - bounds[0], 1)))
    }

    /// Общие выделения, задетые выделением `range`, — для «Сохранить себе» в меню.
    public func togetherHighlights(overlapping range: NSRange) -> [ReadTogetherOverlay.Mark] {
        guard together.isActive, let chapter else { return [] }
        let start = chapter.typeset.plainOffset(for: range.location)
        let end = chapter.typeset.plainOffset(for: range.location + range.length)
        return together.marks.filter {
            $0.kind == .shared && $0.spineIndex == position.spineIndex && $0.start < end && start < $0.end
        }
    }

    /// «Показать всем»: выделение — общим выделением сессии.
    @discardableResult
    public func shareSelection(_ range: NSRange) -> Bool {
        guard together.isActive, let chapter, range.length > 0, let actions = together.actions,
              let text = selectedText(range) else { return false }
        let start = chapter.typeset.plainOffset(for: range.location)
        let end = chapter.typeset.plainOffset(for: range.location + range.length)
        guard end > start else { return false }
        actions.share(spineIndex: position.spineIndex, start: start, end: end, text: text)
        return true
    }

    /// «Я здесь» по выделению: подсветить у всех ровно его.
    @discardableResult
    public func pointSelection(_ range: NSRange) -> Bool {
        guard together.isActive, let chapter, range.length > 0, let actions = together.actions else { return false }
        let start = chapter.typeset.plainOffset(for: range.location)
        let end = chapter.typeset.plainOffset(for: range.location + range.length)
        guard end > start else { return false }
        actions.point(spineIndex: position.spineIndex, start: start, end: end)
        return true
    }

    /// «Я здесь» тапом: предложение под пальцем подсвечивается у всех — так читающий
    /// вслух своим голосом ведёт слушателя по тексту.
    @discardableResult
    public func point(atTypesetIndex index: Int) -> Bool {
        guard together.isActive, together.isPointing, let sentence = sentence(atTypesetIndex: index) else { return false }
        return pointSelection(sentence)
    }

    /// Предложение текущей главы, в котором стоит позиция строки вёрстки, — та же
    /// разбивка, что у чтения вслух.
    public func sentence(atTypesetIndex index: Int) -> NSRange? {
        guard let chapter else { return nil }
        let from = visibleRange.map { min($0.location, index) } ?? index
        return SentenceSplitter.sentences(in: chapter.typeset, from: from)
            .first { index >= $0.range.location && index < $0.range.location + max($0.range.length, 1) }?
            .range
    }

    /// Читаемое вслух предложение в смещениях текста главы — для указки ведущего.
    public var speechSpan: (spineIndex: Int, start: Int, end: Int)? {
        guard let speech = speechRange, let chapter, chapter.typeset.spineIndex == speech.spineIndex else { return nil }
        let start = chapter.typeset.plainOffset(for: speech.range.location)
        let end = chapter.typeset.plainOffset(for: speech.range.location + speech.range.length)
        return end > start ? (speech.spineIndex, start, end) : nil
    }

    /// «Сохранить себе»: общее выделение — своей цитатой, последним выбранным цветом.
    @discardableResult
    public func saveTogetherHighlight(_ mark: ReadTogetherOverlay.Mark) -> Highlight? {
        guard mark.kind == .shared, mark.spineIndex == position.spineIndex else { return nil }
        return addHighlight(plainStart: mark.start, end: mark.end, color: lastHighlightColor)
    }
}
