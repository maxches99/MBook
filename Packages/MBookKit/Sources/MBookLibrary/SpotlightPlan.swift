import CryptoKit
import Foundation

/// Что из полки нужно переиндексировать в Spotlight (ADR-068).
///
/// Раньше на каждом запуске и при каждом уходе в фон индекс стирался и собирался заново:
/// у каждой книги читалась обложка, сжималась до 400 пикселей и кодировалась в JPEG —
/// у полки на три тысячи книг это 18 секунд процессора. Теперь у каждого элемента (книга,
/// цитата) есть подпись из того, что уходит в индекс; индексируется только то, у чего
/// подпись не совпала с прошлой, а исчезнувшее удаляется по идентификатору.
public enum SpotlightPlan {
    /// Растёт, когда меняется состав или вид элементов индекса: подписи прошлой версии не годятся.
    public static let version = 1

    public struct Item: Sendable {
        public let id: String
        public let signature: String
        public let record: BookRecord
        /// nil у элемента-книги.
        public let highlight: Highlight?
    }

    public struct Diff: Sendable {
        /// Новое и изменившееся.
        public let changed: [Item]
        /// Идентификаторы того, чего на полке больше нет.
        public let removed: [String]
        /// Прошлого состояния нет (первый запуск, стёрт кэш): индекс собирается с нуля.
        public let isFull: Bool
        public var isEmpty: Bool { !isFull && changed.isEmpty && removed.isEmpty }
    }

    public static func identifier(book: UUID) -> String { "book:\(book.uuidString)" }
    public static func identifier(book: UUID, highlight: UUID) -> String { "quote:\(book.uuidString):\(highlight.uuidString)" }

    /// Все элементы полки с подписями. Читает цитаты каждой книги и отметку времени обложки,
    /// но не саму обложку.
    public static func items(in store: LibraryStore) async -> [Item] {
        var result: [Item] = []
        for record in await store.books() {
            let coverStamp = record.hasCover
                ? (try? store.coverURL(for: record).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
                    .timeIntervalSince1970
                : nil
            result.append(Item(
                id: identifier(book: record.id),
                signature: digest([
                    "book", String(version), record.title, record.authors.joined(separator: "\u{1E}"), record.series ?? "",
                    String((record.annotation ?? "").prefix(300)), record.openedAt.map { String($0.timeIntervalSince1970) } ?? "",
                    String(record.hasCover), coverStamp.map { String($0) } ?? "",
                ]),
                record: record, highlight: nil
            ))
            for highlight in await store.annotations(for: record.id).highlights {
                result.append(Item(
                    id: identifier(book: record.id, highlight: highlight.id),
                    // Теги — в конце и только если есть: у цитат без тегов подпись прежняя,
                    // и переход на версию с тегами не переиндексирует всю полку.
                    signature: digest(["quote", String(version), highlight.text, highlight.note ?? "", record.title, record.authorLine]
                        + (highlight.tags.isEmpty ? [] : ["tags", highlight.tags.joined(separator: "\u{1E}")])),
                    record: record, highlight: highlight
                ))
            }
        }
        return result
    }

    /// Ключевые слова цитаты в Spotlight: «цитата», название книги и теги — и как
    /// есть, и с «#», чтобы находилось и «философия», и «#философия» (ADR-072).
    public static func quoteKeywords(_ highlight: Highlight, record: BookRecord) -> [String] {
        ["цитата", record.title] + highlight.tags + highlight.tags.map { "#" + $0 }
    }

    /// Сравнить с прошлым состоянием (`nil` — его нет).
    public static func diff(_ items: [Item], saved: [String: String]?) -> Diff {
        guard let saved else { return Diff(changed: items, removed: [], isFull: true) }
        let present = Set(items.map(\.id))
        return Diff(
            changed: items.filter { saved[$0.id] != $0.signature },
            removed: saved.keys.filter { !present.contains($0) }.sorted(),
            isFull: false
        )
    }

    public static func state(of items: [Item]) -> [String: String] {
        Dictionary(items.map { ($0.id, $0.signature) }, uniquingKeysWith: { first, _ in first })
    }

    public static func loadState(from url: URL) -> [String: String]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
    }

    public static func saveState(_ state: [String: String], to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    private static func digest(_ parts: [String]) -> String {
        let hash = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        return hash.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
