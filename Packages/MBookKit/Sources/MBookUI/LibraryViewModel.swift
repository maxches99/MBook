#if canImport(UIKit)
import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset
import Observation
import UIKit

@MainActor
@Observable
public final class LibraryViewModel {
    public private(set) var books: [BookRecord] = []
    public private(set) var covers: [UUID: UIImage] = [:]
    public private(set) var isBusy = false
    public var errorMessage: String?

    public let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    public func refresh() async {
        books = await store.books()
        await loadCovers()
    }

    public func importBooks(at urls: [URL]) async {
        isBusy = true
        defer { isBusy = false }
        var failures: [String] = []
        for url in urls {
            do {
                _ = try await store.importBook(from: url)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        await refresh()
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
        }
    }

    public func delete(_ record: BookRecord) async {
        await store.delete(record)
        PaginationCache().removeAll(book: record.contentHash)
        covers[record.id] = nil
        await refresh()
    }

    public func document(for record: BookRecord) async -> (any BookDocument)? {
        let interval = Trace.signposter.beginInterval("Открытие документа", id: Trace.signposter.makeSignpostID())
        defer { Trace.signposter.endInterval("Открытие документа", interval) }
        do {
            return try await store.open(record)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func loadCovers() async {
        for record in books where covers[record.id] == nil && record.hasCover {
            guard let data = await store.coverData(for: record), let image = UIImage(data: data) else { continue }
            covers[record.id] = image
        }
    }
}
#endif
