import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// «Скопировать с источником» (ADR-118): цитата и библиографическая ссылка на книгу со
/// страницей бумажного издания, если книга её знает.
extension ReaderViewModel {
    /// Источник для ссылки — по записи книги (её научным сведениям, если они есть).
    public var citationSource: CitationSource { CitationSource(record: record) }

    /// Печатная страница места в текущей главе: page-list EPUB или страница PDF «вашей вёрсткой».
    public func printedPage(for range: NSRange) async -> String? {
        guard let typeset = chapter?.typeset else { return nil }
        return await references.pageLabel(spine: typeset.spineIndex, offset: range.location, anchors: typeset.anchors)
    }

    /// Цитата с источником в выбранном формате (по умолчанию — из настроек).
    public func citationText(_ text: String, range: NSRange?, style: CitationStyle? = nil) async -> String {
        let page: String? = if let range { await printedPage(for: range) } else { nil }
        return CitationFormatter.quote(text, source: citationSource, style: style ?? ScholarlySettings.load().style, page: page)
    }

    /// Диапазон цитаты в текущей главе — для страницы при копировании из меню цитаты.
    public func chapterRange(of highlight: Highlight) -> NSRange? {
        chapterHighlights.first { $0.highlight.id == highlight.id }?.range
    }
}
