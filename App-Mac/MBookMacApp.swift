import MBookLibrary
import MBookMacUI
import MBookReader
import SwiftUI

@main
struct MBookMacApp: App {
    @State private var settingsStore = ReaderSettingsStore()
    private let store = LibraryStore()

    var body: some Scene {
        Window("Библиотека", id: "library") {
            MacLibraryView(store: store, sampleBookURL: Bundle.main.url(forResource: "sample", withExtension: "fb2"))
                .frame(minWidth: 640, minHeight: 440)
        }
        .defaultSize(width: 1000, height: 700)

        // Каждая книга — своё окно; система восстанавливает их после перезапуска.
        WindowGroup("Книга", for: UUID.self) { $bookID in
            MacBookWindow(bookID: bookID, store: store, settingsStore: settingsStore)
        }
        .defaultSize(width: 1100, height: 800)

        Settings {
            MacSettingsView(store: settingsStore)
        }
    }
}
