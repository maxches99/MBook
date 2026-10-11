import Foundation
import MBookDictionary
import MBookDomain
import MBookLibrary

/// Книга полки, как её видит страница в браузере.
public struct TransferBook: Codable, Sendable, Equatable {
    public var id: UUID
    public var title: String
    public var authors: String
    public var format: String
    public var size: Int64
    /// Аудиокнига из нескольких файлов хранится папкой — одним файлом её не отдать.
    public var downloadable: Bool

    public init(id: UUID, title: String, authors: String, format: String, size: Int64, downloadable: Bool) {
        self.id = id
        self.title = title
        self.authors = authors
        self.format = format
        self.size = size
        self.downloadable = downloadable
    }
}

/// Исходный файл книги для скачивания и имя, под которым его отдать.
public struct TransferFile: Sendable {
    public var url: URL
    public var name: String

    public init(url: URL, name: String) {
        self.url = url
        self.name = name
    }
}

public enum TransferImportResult: Sendable, Equatable {
    case imported(title: String)
    case duplicate(title: String)
    case failed(message: String)
}

/// Что серверу нужно от полки. Замыкания, а не `LibraryStore` напрямую, — чтобы
/// сервер проверялся в тестах без настоящей библиотеки.
public struct TransferLibrary: Sendable {
    public var books: @Sendable () async -> [TransferBook]
    public var file: @Sendable (UUID) async -> TransferFile?
    /// Принятый файл — в обычный конвейер импорта. Файл после вызова удаляется.
    public var importFile: @Sendable (URL) async -> TransferImportResult

    public init(
        books: @escaping @Sendable () async -> [TransferBook],
        file: @escaping @Sendable (UUID) async -> TransferFile?,
        importFile: @escaping @Sendable (URL) async -> TransferImportResult
    ) {
        self.books = books
        self.file = file
        self.importFile = importFile
    }

    /// Полка приложения: импорт — тот же `LibraryStore.importBook`, что у
    /// «Файлов» и «Поделиться», с дубликатами и предложением новой версии (ADR-048).
    public static func store(_ store: LibraryStore) -> TransferLibrary {
        TransferLibrary(
            books: {
                var list: [TransferBook] = []
                for record in await store.books() {
                    let url = await store.fileURL(for: record)
                    var isDirectory: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    list.append(TransferBook(
                        id: record.id, title: record.title, authors: record.authors.joined(separator: ", "),
                        format: record.format.rawValue, size: Int64(record.fileSize),
                        downloadable: exists && !isDirectory.boolValue
                    ))
                }
                return list
            },
            file: { id in
                guard let record = await store.book(id: id) else { return nil }
                let url = await store.fileURL(for: record)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
                return TransferFile(url: url, name: downloadName(record, url: url))
            },
            importFile: { url in
                // Словарь — в словари (ADR-086). Части StarDict приходят по одной:
                // первые ждут остальных, словарь собирается, когда придёт последняя.
                if DictionaryFiles.isDictionaryFile(url) {
                    return dictionaryResult(await DictionaryShelf.shared.importFiles([url]))
                }
                do {
                    switch try await store.importBook(from: url) {
                    case .imported(let record): return .imported(title: record.title)
                    case .duplicate(let record): return .duplicate(title: record.title)
                    }
                } catch {
                    return .failed(message: error.localizedDescription)
                }
            }
        )
    }

    static func dictionaryResult(_ report: DictionaryImportReport) -> TransferImportResult {
        if let added = report.added.first { return .imported(title: String(localized: "словарь «\(added.name)»")) }
        if let duplicate = report.duplicates.first { return .duplicate(title: String(localized: "словарь «\(duplicate)»")) }
        if !report.waiting.isEmpty { return .imported(title: String(localized: "часть словаря — ждёт остальных файлов")) }
        return .failed(message: report.failures.first ?? String(localized: "не словарь"))
    }

    /// Имя при скачивании: как файл назывался при добавлении, иначе «Автор — Название.epub».
    static func downloadName(_ record: BookRecord, url: URL) -> String {
        let ext = url.pathExtension
        if let original = record.originalFileName, !original.isEmpty,
           URL(fileURLWithPath: original).pathExtension.lowercased() == ext.lowercased() {
            return original
        }
        let base = record.authors.first.map { "\($0) — \(record.title)" } ?? record.title
        let clean = base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: " ")
        return ext.isEmpty ? clean : "\(clean).\(ext)"
    }
}
