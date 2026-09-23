import MBookLibrary
import MBookUI
import SwiftUI

@main
struct MBookApp: App {
    @State private var settingsStore = ReaderSettingsStore()
    private let store = LibraryStore()

    var body: some Scene {
        WindowGroup {
            LibraryScene(
                store: store,
                settingsStore: settingsStore,
                sampleBookURL: Bundle.main.url(forResource: "sample", withExtension: "fb2")
            )
        }

        // Книга в отдельном окне (iPad): рядом с полкой или с другой книгой.
        WindowGroup(for: UUID.self) { $bookID in
            BookWindowScene(bookID: bookID, store: store, settingsStore: settingsStore)
        }
    }
}
