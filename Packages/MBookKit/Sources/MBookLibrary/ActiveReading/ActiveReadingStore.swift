import Foundation

/// Активное чтение книги (ADR-110) — файлом рядом с книгой, как правки атласа.
/// Библиотека хранит состояние целиком; что в нём — решает читалка.
extension LibraryStore {
    static let activeReadingFileName = "active-reading.json"

    public func activeReading(for bookID: UUID) -> ActiveReadingState {
        ActiveReadingState.decode(try? Data(contentsOf: activeReadingURL(bookID)))
    }

    public func saveActiveReading(_ state: ActiveReadingState, for bookID: UUID) {
        let url = activeReadingURL(bookID)
        guard let data = state.encoded() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Все книги, где активное чтение что-то накопило, — для повторения вне книги.
    public func activeReadingBooks() async -> [(id: UUID, state: ActiveReadingState)] {
        var result: [(id: UUID, state: ActiveReadingState)] = []
        for book in await books() {
            let url = activeReadingURL(book.id)
            guard let data = try? Data(contentsOf: url) else { continue }
            let state = ActiveReadingState.decode(data)
            if !state.records.isEmpty { result.append((book.id, state)) }
        }
        return result
    }

    private func activeReadingURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent(Self.activeReadingFileName)
    }
}
