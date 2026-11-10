import Foundation
import MBookLibrary
import MBookReader

/// «Что почитать» для Siri и Команд (ADR-121): тот же подбор, ответ — фразой.
/// Время и настроение из команды; не заданы — последний выбор на этом устройстве.
public enum ReadNextAnswer {
    @MainActor
    public static func pick(
        store: LibraryStore = LibraryStore(), time: ReadNextRequest.Time? = nil, mood: ReadNextRequest.Mood? = nil,
        limit: Int = 3
    ) async -> (request: ReadNextRequest, result: ReadNext.Result) {
        var request = ReadNextRequest.load()
        if let time { request.time = time }
        if let mood {
            request.moods = []
            request.toggle(mood)
        }
        let books = await store.books()
        let vectors = await AnnotationVectors.shared.vectors(for: books)
        let context = await store.readNextContext(
            readerLanguage: InterlinearSettings.readerLanguage, difficulty: BookDifficultyCenter.shared.verdicts, vectors: vectors
        )
        let result = await Task.detached(priority: .userInitiated) {
            ReadNext.pick(books, request: request, context: context, limit: limit)
        }.value
        return (request, result)
    }

    /// «Можно почитать: «Мессия Дюны» — следующая в цикле «Дюна»; …»
    public static func dialog(_ result: ReadNext.Result) -> String {
        if let empty = result.empty { return empty.message }
        let lines = result.picks.map { pick in
            pick.reasons.first.map { "«\(pick.book.title)» — \($0.text)" } ?? "«\(pick.book.title)»"
        }
        return String(localized: "Можно почитать: \(lines.joined(separator: "; ")).")
    }
}
