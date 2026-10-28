import CoreGraphics
import Foundation

/// Сборка оглавления по тексту страниц (ADR-113). Сначала — страница «Содержание»: её пункты
/// и печатные номера; номера переводятся в страницы файла по колонтитулам, и каждый пункт
/// проверяется заголовком рядом с тем местом, куда указывает номер. Найденный заголовок
/// уточняет и сам пункт, и отображение номеров (это сильное наблюдение). Содержания нет —
/// оглавление из заголовков на страницах. Чистая функция: страницы — те, у которых есть
/// текст (свой слой или распознанный); остальных просто нет в списке.
public enum AutoTOCBuilder {
    /// Насколько далеко от посчитанной по номеру страницы искать заголовок.
    static let window = 3
    /// Доля слов названия, которых достаточно, чтобы признать заголовок своим.
    static let matchThreshold = 0.6

    public static func build(pages: [ReflowPage], pageCount: Int, pageLabels: [Int: PrintedLabel] = [:],
                             now: Date = Date()) -> AutoTOC {
        let sorted = pages.sorted { $0.index < $1.index }
        var observations = pageLabels.map { PrintedPageMap.Observation(page: $0.key, label: $0.value) }
        for page in sorted {
            if let label = FolioDetector.label(on: page, pageCount: pageCount) {
                observations.append(.init(page: page.index, label: label))
            }
        }
        let contents = ContentsPageParser.find(pages: sorted, pageCount: pageCount)
        let excluded = Set(contents?.pages ?? [])
        let headings = HeadingDetector.candidates(pages: sorted, excluding: excluded)

        if let contents, contents.entries.count >= 3 {
            return fromContents(contents, pages: sorted, headings: headings, observations: observations, pageCount: pageCount, now: now)
        }
        let map = PrintedPageMap(observations: observations, pageCount: pageCount)
        let entries = headings.map {
            AutoTOC.Entry(title: $0.title, level: $0.level, page: $0.page, printed: map.label(forPage: $0.page), verified: true)
        }
        return AutoTOC(source: entries.count >= 2 ? .headings : .none, entries: entries.count >= 2 ? entries : [], map: map,
                       textPages: sorted.count, pageCount: pageCount, builtAt: now)
    }

    /// Слова верха каждой страницы (первые строки и найденные заголовки) — по ним пункт
    /// содержания узнаёт свою страницу.
    static func topWords(_ pages: [ReflowPage], headings: [HeadingCandidate], excluding: Set<Int>) -> [Int: [String]] {
        let running = ReflowAssembler.runningLines(pages)
        var result: [Int: [String]] = [:]
        for page in pages where !excluding.contains(page.index) {
            let lines = page.lines.enumerated().filter { !running.contains(.init(page: page.index, line: $0.offset)) }.map(\.element)
            let rows = TOCText.rows(lines, width: page.size.width).filter { !FolioDetector.isFolio($0, on: page) }
            var text = rows.prefix(6).map(\.text)
            text += headings.filter { $0.page == page.index }.map(\.title)
            result[page.index] = TOCText.words(text.joined(separator: " "))
        }
        return result
    }

    static func fromContents(_ contents: ContentsPageParser.Found, pages: [ReflowPage], headings: [HeadingCandidate],
                             observations: [PrintedPageMap.Observation], pageCount: Int, now: Date) -> AutoTOC {
        let excludedPages = Set(contents.pages)
        let tops = topWords(pages, headings: headings, excluding: excludedPages)
        let available = tops.keys.sorted()
        let folios = PrintedPageMap(observations: observations, pageCount: pageCount)
        let entries = contents.entries.filter { $0.label != nil }
        let afterContents = contents.pages.max() ?? -1

        // 1. Где каждый пункт: рядом с посчитанной по колонтитулам страницей, а без колонтитулов —
        //    везде после содержания (и до него — у содержания в конце книги).
        var matched: [Int: (page: Int, score: Double)] = [:]
        for (index, entry) in entries.enumerated() {
            let label = entry.label!
            let estimate = folios.page(for: label)
            let pool: [Int]
            if let estimate {
                pool = available.filter { abs($0 - estimate) <= window }
            } else {
                pool = available
            }
            var best: (page: Int, score: Double)?
            for page in pool {
                let score = TOCText.overlap(title: entry.title, with: tops[page] ?? [])
                guard score >= matchThreshold else { continue }
                let distance = estimate.map { abs(page - $0) } ?? abs(page - (label.value + afterContents))
                if let current = best {
                    let currentDistance = estimate.map { abs(current.page - $0) } ?? abs(current.page - (label.value + afterContents))
                    if score > current.score + 0.01 || (abs(score - current.score) <= 0.01 && distance < currentDistance) { best = (page, score) }
                } else {
                    best = (page, score)
                }
            }
            if let best { matched[index] = best }
        }
        // 2. Найденные страницы идут по порядку пунктов: выпавшая из порядка — совпадение
        //    со случайной строкой (то же название в тексте).
        let order = matched.keys.sorted()
        let pagesInOrder = order.map { matched[$0]!.page }
        let consistent = longestNonDecreasing(pagesInOrder)
        var anchors: [Int: Int] = [:]
        for position in consistent { anchors[order[position]] = pagesInOrder[position] }
        // Без колонтитулов совпадение должно ещё и согласоваться со смещением соседей:
        // одиночная находка далеко от остальных — скорее случайность.
        if folios.isEmpty, anchors.count >= 3 {
            let offsets = anchors.map { $0.value - entries[$0.key].label!.value }.sorted()
            let median = offsets[offsets.count / 2]
            anchors = anchors.filter { abs(($0.value - entries[$0.key].label!.value) - median) <= max(20, pageCount / 20) }
        }

        // 3. Отображение номеров — колонтитулы и найденные заголовки (с весом 2).
        var all = observations
        for (index, page) in anchors { all.append(.init(page: page, label: entries[index].label!, weight: 2)) }
        let map = PrintedPageMap(observations: all, pageCount: pageCount)

        var result: [AutoTOC.Entry] = []
        var lastPage = 0
        for (index, entry) in entries.enumerated() {
            let label = entry.label!
            var page: Int
            if let anchor = anchors[index] {
                page = anchor
            } else if let mapped = map.page(for: label) {
                page = mapped
            } else {
                // Ничего не известно: печатная 1 — первая страница после содержания (или файла).
                page = label.value - 1 + (afterContents < pageCount / 2 ? afterContents + 1 : 0)
            }
            page = min(max(page, 0), max(pageCount - 1, 0))
            // Непроверенный пункт не раньше предыдущего.
            if anchors[index] == nil { page = max(page, lastPage) }
            lastPage = page
            result.append(AutoTOC.Entry(title: entry.title, level: entry.level, page: page, printed: label, verified: anchors[index] != nil))
        }
        return AutoTOC(source: .contents, entries: result, map: map, contentsPages: contents.pages,
                       textPages: pages.count, pageCount: pageCount, builtAt: now)
    }

    /// Позиции самой длинной неубывающей подпоследовательности.
    static func longestNonDecreasing(_ values: [Int]) -> [Int] {
        guard !values.isEmpty else { return [] }
        var length = [Int](repeating: 1, count: values.count)
        var previous = [Int](repeating: -1, count: values.count)
        for i in values.indices {
            for j in 0..<i where values[j] <= values[i] && length[j] + 1 > length[i] {
                length[i] = length[j] + 1
                previous[i] = j
            }
        }
        var cursor = length.indices.max { length[$0] < length[$1] }!
        var result: [Int] = []
        while cursor >= 0 {
            result.append(cursor)
            cursor = previous[cursor]
        }
        return result.reversed()
    }

    /// Какие страницы стоит распознать, чтобы проверить пункты содержания: у скана, где
    /// распознано только начало книги, — страницы вокруг посчитанных по номерам мест
    /// (не больше `limit`), чтобы сверить их с заголовками и уточнить смещение.
    public static func verificationPages(for toc: AutoTOC, have: Set<Int>, limit: Int = 40) -> [Int] {
        guard toc.source == .contents else { return [] }
        let unverified = toc.entries.filter { !$0.verified && !$0.manual }
        guard !unverified.isEmpty else { return [] }
        // Равномерно по оглавлению: смещение меняется по книге (вклейки).
        let sampleCount = min(unverified.count, 8)
        let step = Double(unverified.count) / Double(sampleCount)
        var wanted: [Int] = []
        for sample in 0..<sampleCount {
            let entry = unverified[Int(Double(sample) * step)]
            for delta in [0, 1, -1, 2, -2] {
                let page = entry.page + delta
                guard page >= 0, page < toc.pageCount, !have.contains(page), !wanted.contains(page) else { continue }
                wanted.append(page)
            }
        }
        return Array(wanted.prefix(limit))
    }
}
