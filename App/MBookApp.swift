import MBookLibrary
import MBookOCR
import MBookOPDS
import MBookSharedUI
import MBookSync
import MBookTypeset
import MBookUI
import BackgroundTasks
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
    /// Папка «Входящие»: новые книги из выбранной папки — на полку (ADR-058).
    private let inboxFolder: InboxFolderController
    /// Общая семейная полка в общей папке (ADR-081).
    private let family: FamilyShelfController
    /// Поиск по тексту всех книг: индекс строится в фоне, пока приложение на экране.
    private let librarySearch: LibrarySearchCenter
    /// «Читать вместе» через SharePlay (ADR-100): сессию можно принять и с закрытой книгой.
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
            identifier: AppDelegate.downloadSession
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
        AppDelegate.updates = updates
        let librarySearch = LibrarySearchCenter(store: store)
        self.librarySearch = librarySearch
        inboxFolder = InboxFolderController(store: store)
        family = FamilyShelfController(store: store)
        // Распознавание сканов (ADR-062): распознанное попадает в поиск по библиотеке.
        OCRCenter.shared.configure(store: store)
        OCRCenter.shared.onTextChanged = { librarySearch.libraryChanged() }
        // Часы (ADR-093): сессия — сразу, чтобы дошли ответы из очереди; следить за
        // проигрывателем мост начнёт, только если часы сопряжены.
        WatchBridge.shared.start(store: store)
        readTogether = ReadTogetherCenter(store: store)
        readTogether.listen()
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
            .environment(updates)
            .environment(versions)
            .environment(sharedNotes)
            .environment(profile)
            .environment(backup)
            .environment(backup)
            .environment(export)
            .environment(kosync)
            .environment(librarySearch)
            .environment(inboxFolder)
            .environment(family)
            .environment(readTogether)
            // Фокус с тёмной темой: полка тоже тёмная, пока он включён (ADR-066).
            .preferredColorScheme(FocusFilterState.shared.filter?.forceDark == true ? .dark : nil)
        }
        // Пока приложение на экране — синхронизация раз в минуту; свернули — хватит.
        // Индексация поиска по книгам — тоже только на экране: в фоне она встаёт
        // и потом продолжается с той же главы.
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { Task { await MBookFocusFilter.refresh() } }
            if phase == .active { sync.startPeriodic() } else { sync.stopPeriodic() }
            // Автокопия — когда приложение на экране и прошла неделя (ADR-095).
            if phase == .active { backup.checkIfDue() }
            if phase == .active { family.startPeriodic() } else { family.stopPeriodic() }
            if phase == .active { librarySearch.resume() }
            if phase == .background { librarySearch.suspend() }
            // Распознавание сканов — тоже только на экране; встало — продолжится с той же страницы.
            if phase == .active { OCRCenter.shared.resume() }
            if phase == .background { OCRCenter.shared.suspend() }
            // Папку «Входящие» проверяем, когда приложение на экране; в фоне не следим.
            if phase == .active { inboxFolder.activate() }
            if phase == .background { inboxFolder.deactivate() }
            if phase == .background { AppDelegate.scheduleUpdateCheck() }
        }

        // Книга в отдельном окне (iPad): рядом с полкой или с другой книгой.
        WindowGroup(for: UUID.self) { $bookID in
            BookWindowScene(bookID: bookID, store: store, settingsStore: settingsStore)
                .environment(updates)
                .environment(export)
                .environment(kosync)
                .environment(readTogether)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static let downloadSession = "com.maxchesnikov.mbook.downloads"
    static let updateTask = "com.maxchesnikov.mbook.updates"
    @MainActor static var updates: UpdateCenter?

    /// Фоновая проверка обновлений: система будит приложение, когда сочтёт
    /// нужным (обычно раз в несколько часов), — нашлось новое, будет уведомление.
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Нажатие на уведомление «Подборка дня» — до первого окна.
        NotificationRouter.install()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.updateTask, using: nil) { task in
            Self.scheduleUpdateCheck()
            let work = Task { @MainActor in
                let found = await Self.updates?.check(force: false, notify: true) ?? 0
                task.setTaskCompleted(success: found >= 0)
            }
            task.expirationHandler = { work.cancel() }
        }
        return true
    }

    static func scheduleUpdateCheck() {
        let request = BGAppRefreshTaskRequest(identifier: updateTask)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 6 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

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
