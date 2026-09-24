import SwiftUI

/// Настройки приложения — всё, что не про вид страницы: синхронизация и прочее
/// общее. Вид страницы настраивается в самой читалке.
public struct AppSettingsView: View {
    let sync: SyncController?
    let updates: UpdateCenter?
    @Environment(ExportController.self) private var export: ExportController?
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
                if let sync { SyncSettingsSection(sync: sync) }
                if let updates { UpdatesSettingsSection(updates: updates) }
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
