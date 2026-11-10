import MBookLibrary
import SwiftUI

/// Настройки приложения — всё, что не про вид страницы: синхронизация и прочее
/// общее. Вид страницы настраивается в самой читалке.
public struct AppSettingsView: View {
    let sync: SyncController?
    let updates: UpdateCenter?
    @Environment(ExportController.self) private var export: ExportController?
    @Environment(KOSyncController.self) private var kosync: KOSyncController?
    /// Папка «Входящие» (ADR-058).
    @Environment(InboxFolderController.self) private var inboxFolder: InboxFolderController?
    /// Профиль одним файлом (ADR-074).
    @Environment(ProfileCenter.self) private var profile: ProfileCenter?
    /// Резервная копия одним файлом (ADR-095).
    @Environment(BackupCenter.self) private var backup: BackupCenter?
    /// Общая семейная полка (ADR-081).
    @Environment(FamilyShelfController.self) private var family: FamilyShelfController?
    /// Встроен в боковую панель iPad, а не открыт листом: закрывать нечего.
    var isEmbedded = false
    @Environment(\.dismiss) private var dismiss

    public init(sync: SyncController?, updates: UpdateCenter? = nil, isEmbedded: Bool = false) {
        self.sync = sync
        self.updates = updates
        self.isEmbedded = isEmbedded
    }

    public var body: some View {
        NavigationStack {
            Form {
                ReadingGoalSection()
                ReturnRecapSettingsSection()
                // Уснул под книгу — утром вернуться к месту (ADR-096).
                SleepSettingsSection()
                // Закладка на том, что звучит, и заметка голосом (ADR-117).
                VoiceMomentSettingsSection()
                RolePlaySettingsSection()
                // Читалка видит читателя: взгляд и расстояние через TrueDepth (ADR-103).
                GazeSettingsSection()
                SharingSettingsSection()
                Section("Подборка дня") { QuoteDigestSettingsSection(store: LibraryStore()) }
                Section {
                    DeadlineReminderSettings(store: LibraryStore())
                } header: {
                    Text("Дочитать к сроку")
                } footer: {
                    Text("Если у книги стоит срок, а сегодняшний план не выполнен.")
                }
                Section {
                    RealTimeReminderSettings(store: LibraryStore())
                } header: {
                    Text("Книга в реальном времени")
                } footer: {
                    Text("Когда приходят письма и записи книг, которые идут в реальном времени.")
                }
                // Офлайн-словари StarDict и Lingvo DSL (ADR-086).
                DictionarySettingsSection()
                if let sync { SyncSettingsSection(sync: sync) }
                if let profile { ProfileSettingsSection(center: profile) }
                if let backup { BackupSettingsSection(center: backup) }
                if let sync { StorageSettingsSection(sync: sync) }
                if let family { FamilyShelfSettingsSection(family: family) }
                // Пометки друзей на полях без спойлеров (ADR-098).
                BookClubSettingsSection(store: family?.store ?? LibraryStore())
                if let kosync { KOSyncSettingsSection(kosync: kosync) }
                if let updates { UpdatesSettingsSection(updates: updates) }
                if let updates { NewReleasesSettingsSection(center: updates.releases) }
                if let inboxFolder { InboxFolderSettingsSection(inbox: inboxFolder) }
                OCRSettingsSection()
                ComicMetadataSettingsSection()
                // DOI, arXiv, ссылки на источник (ADR-118).
                ScholarlySettingsSection()
                if let export { ExportSettingsSection(export: export) }
            }
            .formStyle(.grouped)
            .navigationTitle("Настройки")
            .inlineNavigationTitle()
            .toolbar {
                if !isEmbedded {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
                }
            }
        }
    }
}

/// Цель на день и Live Activity.
struct ReadingGoalSection: View {
    @State private var goal = WidgetPublisher.goalMinutes
    @State private var yearGoal = YearGoal.books
    #if os(iOS)
    @State private var liveActivity = ReadingActivityController.isEnabled
    #endif

    var body: some View {
        Section {
            Stepper(value: $goal, in: 5...180, step: 5) {
                LabeledContent("Цель на день", value: String(localized: "\(goal) мин"))
            }
            .onChange(of: goal) { _, value in WidgetPublisher.updateGoal(value) }
            Stepper(value: $yearGoal, in: 1...365) {
                LabeledContent("Цель на год", value: String(localized: "\(yearGoal) книг"))
            }
            .onChange(of: yearGoal) { _, value in YearGoal.books = value }
            // Уровень текста и новые слова на обложках книг на иностранном языке (ADR-087).
            BookDifficultyBadgeToggle()
            #if os(iOS)
            Toggle("Live Activity при чтении", isOn: $liveActivity)
                .onChange(of: liveActivity) { _, value in ReadingActivityController.isEnabled = value }
            #endif
        } header: {
            Text("Чтение")
        } footer: {
            #if os(iOS)
            Text("Цель видна в виджете «Продолжить чтение». Live Activity показывает книгу и время до конца главы на экране блокировки, пока книга открыта.")
            #else
            Text("Цель видна в статистике и виджетах iPhone.")
            #endif
        }
    }
}
