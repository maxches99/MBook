import Foundation
import MBookLibrary
import MBookReader
import MBookUpdates

extension UpdateCenter {
    /// Сравнить найденную версию с книгой на полке — в фоне; результат ложится в кэш по
    /// паре хешей, и «Обновить» его не пересчитывает (ADR-111).
    func summarize(_ update: BookUpdate) async -> VersionDiff? {
        guard let record = await store.book(id: update.bookID), !record.format.isAudio else { return nil }
        let store = store, file = update.file
        let diff = await Task.detached(priority: .utility) {
            await VersionMigration.diff(for: record, file: file, store: store)
        }.value
        versionDiffs[update.bookID] = diff
        return diff
    }

    /// Подпись под книгой в плашке: что изменилось, если уже сравнили.
    public func summary(for update: BookUpdate) -> String {
        versionDiffs[update.bookID]?.headline ?? update.summary
    }
}
