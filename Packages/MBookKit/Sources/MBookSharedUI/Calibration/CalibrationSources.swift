import CoreText
import Foundation
import MBookDomain
import MBookLibrary
import MBookReader
import MBookTypeset

/// Откуда взять отрывки для калибровки (ADR-106).
enum CalibrationSource: Hashable {
    /// Встроенные тексты на языке: «ru» или «en».
    case builtIn(String)
    /// Книга, которую читают сейчас: следующие страницы с места чтения.
    case book(UUID, title: String)

    var title: String {
        switch self {
        case .builtIn("ru"): String(localized: "Встроенные тексты на русском")
        case .builtIn: String(localized: "Встроенные тексты на английском")
        case .book(_, let title): String(localized: "«\(title)», с места чтения")
        }
    }
}

enum CalibrationSources {
    /// Сколько отрывков берётся: потолок отрывков в сессии.
    static let passageCount = 18

    /// Книга для калибровки: последняя открытая текстовая книга с местом чтения.
    static func currentBook(store: LibraryStore) async -> BookRecord? {
        let books = await store.books()
        return books
            .filter { !$0.format.isAudio && !$0.isOffloaded && $0.openedAt != nil && $0.finishedAt == nil }
            .max { ($0.openedAt ?? .distantPast) < ($1.openedAt ?? .distantPast) }
    }

    /// Отрывки подряд с места чтения; nil — книга не открылась или текста мало
    /// (комикс, скан без распознавания).
    static func bookPassages(_ record: BookRecord, store: LibraryStore) async -> [CalibrationPassage]? {
        guard let document = try? await store.open(record) else { return nil }
        let search = BookSearchService(document: document, settings: ReaderSettings())
        let language = record.language.map(RecapLanguages.code) ?? "ru"
        var spine = record.locator?.spineIndex ?? 0
        var offset = record.locator?.characterOffset ?? 0
        var result: [CalibrationPassage] = []
        // Глава кончилась — дальше со следующей; не дальше десяти глав вперёд.
        var chapters = 0
        while result.count < passageCount, spine < document.spine.count, chapters < 10 {
            let text = await search.chapterText(at: spine)
            let more = CalibrationQuiz.passages(
                in: text, from: offset, count: passageCount - result.count, language: language,
                source: record.title, idPrefix: "book-\(spine)"
            )
            result += more
            spine += 1
            offset = 0
            chapters += 1
        }
        return result.count >= 8 ? result : nil
    }

    /// Гарнитуры-кандидаты для сетки: установленные, кроме моноширинной, которые знают
    /// все буквы текстов. Порядок — по предпочтению: книжные антиквы, потом рубленый,
    /// потом свои шрифты читателя.
    static func candidateFonts(for passages: [CalibrationPassage]) -> [String] {
        let preferred = ["Charter", "Georgia", "Palatino", "Iowan Old Style", "Times New Roman", "Helvetica Neue"]
        let own = FontLibrary.shared.families
        let letters = Set(passages.prefix(6).flatMap { $0.text.filter(\.isLetter) })
        return (preferred + own).filter { family in
            ReaderSettings.availableFonts.contains(family) && covers(family, letters)
        }
    }

    private static func covers(_ family: String, _ letters: Set<Character>) -> Bool {
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, 16, nil)
        // Шрифта нет — CoreText подставляет другой: такая гарнитура не годится.
        guard (CTFontCopyFamilyName(font) as String) == family else { return false }
        let set = CTFontCopyCharacterSet(font) as CharacterSet
        return letters.allSatisfy { letter in letter.unicodeScalars.allSatisfy(set.contains) }
    }
}
