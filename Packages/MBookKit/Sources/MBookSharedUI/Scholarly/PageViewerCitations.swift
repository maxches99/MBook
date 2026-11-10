import MBookLibrary
import PDFKit
import SwiftUI

/// Формат ссылки: сначала тот, что выбран в настройках, за ним остальные.
public enum CitationStyles {
    public static var ordered: [CitationStyle] {
        let preferred = ScholarlySettings.load().style
        return [preferred] + CitationStyle.allCases.filter { $0 != preferred }
    }
}

/// Пункты «Источник» в меню просмотрщика страниц (PDF и DjVu, ADR-118): цитата с источником,
/// ссылка на страницу, список литературы. Страница — печатная, если она известна.
struct PageCitationMenu: View {
    let record: BookRecord
    let store: LibraryStore
    let page: Int
    let pageCount: Int
    /// Выделенный текст и его страница — у PDF; у DjVu выделения нет.
    var selection: (() -> (text: String, page: Int)?)?
    let onBibliography: () -> Void

    var body: some View {
        Section("Источник") {
            if let selection {
                Menu("Цитировать выделенное", systemImage: "quote.opening") {
                    ForEach(CitationStyles.ordered) { style in
                        Button(style.title) {
                            guard let picked = selection() else { return }
                            Task {
                                Clipboard.copy(await PageCitation.quote(picked.text, record: record, store: store, page: picked.page,
                                                                        pageCount: pageCount, style: style))
                            }
                        }
                    }
                }
            }
            Button("Скопировать ссылку на страницу", systemImage: "link") {
                Task { Clipboard.copy(await PageCitation.reference(record: record, store: store, page: page, pageCount: pageCount)) }
            }
            Button("Список литературы…", systemImage: "text.book.closed", action: onBibliography)
        }
    }
}

extension PDFReaderModel {
    /// Выделенное в PDFKit и страница, где оно начинается.
    func selectedQuote() -> (text: String, page: Int)? {
        guard let selection = view?.currentSelection,
              let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let page = selection.pages.first.flatMap { document?.index(for: $0) } ?? pageIndex
        return (text, page)
    }

    func bibliographyModel() -> PageBibliographyModel {
        PageBibliographyModel(record: record, store: store, pageCount: pageCount) { [weak self] in self?.pageContent($0)?.text }
    }
}

extension DjVuReaderModel {
    func bibliographyModel() -> PageBibliographyModel {
        PageBibliographyModel(record: record, store: store, pageCount: pageCount) { [weak self] in self?.pageText($0) }
    }
}
