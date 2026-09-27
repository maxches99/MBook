import MBookSync
import SwiftUI

/// «Настройки → KOReader»: сервер kosync, вход или регистрация, автосинхронизация.
public struct KOSyncSettingsSection: View {
    @Bindable var kosync: KOSyncController
    @State private var username = ""
    @State private var password = ""

    public init(kosync: KOSyncController) {
        self.kosync = kosync
    }

    public var body: some View {
        Section {
            TextField("Сервер", text: $kosync.server, prompt: Text(verbatim: KOSyncController.publicServer))
                .urlKeyboard()
                .autocorrectionDisabled()
            if kosync.server.isEmpty {
                Button("Использовать sync.koreader.rocks") { kosync.server = KOSyncController.publicServer }
            }
            if kosync.isLoggedIn {
                LabeledContent("Вход", value: kosync.username)
                Toggle("Отправлять и забирать место чтения", isOn: $kosync.autoSync)
                Picker("Как опознавать книги", selection: $kosync.method) {
                    Text("По содержимому (Binary)").tag(KOReaderDigest.Method.binary)
                    Text("По имени файла (Filename)").tag(KOReaderDigest.Method.fileName)
                }
                HStack {
                    Button("Проверить вход") { Task { await kosync.check() } }
                    Spacer()
                    Button("Выйти", role: .destructive) { kosync.logout() }
                }
                // Две кнопки в строке формы: без этого на iPhone тап жмёт обе.
                .buttonStyle(.borderless)
            } else {
                TextField("Логин", text: $username)
                    .urlKeyboard()
                    .autocorrectionDisabled()
                SecureField("Пароль", text: $password)
                HStack {
                    Button("Войти") { Task { await kosync.login(username: username, password: password); clearIfDone() } }
                    Spacer()
                    Button("Зарегистрироваться") { Task { await kosync.register(username: username, password: password); clearIfDone() } }
                }
                .buttonStyle(.borderless)
                .disabled(kosync.server.isEmpty || username.isEmpty || password.isEmpty || kosync.status == .working)
            }
            statusLabel
        } header: {
            Text("KOReader")
        } footer: {
            Text("Место чтения переносится между MBook и KOReader на Kindle, Kobo или PocketBook через сервер синхронизации KOReader — публичный или свой. В KOReader включите «Синхронизация прогресса» с тем же сервером и логином и тем же способом опознавания книг; файл книги должен быть тем же самым. Пароль не хранится — только его MD5 в Связке ключей, как у KOReader.")
        }
    }

    private func clearIfDone() {
        if kosync.isLoggedIn { password = "" }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch kosync.status {
        case .idle: EmptyView()
        case .working: Label("Связываюсь с сервером…", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
        case .done(let message): Label(message, systemImage: "checkmark.circle").foregroundStyle(.secondary)
        case .failed(let message): Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }
}
