import MBookLibrary
import MBookMacUI
import MBookOPDS
import MBookReader
import MBookSharedUI
import MBookTypeset
import SwiftUI

@main
struct MBookMacApp: App {
    @State private var settingsStore = ReaderSettingsStore()
    private let store: LibraryStore
    /// Загрузки из каталогов — одна фоновая сессия на приложение.
    private let downloads: DownloadCenter
    private let sync: SyncController
    /// Место чтения с KOReader (Kindle, Kobo) через его сервер синхронизации.
    private let kosync: KOSyncController
    private let updates: UpdateCenter
    /// Новая версия книги, которая уже на полке: предложить обновить (ADR-048).
    private let versions: BookVersionCenter
    private let export = ExportController()
    /// Поиск по тексту всех книг (⌘⇧F): индекс строится в фоне.
    private let librarySearch: LibrarySearchCenter
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Свои шрифты читателя — до первой вёрстки.
        FontLibrary.shared.registerInstalled()
        let store = LibraryStore()
        self.store = store
        downloads = DownloadCenter(
            store: store,
            catalogStore: CatalogStore(root: LibraryStore.defaultRoot()),
            identifier: "com.maxchesnikov.mbook.mac.downloads"
        )
        sync = SyncController(store: store)
        kosync = KOSyncController(store: store)
        updates = UpdateCenter(store: store, catalogStore: downloads.catalogStore)
        versions = BookVersionCenter(store: store)
        librarySearch = LibrarySearchCenter(store: store)
        // Нажатие на уведомление «Подборка дня».
        NotificationRouter.install()
    }

    var body: some Scene {
        Window("Библиотека", id: "library") {
            MacLibraryView(store: store, downloads: downloads, sampleBookURL: Bundle.main.url(forResource: "sample", withExtension: "fb2"))
                .frame(minWidth: 640, minHeight: 440)
                .environment(updates)
                .environment(versions)
                .environment(export)
                .environment(kosync)
                .environment(librarySearch)
        }
        .defaultSize(width: 1000, height: 700)
        .commands { LibrarySearchCommands() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                sync.startPeriodic()
                updates.checkIfDue()
                librarySearch.resume()
            } else {
                sync.stopPeriodic()
            }
        }

        // Каждая книга — своё окно; система восстанавливает их после перезапуска.
        WindowGroup("Книга", for: UUID.self) { $bookID in
            MacBookWindow(bookID: bookID, store: store, settingsStore: settingsStore)
                .environment(export)
                .environment(kosync)
        }
        .defaultSize(width: 1100, height: 800)

        Settings {
            TabView {
                MacSettingsView(store: settingsStore)
                    .tabItem { Label("Чтение", systemImage: "textformat") }
                Form {
                    SyncSettingsSection(sync: sync)
                    KOSyncSettingsSection(kosync: kosync)
                }
                    .formStyle(.grouped)
                    .frame(width: 460)
                    .padding()
                    .tabItem { Label("Синхронизация", systemImage: "arrow.triangle.2.circlepath") }
                Form { UpdatesSettingsSection(updates: updates) }
                    .formStyle(.grouped)
                    .frame(width: 460)
                    .padding()
                    .tabItem { Label("Обновления", systemImage: "bell") }
                Form { ExportSettingsSection(export: export) }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Экспорт", systemImage: "square.and.arrow.up") }
            }
        }
    }
}
