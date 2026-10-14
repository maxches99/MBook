#if canImport(UIKit)
import MBookReader
import MBookSharedUI
import SwiftUI
import UIKit

// MARK: - Разбор предложения и «Упростить абзац» (ADR-107)

extension ReaderPageController {
    /// Пункты меню выделения для чтения в оригинале: разобрать предложение и упростить абзац.
    func glossActions() -> [UIMenuElement] {
        guard let selection, model.offersLanguageHelp else { return [] }
        var actions: [UIMenuElement] = [
            UIAction(title: String(localized: "Разбор"), image: UIImage(systemName: "text.magnifyingglass")) { [weak self] _ in
                guard let self, let session = self.model.sentenceAnalysis(for: selection) else { return }
                self.presentGlossSheet(SentenceAnalysisView(session: session), title: String(localized: "Разбор предложения"))
            },
        ]
        if model.offersSimplify {
            actions.append(UIAction(title: String(localized: "Упростить абзац"), image: UIImage(systemName: "text.badge.checkmark")) { [weak self] _ in
                guard let self, let session = self.model.paragraphSimplification(for: selection) else { return }
                self.presentGlossSheet(SimplifiedParagraphView(session: session), title: String(localized: "Абзац проще"))
            })
        }
        return actions
    }

    /// Лист у выделения: поповер на iPad, лист с половины экрана на iPhone.
    private func presentGlossSheet<Content: View>(_ content: Content, title: String) {
        guard presentedViewController == nil else { return }
        let rect = selection.flatMap { page.rects(for: $0).first } ?? CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        clearSelection()
        let host = UIHostingController(rootView: NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "Готово")) { [weak self] in self?.dismiss(animated: true) }
                    }
                }
        })
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: 440, height: 560)
        if let popover = host.popoverPresentationController {
            popover.sourceView = page
            popover.sourceRect = rect
            popover.permittedArrowDirections = [.up, .down]
            let sheet = popover.adaptiveSheetPresentationController
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }
}
#endif
