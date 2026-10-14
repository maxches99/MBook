#if os(macOS)
import AppKit
import MBookReader
import MBookSharedUI
import SwiftUI

// MARK: - Разбор предложения и «Упростить абзац» (ADR-107)

/// Пункты панели и контекстного меню выделения на Mac: поповер у выделения, как у словаря.
@MainActor
enum MacGlossActions {
    static func actions(
        model: ReaderViewModel, range: NSRange, rect: CGRect, in view: MacPageView, close: @escaping () -> Void
    ) -> [MacQuoteBar.Action] {
        guard model.offersLanguageHelp else { return [] }
        var actions: [MacQuoteBar.Action] = [
            .init(title: String(localized: "Разбор"), symbol: "text.magnifyingglass") {
                close()
                guard let session = model.sentenceAnalysis(for: range) else { return }
                show(SentenceAnalysisView(session: session), size: NSSize(width: 440, height: 560), rect: rect, in: view)
            },
        ]
        if model.offersSimplify {
            actions.append(.init(title: String(localized: "Упростить абзац"), symbol: "text.badge.checkmark") {
                close()
                guard let session = model.paragraphSimplification(for: range) else { return }
                show(SimplifiedParagraphView(session: session), size: NSSize(width: 460, height: 480), rect: rect, in: view)
            })
        }
        return actions
    }

    private static func show<Content: View>(_ content: Content, size: NSSize, rect: CGRect, in view: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: content.frame(width: size.width, height: size.height))
        popover.contentSize = size
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }
}
#endif
