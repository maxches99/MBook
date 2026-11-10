import Foundation
import MBookDomain
import MBookLibrary
import MBookOCR
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Буфер обмена — один на обе платформы: цитаты с источником, записи списка литературы.
public enum Clipboard {
    public static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// Печатная страница и ссылка на страницу в просмотрщиках PDF и DjVu (ADR-118): номер — по
/// колонтитулам (ADR-113) или по страницам статьи из её сведений; не известен — без страницы.
@MainActor
public enum PageCitation {
    public static func printedPage(record: BookRecord, store: LibraryStore, page: Int, pageCount: Int) async -> String? {
        var map = AutoTOCCenter.shared.toc(for: record.id)?.map
        if map == nil { map = await store.autoTOC(for: record.id)?.map }
        return PageLabels.pdfLabel(page: page, pageCount: pageCount, printed: map, articlePages: record.scholarly?.pages)
    }

    /// «Цитировать выделенное» — выделенный текст со ссылкой на источник и страницу.
    public static func quote(_ text: String, record: BookRecord, store: LibraryStore, page: Int, pageCount: Int,
                             style: CitationStyle? = nil) async -> String {
        let printed = await printedPage(record: record, store: store, page: page, pageCount: pageCount)
        return CitationFormatter.quote(text, source: CitationSource(record: record), style: style ?? ScholarlySettings.load().style,
                                       page: printed)
    }

    /// «Скопировать ссылку на страницу» — библиографическая ссылка с этой страницей.
    public static func reference(record: BookRecord, store: LibraryStore, page: Int, pageCount: Int) async -> String {
        let printed = await printedPage(record: record, store: store, page: page, pageCount: pageCount)
        return CitationFormatter.reference(CitationSource(record: record), style: ScholarlySettings.load().style, page: printed)
    }
}
