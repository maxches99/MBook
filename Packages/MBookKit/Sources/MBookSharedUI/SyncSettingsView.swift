import MBookSync
import SwiftUI
import UniformTypeIdentifiers

/// Раздел настроек «Синхронизация»: выбрать общую папку, включить, посмотреть,
/// как прошёл последний раз.
public struct SyncSettingsSection: View {
    @Bindable var sync: SyncController
    @State private var isPicking = false

    public init(sync: SyncController) {
        self.sync = sync
    }

    public var body: some View {
        Section {
            Toggle("Синхронизировать", isOn: Binding(get: { sync.isEnabled }, set: { value in
                if value, sync.folderName == nil { isPicking = true } else { sync.isEnabled = value }
            }))
            LabeledContent("Папка") {
                HStack {
                    Text(sync.folderName ?? String(localized: "Не выбрана")).foregroundStyle(.secondary)
                    Button(sync.folderName == nil ? String(localized: "Выбрать…") : String(localized: "Сменить…")) { isPicking = true }
                }
            }
            #if os(macOS)
            if sync.folderName == nil, let suggested = SyncController.suggestedFolder {
                Button("Использовать iCloud Drive / \(suggested.lastPathComponent)") {
                    try? FileManager.default.createDirectory(at: suggested, withIntermediateDirectories: true)
                    sync.chooseFolder(suggested)
                }
            }
            #endif
            if sync.isEnabled {
                Toggle("Переносить файлы книг", isOn: Binding(get: { sync.syncFiles }, set: { sync.syncFiles = $0 }))
                HStack {
                    statusLabel
                    Spacer()
                    Button("Сейчас") { sync.syncNow() }
                        .disabled(sync.status == .syncing)
                }
            }
        } header: {
            Text("Синхронизация")
        } footer: {
            Text("Место чтения, закладки и цитаты переносятся между устройствами через общую папку — например, «MBook Sync» в iCloud Drive. Выберите одну и ту же папку на iPhone, iPad и Mac. Переносятся и оценки, отметка «прочитано», коллекции, а ещё профиль: каталоги OPDS (без паролей), источники по правилам, подписки, пресеты оформления и места в комиксах из каталогов. Файлы книг — если включить: тогда книга, добавленная на одном устройстве, появится на остальных (место в iCloud Drive они тоже займут). Это устройство подписано как «\(sync.deviceName)».")
        }
        .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { sync.chooseFolder(url) }
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch sync.status {
        case .syncing:
            Label("Синхронизирую…", systemImage: "arrow.triangle.2.circlepath")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .idle, .off:
            if let last = sync.lastSync {
                let updated = sync.lastReport?.updated ?? 0
                Label("\(last.formatted(date: .omitted, time: .shortened)) · \(updated > 0 ? "обновлено книг: \(updated)" : "всё сходится")",
                      systemImage: "checkmark.icloud")
                    .foregroundStyle(.secondary)
            } else {
                Text("Ещё не синхронизировалось").foregroundStyle(.secondary)
            }
        }
    }
}
