#if canImport(UIKit)
import MBookReader
import UIKit

// MARK: - Комментарий к классике (ADR-120)

extension ReaderPageController {
    /// Тап по слову с точками — карточка реалии. Попадание — по прямоугольнику слова,
    /// чуть шире снизу: точки стоят под строкой.
    func realiaTap(at point: CGPoint) -> Bool {
        guard model.realia.isActive, let chapter = model.chapter, let index = page.stringIndex(at: point),
              let match = model.realia.mark(atTypesetIndex: index, in: chapter.typeset),
              let range = chapter.typeset.typesetRange(plainOffset: match.plainOffset, plainLength: match.plainLength),
              page.rects(for: range).contains(where: { $0.insetBy(dx: -2, dy: -4).contains(point) })
        else { return false }
        model.realia.open(match)
        return true
    }

    /// «Объяснить реалию» в меню выделения — у книг по-русски.
    func realiaActions() -> [UIMenuElement] {
        guard let selection, model.offersRealiaExplanation(for: selection) else { return [] }
        return [
            UIAction(title: String(localized: "Объяснить реалию"), image: UIImage(systemName: "text.book.closed")) { [weak self] _ in
                guard let self else { return }
                self.clearSelection()
                self.model.explainRealia(range: selection)
            },
        ]
    }
}
#endif
