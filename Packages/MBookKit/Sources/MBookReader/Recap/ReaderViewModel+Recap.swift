import Foundation
import MBookTypeset
import NaturalLanguage

extension ReaderViewModel {
    /// Граница пересказа: конец того, что сейчас на экране. Экран читатель уже
    /// видит — это не спойлер; дальше — ни знака. Пока глава не свёрстана —
    /// сохранённое место чтения.
    public var recapLimit: RecapLimit? {
        // По маршруту прочитано пройденное по нему, а не всё до места в порядке книги (ADR-108).
        if let limit = routeRecapLimit { return limit }
        if let chapter, let range = visibleRange, chapter.typeset.spineIndex == position.spineIndex {
            return RecapLimit(spineIndex: position.spineIndex,
                              offset: chapter.typeset.plainOffset(for: range.location + range.length))
        }
        return record.locator.map { RecapLimit(spineIndex: $0.spineIndex, offset: $0.characterOffset) }
    }

    /// Книга для пересказа: тексты глав — из того же кэша, что у поиска.
    func recapBook(language: String) -> RecapBook {
        let search = search
        let count = spineSizes.count
        return RecapBook(
            key: record.layoutKey,
            chapterCount: count,
            titles: (0..<count).map { title(forSpineIndex: $0) },
            language: language,
            text: { await search.chapterText(at: $0) }
        )
    }

    /// Язык книги: из метаданных, а если их нет — по тексту первых глав.
    func recapBookLanguage() async -> String? {
        if let language = bookLanguage, !language.isEmpty { return RecapLanguages.code(language) }
        var sample = ""
        for index in 0..<min(spineSizes.count, 6) where sample.count < 3000 {
            sample += await search.chapterText(at: index)
        }
        guard !sample.isEmpty else { return nil }
        return NLLanguageRecognizer.dominantLanguage(for: String(sample.prefix(4000))).map { RecapLanguages.code($0.rawValue) }
    }
}
