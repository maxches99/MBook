import MBookExport
import SwiftUI
import UniformTypeIdentifiers

/// «Настройки → Экспорт заметок»: Obsidian и Notion.
public struct ExportSettingsSection: View {
    @Bindable var export: ExportController
    @State private var isPicking = false
    @State private var token = ""

    public init(export: ExportController) {
        self.export = export
    }

    public var body: some View {
        Section {
            LabeledContent("Хранилище Obsidian") {
                HStack {
                    Text(export.obsidianFolderName ?? String(localized: "Не выбрано")).foregroundStyle(.secondary)
                    Button(export.obsidianFolderName == nil ? String(localized: "Выбрать…") : String(localized: "Сменить…")) { isPicking = true }
                }
            }
            Toggle("Сохранять при закрытии книги", isOn: $export.obsidianAuto)
                .disabled(!export.isObsidianReady)
        } header: {
            Text("Obsidian")
        } footer: {
            Text("Выберите папку в хранилище — например, «Книги». Для каждой книги там будет заметка с цитатами по главам и свойствами: автор, серия, оценка.")
        }
        .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { export.chooseObsidianFolder(url) }
        }

        Section {
            SecureField(export.hasNotionToken ? String(localized: "Токен сохранён — вставьте новый, чтобы заменить") : String(localized: "Токен интеграции (secret_…)"), text: $token)
                .onSubmit { saveToken() }
            if !token.isEmpty { Button("Сохранить токен", action: saveToken) }
            if export.hasNotionToken, token.isEmpty {
                Button("Удалить токен", role: .destructive) { export.setNotionToken("") }
            }
            TextField("Ссылка на страницу, куда класть книги", text: $export.notionParent)
                .urlKeyboard()
                .autocorrectionDisabled()
            Toggle("Обновлять при закрытии книги", isOn: $export.notionAuto)
                .disabled(!export.isNotionReady)
        } header: {
            Text("Notion")
        } footer: {
            Text("Создайте внутреннюю интеграцию на notion.so/my-integrations, вставьте её токен и подключите интеграцию к странице (⋯ → «Подключения»). Токен хранится в Связке ключей только на этом устройстве.")
        }
        if let message = export.lastMessage {
            Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func saveToken() {
        export.setNotionToken(token)
        token = ""
    }
}
