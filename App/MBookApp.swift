import MBookLibrary
import MBookOPDS
import MBookSharedUI
import MBookTypeset
import MBookUI
import SwiftUI
import UIKit

@main
struct MBookApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var settingsStore = ReaderSettingsStore()
    private let store: LibraryStore
    /// Общие на всё приложение: фоновая сессия загрузок должна быть одна, и она
    /// нужна, даже когда система будит приложение без окон — ради готовой книги.
    private let downloads: DownloadCenter
    private let sync: SyncController
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Свои шрифты читателя — до первой вёрстки.
        FontLibrary.shared.registerInstalled()
        let store = LibraryStore()
        self.store = store
        downloads = DownloadCenter(
            store: store,
            catalogStore: CatalogStore(root: LibraryStore.defaultRoot()),
            identifier: AppDelegate.downloadSession
        )
        sync = SyncController(store: store)
    }

    var body: some Scene {
        WindowGroup {
            LibraryScene(
                store: store,
                settingsStore: settingsStore,
                downloads: downloads,
                sync: sync,
                sampleBookURL: Bundle.main.url(forResource: "sample", withExtension: "fb2")
            )
        }
        // Пока приложение на экране — синхронизация раз в минуту; свернули — хватит.
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { sync.startPeriodic() } else { sync.stopPeriodic() }
        }

        // Книга в отдельном окне (iPad): рядом с полкой или с другой книгой.
        WindowGroup(for: UUID.self) { $bookID in
            BookWindowScene(bookID: bookID, store: store, settingsStore: settingsStore)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static let downloadSession = "com.maxchesnikov.mbook.downloads"

    /// Система разбудила приложение: фоновые загрузки закончились. Колбэк отдаём
    /// загрузчику — он вызовет его, когда разберёт все события сессии.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundSessionEvents.store(completionHandler, for: identifier)
    }
}
