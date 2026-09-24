import SwiftUI

/// Настройки приложения — всё, что не про вид страницы: синхронизация и прочее
/// общее. Вид страницы настраивается в самой читалке.
public struct AppSettingsView: View {
    let sync: SyncController?
    /// Встроен в боковую панель iPad, а не открыт листом: закрывать нечего.
    var isEmbedded = false
    @Environment(\.dismiss) private var dismiss

    public init(sync: SyncController?, isEmbedded: Bool = false) {
        self.sync = sync
        self.isEmbedded = isEmbedded
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let sync { SyncSettingsSection(sync: sync) }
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
