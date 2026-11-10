import MBookLibrary
import MBookMacUI
import MBookOCR
import MBookOPDS
import MBookReader
import MBookSharedUI
import MBookSync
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
    /// Присланная книга с заметками: спросить, что с ней делать (ADR-063).
    private let sharedNotes: SharedNotesCenter
    /// Профиль одним файлом: выгрузить и слить с присланным (ADR-074).
    private let profile: ProfileCenter
    /// Резервная копия одним файлом, автокопии раз в неделю (ADR-095).
    private let backup: BackupCenter
    private let export = ExportController()
    /// Папка «Входящие»: на Mac следим постоянно, пока приложение запущено (ADR-058).
    private let inboxFolder: InboxFolderController
    /// Общая семейная полка в общей папке (ADR-081).
    private let family: FamilyShelfController
    /// Поиск по тексту всех книг (⌘⇧F): индекс строится в фоне.
    private let librarySearch: LibrarySearchCenter
    /// «Читать вместе» через SharePlay (ADR-100).
    private let readTogether: ReadTogetherCenter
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
        updates = UpdateCenter(store: store, catalogStore: downloads.catalogStore, downloads: downloads)
        versions = BookVersionCenter(store: store)
        sharedNotes = SharedNotesCenter(store: store)
        // Профиль — каталоги, источники, подписки, пресеты — синхронизируется вместе с книгами.
        let profileStores = ProfileStores.app(store: store, catalogStore: downloads.catalogStore, updates: updates)
        sync.attachProfile(profileStores)
        profile = ProfileCenter(stores: profileStores, device: sync.currentDevice)
        backup = BackupCenter(library: store, profile: profileStores, device: sync.currentDevice, sync: sync)
        let librarySearch = LibrarySearchCenter(store: store)
        self.librarySearch = librarySearch
        inboxFolder = InboxFolderController(store: store)
        inboxFolder.activate()
        family = FamilyShelfController(store: store)
        // Распознавание сканов (ADR-062): распознанное попадает в поиск по библиотеке.
        OCRCenter.shared.configure(store: store)
        OCRCenter.shared.onTextChanged = { librarySearch.libraryChanged() }
        // Нажатие на уведомление «Подборка дня».
        NotificationRouter.install()
        readTogether = ReadTogetherCenter(store: store)
        readTogether.listen()
    }

    var body: some Scene {
        Window("Библиотека", id: "library") {
            MacLibraryView(store: store, downloads: downloads, sampleBookURL: Bundle.main.url(forResource: "sample", withExtension: "fb2"))
                .frame(minWidth: 640, minHeight: 440)
                .environment(updates)
                .environment(versions)
                .environment(sharedNotes)
                .environment(profile)
                .environment(backup)
                .environment(backup)
                .environment(export)
                .environment(kosync)
                .environment(librarySearch)
                .environment(family)
                .environment(readTogether)
        }
        .defaultSize(width: 1000, height: 700)
        .commands {
            LibrarySearchCommands()
            // «Слушать → Отметить момент» ⌘⇧D (ADR-117).
            MomentCommands()
            // «Импорт с iPhone или iPad» (Continuity Camera): снимок шкафа или штрихкода (ADR-119).
            ImportFromDevicesCommands()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                sync.startPeriodic()
                family.startPeriodic()
                // Автокопия — раз в неделю, когда приложение запущено (ADR-095).
                backup.checkIfDue()
                updates.checkIfDue()
                librarySearch.resume()
                OCRCenter.shared.resume()
            } else {
                sync.stopPeriodic()
                family.stopPeriodic()
            }
        }

        // Каждая книга — своё окно; система восстанавливает их после перезапуска.
        WindowGroup("Книга", for: UUID.self) { $bookID in
            MacBookWindow(bookID: bookID, store: store, settingsStore: settingsStore)
                .environment(export)
                .environment(kosync)
                .environment(readTogether)
        }
        .defaultSize(width: 1100, height: 800)

        Settings {
            TabView {
                MacSettingsView(store: settingsStore)
                    .tabItem { Label("Чтение", systemImage: "textformat") }
                Form {
                    SyncSettingsSection(sync: sync)
                    ProfileSettingsSection(center: profile)
                    KOSyncSettingsSection(kosync: kosync)
                }
                    .formStyle(.grouped)
                    .frame(width: 460)
                    .padding()
                    .tabItem { Label("Синхронизация", systemImage: "arrow.triangle.2.circlepath") }
                Form { FamilyShelfSettingsSection(family: family) }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Общая полка", systemImage: "person.2") }
                Form { BookClubSettingsSection(store: store) }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Книжный клуб", systemImage: "text.bubble") }
                Form {
                    Section {
                        DeadlineReminderSettings(store: store)
                    } header: {
                        Text("Дочитать к сроку")
                    } footer: {
                        Text("Если у книги стоит срок, а сегодняшний план не выполнен.")
                    }
                    Section {
                        RealTimeReminderSettings(store: store)
                    } header: {
                        Text("Книга в реальном времени")
                    } footer: {
                        Text("Когда приходят письма и записи книг, которые идут в реальном времени.")
                    }
                }
                    .formStyle(.grouped)
                    .frame(width: 460)
                    .padding()
                    .tabItem { Label("Сроки", systemImage: "calendar.badge.clock") }
                Form { SharingSettingsSection() }
                    .formStyle(.grouped)
                    .frame(width: 460)
                    .padding()
                    .tabItem { Label("Заметки", systemImage: "quote.bubble") }
                NavigationStack { DictionaryManagerView() }
                    .frame(width: 480, height: 560)
                    .tabItem { Label("Словари", systemImage: "character.book.closed") }
                NavigationStack { StorageSettingsView(sync: sync) }
                    .frame(width: 460, height: 560)
                    .tabItem { Label("Хранилище", systemImage: "internaldrive") }
                NavigationStack { BackupSettingsView(center: backup) }
                    .frame(width: 480, height: 620)
                    .tabItem { Label("Резервная копия", systemImage: "archivebox") }
                Form {
                    UpdatesSettingsSection(updates: updates)
                    NewReleasesSettingsSection(center: updates.releases)
                }
                    .formStyle(.grouped)
                    .frame(width: 460)
                    .padding()
                    .tabItem { Label("Обновления", systemImage: "bell") }
                Form { InboxFolderSettingsSection(inbox: inboxFolder) }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Входящие", systemImage: "tray.and.arrow.down") }
                Form { OCRSettingsSection() }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Сканы", systemImage: "text.viewfinder") }
                Form { ComicMetadataSettingsSection() }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Комиксы", systemImage: "books.vertical") }
                Form { ScholarlySettingsSection() }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Научный режим", systemImage: "graduationcap") }
                Form { ExportSettingsSection(export: export) }
                    .formStyle(.grouped)
                    .frame(width: 480)
                    .padding()
                    .tabItem { Label("Экспорт", systemImage: "square.and.arrow.up") }
            }
        }
    }
}
