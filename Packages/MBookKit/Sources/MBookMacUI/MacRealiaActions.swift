#if os(macOS)
import AppKit
import MBookReader

// MARK: - «Объяснить реалию» (ADR-120)

/// Пункт панели и контекстного меню выделения на Mac: слово словаря — карточка,
/// иначе объяснение модели; и то и другое — лист окна книги (`RealiaHost`).
@MainActor
enum MacRealiaActions {
    static func actions(
        model: ReaderViewModel, range: NSRange, in view: MacPageView, close: @escaping () -> Void
    ) -> [MacQuoteBar.Action] {
        guard model.offersRealiaExplanation(for: range) else { return [] }
        return [
            .init(title: String(localized: "Объяснить реалию"), symbol: "text.book.closed") {
                close()
                view.clearSelection()
                model.explainRealia(range: range)
            },
        ]
    }
}
#endif
