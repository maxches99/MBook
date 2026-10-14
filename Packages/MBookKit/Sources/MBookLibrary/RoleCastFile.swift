import Foundation

/// Состав «радиоспектакля» (ADR-104) — файлом рядом с книгой: персонажи, их
/// голоса, объединения и голос рассказчика. Это правки читателя, а не кэш:
/// лежат с книгой, как атлас. Библиотека хранит байты и не знает формата.
extension LibraryStore {
    static let roleCastFileName = "rolecast.json"

    public func roleCastData(for bookID: UUID) -> Data? {
        try? Data(contentsOf: bookDirectory(bookID).appendingPathComponent(Self.roleCastFileName))
    }

    /// nil — состава нет, файл удаляется.
    public func saveRoleCastData(_ data: Data?, for bookID: UUID) {
        let url = bookDirectory(bookID).appendingPathComponent(Self.roleCastFileName)
        guard let data else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
