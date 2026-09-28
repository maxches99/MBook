import CoreGraphics
import Foundation
import MBookLibrary
import MBookTypeset

/// Рукописная заметка, поставленная на экран: в какой колонке и где (ADR-054).
public struct PlacedInk: Sendable {
    public let note: InkNote
    public let column: Int
    public let frame: InkFrame
}

/// Расставляет заметки главы по колонкам экрана — общее для iPhone, iPad и Mac.
public enum InkPlacer {
    /// Заметки, чей якорь на этих страницах. Остальные — на других страницах главы.
    public static func place(_ notes: [InkNote], on layouts: [PageLayout], chapter: TypesetChapter) -> [PlacedInk] {
        guard !notes.isEmpty, !layouts.isEmpty else { return [] }
        let indices = chapter.indices(forPlainOffsets: notes.flatMap { [$0.startOffset, $0.endOffset] })
        var placed: [PlacedInk] = []
        for (number, note) in notes.enumerated() {
            let start = indices[number * 2]
            let range = NSRange(location: start, length: max(indices[number * 2 + 1] - start, 1))
            for (column, layout) in layouts.enumerated() {
                guard let frame = layout.inkFrame(for: note.placement, anchor: range) else { continue }
                placed.append(PlacedInk(note: note, column: column, frame: frame))
                break
            }
        }
        return placed
    }

    /// Рамка на экране не уходит за край: заметка на полях, сделанная при широких
    /// полях, после их сужения прижимается к краю, а не пропадает.
    public static func clamp(_ rect: CGRect, within width: CGFloat, margin: CGFloat = 2) -> CGRect {
        guard rect.width < width - margin * 2 else { return rect }
        var result = rect
        result.origin.x = min(max(rect.minX, margin), width - margin - rect.width)
        return result
    }
}
