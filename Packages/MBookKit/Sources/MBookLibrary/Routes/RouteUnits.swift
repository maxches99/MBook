import Foundation
import MBookDomain

/// Единица, из которых собираются маршруты: пункт оглавления от своего начала
/// (файл и якорь) до начала следующего пункта. Так текст книги режется на главы без
/// пропусков и наложений, даже если в одном XHTML несколько глав, а одна глава — в
/// двух файлах (ADR-108).
public struct RouteUnit: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let level: Int
    /// Названия родителей в оглавлении, от корня: «Del lado de allá», «Красная книга».
    public let path: [String]
    public let spans: [RouteSpan]

    public init(id: String, title: String, level: Int = 0, path: [String] = [], spans: [RouteSpan]) {
        self.id = id
        self.title = title
        self.level = level
        self.path = path
        self.spans = spans.filter { $0.length > 0 }
    }

    public var length: Int { spans.reduce(0) { $0 + $1.length } }

    public var item: RouteItem { RouteItem(id: id, title: title, spans: spans) }

    /// Начало единицы — глава и знак.
    public var startSpine: Int { spans.first?.spine ?? 0 }
    public var startOffset: Int { spans.first?.start ?? 0 }
}

public enum RouteUnits {
    /// `lengths` — длина текста каждой главы (файла), `anchors` — якоря глав в знаках.
    /// Без оглавления — по главе на файл с текстом.
    public static func make(toc: [TOCEntry], lengths: [Int], anchors: [Int: [String: Int]]) -> [RouteUnit] {
        struct Start {
            let spine: Int
            let offset: Int
            let order: Int
            let entry: TOCEntry
            let path: [String]
        }
        var starts: [Start] = []
        func walk(_ entries: [TOCEntry], path: [String]) {
            for entry in entries {
                if lengths.indices.contains(entry.spineIndex) {
                    let offset = entry.anchor.flatMap { anchors[entry.spineIndex]?[$0] } ?? 0
                    starts.append(Start(spine: entry.spineIndex, offset: min(max(offset, 0), lengths[entry.spineIndex]),
                                        order: starts.count, entry: entry, path: path))
                }
                walk(entry.children, path: path + [entry.title.trimmed])
            }
        }
        walk(toc, path: [])
        guard !starts.isEmpty else {
            return lengths.enumerated().compactMap { spine, length in
                guard length > 0 else { return nil }
                return RouteUnit(id: "s\(spine)", title: String(localized: "Часть \(spine + 1)"),
                                 spans: [RouteSpan(spine: spine, start: 0, end: length)])
            }
        }
        starts.sort { ($0.spine, $0.offset, $0.order) < ($1.spine, $1.offset, $1.order) }
        var units: [RouteUnit] = []
        for (index, start) in starts.enumerated() {
            let endSpine: Int, endOffset: Int
            if index + 1 < starts.count {
                endSpine = starts[index + 1].spine
                endOffset = starts[index + 1].offset
            } else {
                endSpine = lengths.count - 1
                endOffset = lengths.last ?? 0
            }
            var spans: [RouteSpan] = []
            if endSpine == start.spine {
                spans.append(RouteSpan(spine: start.spine, start: start.offset, end: endOffset))
            } else {
                spans.append(RouteSpan(spine: start.spine, start: start.offset, end: lengths[start.spine]))
                if start.spine + 1 <= endSpine - 1 {
                    for spine in (start.spine + 1)...(endSpine - 1) {
                        spans.append(RouteSpan(spine: spine, start: 0, end: lengths[spine]))
                    }
                }
                spans.append(RouteSpan(spine: endSpine, start: 0, end: endOffset))
            }
            let unit = RouteUnit(id: "u\(start.spine).\(start.offset)", title: start.entry.title.trimmed,
                                 level: start.entry.level, path: start.path, spans: spans)
            // Пункт без своего текста (часть, у которой первая глава начинается там же) — не единица.
            if unit.length > 0 { units.append(unit) }
        }
        return units
    }
}
