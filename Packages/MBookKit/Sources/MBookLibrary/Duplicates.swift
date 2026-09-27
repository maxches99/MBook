import Foundation

/// Похожие книги: одна и та же вещь в FB2 и EPUB, две редакции фанфика,
/// книга, скачанная дважды из разных мест. Файлы разные — хеши тоже, поэтому
/// сравниваем то, что видит читатель: название и фамилию автора.
public enum Duplicates {
    public static func groups(_ books: [BookRecord]) -> [[BookRecord]] {
        Dictionary(grouping: books, by: key)
            .values
            .filter { $0.count > 1 }
            .map { $0.sorted { ($0.openedAt ?? $0.addedAt) > ($1.openedAt ?? $1.addedAt) } }
            .sorted { $0[0].sortTitle.localizedStandardCompare($1[0].sortTitle) == .orderedAscending }
    }

    /// Название без регистра, кавычек, знаков и приписок в скобках
    /// («Дюна (fb2)», «Дюна [редакция 2]») + фамилия первого автора.
    static func key(_ book: BookRecord) -> String {
        var title = book.title.lowercased()
        title = title.replacingOccurrences(of: #"\([^)]*\)|\[[^\]]*\]"#, with: " ", options: .regularExpression)
        title = title.replacingOccurrences(of: "ё", with: "е")
        let letters = title.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }
        let normalized = String(String.UnicodeScalarView(letters))
            .split(separator: " ").joined(separator: " ")
        // Аудиокнига — не дубль своего текста, а его аудиоверсия.
        return normalized + "|" + Shelf.surname(book).replacingOccurrences(of: "ё", with: "е") + (book.format.isAudio ? "|audio" : "")
    }
}
