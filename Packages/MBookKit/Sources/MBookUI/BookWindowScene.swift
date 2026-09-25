#if canImport(UIKit)
import MBookReader
import MBookDomain
import MBookLibrary
import SwiftUI

/// Книга в отдельном окне iPad: открывается из контекстного меню обложки и
/// восстанавливается системой вместе с окном — по идентификатору книги.
public struct BookWindowScene: View {
    let bookID: UUID?
    let store: LibraryStore
    let settingsStore: ReaderSettingsStore

    @State private var opened: (record: BookRecord, document: any BookDocument)?
    @State private var failure: String?
    @Environment(\.dismissWindow) private var dismissWindow

    public init(bookID: UUID?, store: LibraryStore, settingsStore: ReaderSettingsStore) {
        self.bookID = bookID
        self.store = store
        self.settingsStore = settingsStore
    }

    public var body: some View {
        Group {
            if let opened {
                BookReader(
                    record: opened.record,
                    document: opened.document,
                    store: store,
                    settingsStore: settingsStore,
                    onClose: { dismissWindow() },
                    onOpenBook: { next in
                        // В отдельном окне следующая книга открывается в нём же.
                        self.opened = nil
                        Task { await load(next.id) }
                    }
                )
            } else if let failure {
                ContentUnavailableView {
                    Label("Не открывается", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Закрыть окно") { dismissWindow() }
                }
            } else {
                ProgressView().controlSize(.large)
            }
        }
        .task(id: bookID) { await load(bookID) }
    }

    private func load(_ bookID: UUID?) async {
        guard let bookID, let record = await store.book(id: bookID) else {
            failure = String(localized: "Книги больше нет в библиотеке.")
            return
        }
        do {
            opened = (record, try await store.open(record))
        } catch {
            failure = error.localizedDescription
        }
    }
}
#endif
