import Foundation

/// Правки атласа книги (ADR-101) — файлом рядом с книгой: ручные точки, скрытые
/// места, расстановка на рисунке-карте и дальняя граница прочитанного. Библиотека
/// хранит байты и не знает формата: он у атласа в читалке.
extension LibraryStore {
    static let atlasFileName = "atlas.json"

    public func atlasData(for bookID: UUID) -> Data? {
        try? Data(contentsOf: bookDirectory(bookID).appendingPathComponent(Self.atlasFileName))
    }

    /// nil — правок нет, файл удаляется.
    public func saveAtlasData(_ data: Data?, for bookID: UUID) {
        let url = bookDirectory(bookID).appendingPathComponent(Self.atlasFileName)
        guard let data else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
