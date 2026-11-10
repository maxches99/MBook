import Foundation
import MBookDomain
import MBookFormats

/// Печатная страница места в книге (ADR-118) — для «Скопировать с источником». У EPUB —
/// по `page-list` издателя (якорь начала каждой страницы бумажного издания), у PDF «вашей
/// вёрсткой» — по невидимым якорям `pdf-page-N` и печатным номерам скана (ADR-113).
public enum PageLabels {
    /// Метка страницы, на которой стоит позиция `offset` главы `spine`: последняя метка до неё
    /// в этой главе, а если в главе до позиции меток нет — последняя метка предыдущих глав
    /// (страница началась раньше). `anchors` — якоря текущей главы → смещения в её строке.
    public static func label(spine: Int, offset: Int, markers: [PageMarker], anchors: [String: Int]) -> String? {
        var best: (offset: Int, label: String)?
        for marker in markers where marker.spine == spine {
            let position = marker.anchor.map { anchors[$0] } ?? 0
            guard let position, position <= offset else { continue }
            if best == nil || position >= best!.offset { best = (position, marker.label) }
        }
        if let best { return best.label }
        return markers.last { $0.spine < spine }?.label
    }

    /// Страница файла PDF → печатная метка: печатные номера скана (ADR-113), иначе диапазон
    /// страниц статьи из сведений («123–145» при 23 страницах файла — первая страница
    /// файла 123), иначе ничего: номер страницы файла — не то, на что ссылаются.
    public static func pdfLabel(page: Int, pageCount: Int, printed: PrintedPageMap?, articlePages: String?) -> String? {
        if let printed, let label = printed.label(forPage: page) { return label.description }
        guard let articlePages else { return nil }
        let parts = articlePages.components(separatedBy: CharacterSet(charactersIn: "-–—")).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let first = Int(parts[0]), let last = Int(parts[1]), last >= first,
              last - first + 1 == pageCount || last - first + 2 == pageCount else { return nil }
        // Лишняя страница файла — обложка-титул издательства перед статьёй.
        let shift = last - first + 2 == pageCount ? 1 : 0
        let value = first + page - shift
        return value >= first && value <= last ? String(value) : nil
    }
}

/// Начало печатной страницы: глава, якорь (nil — начало главы) и метка как в книге.
public struct PageMarker: Codable, Hashable, Sendable {
    public var spine: Int
    public var anchor: String?
    public var label: String

    public init(spine: Int, anchor: String?, label: String) {
        self.spine = spine
        self.anchor = anchor
        self.label = label
    }
}
