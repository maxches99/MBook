#if canImport(UIKit)
import MBookLibrary
import MBookReader
import MBookSharedUI
import SwiftUI
import UIKit

// MARK: - Научный режим (ADR-118): ссылки на список литературы и цитата с источником

extension ReaderPageController {
    /// Ссылка «[12]» или «(Иванов, 2019)» под пальцем, у которой нашлись записи списка.
    func referenceHit(at point: CGPoint) -> ReferenceController.Hit? {
        guard let typeset = model.chapter?.typeset, let index = page.stringIndex(at: point),
              let hit = model.references.hit(atTypesetIndex: index, in: typeset),
              page.rects(for: hit.range).contains(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }) else { return nil }
        return hit
    }

    /// Записи списка литературы поповером у ссылки; «Открыть» — «Книга по ссылке».
    func showReferences(_ hit: ReferenceController.Hit) {
        guard presentedViewController == nil else { return }
        let settings = model.settings
        let rect = page.rects(for: hit.range).first ?? CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        let popoverView = ReferencePopoverView(entries: hit.entries, locator: hit.marker.locator) { [weak self] target in
            self?.dismiss(animated: true) { self?.openReference(target) }
        }
        let host = UIHostingController(rootView: popoverView)
        host.view.backgroundColor = UIColor(cgColor: settings.theme.background)
        host.overrideUserInterfaceStyle = settings.theme.isDarkContent ? .dark : .light
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: min(view.bounds.width - 32, 400), height: min(CGFloat(140 + hit.entries.count * 110), 420))
        if let popover = host.popoverPresentationController {
            popover.sourceView = page
            popover.sourceRect = rect.insetBy(dx: -4, dy: -2)
            popover.permittedArrowDirections = [.up, .down]
            popover.backgroundColor = UIColor(cgColor: settings.theme.background)
            popover.delegate = self
        }
        present(host, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    /// Работа из списка литературы — по DOI, arXiv или адресу, сразу скачиванием.
    private func openReference(_ target: String) {
        guard presentedViewController == nil else { return }
        let host = UIHostingController(rootView: LinkImportView(store: model.store, text: target, autoStart: true))
        host.modalPresentationStyle = .formSheet
        present(host, animated: true)
    }

    /// «С источником»: цитата и ссылка на книгу; первым — формат из настроек.
    func citationMenu(text: String?, range: NSRange?, onPick: @escaping () -> Void) -> UIMenu {
        let actions = CitationStyles.ordered.map { style in
            UIAction(title: style.title) { [weak self] _ in
                guard let self, let text else { return }
                onPick()
                Task {
                    let quote = await self.model.citationText(text, range: range, style: style)
                    UIPasteboard.general.string = quote
                }
            }
        }
        return UIMenu(title: String(localized: "С источником"), image: UIImage(systemName: "quote.opening"), children: actions)
    }
}
#endif
