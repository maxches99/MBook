import MBookLibrary
import SwiftUI

/// «Настройки → Сведения о комиксах» (ADR-092): токен Metron (или имя и пароль),
/// ключ ComicVine и запись ComicInfo.xml в CBZ. Секреты — в Связке ключей только
/// на этом устройстве, в профиль и синхронизацию не идут.
public struct ComicMetadataSettingsSection: View {
    @State private var stored = ComicCredentials.stored()
    @State private var metronToken = ""
    @State private var metronUser = ComicCredentials.stored().metronUser ?? ""
    @State private var metronPassword = ""
    @State private var comicVineKey = ""
    @State private var writesComicInfo = ComicMetadataSettings.writesComicInfo

    public init() {}

    public var body: some View {
        Section {
            SecureField(MetadataMerge.nonEmpty(stored.metronToken) != nil
                ? String(localized: "Токен сохранён — вставьте новый, чтобы заменить") : String(localized: "API-токен Metron"),
                text: $metronToken)
                .onSubmit { save(metronToken, .metronToken) }
            if !metronToken.isEmpty { Button("Сохранить токен") { save(metronToken, .metronToken) } }
            TextField("Имя пользователя (вместо токена)", text: $metronUser)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit { saveLogin() }
            SecureField(MetadataMerge.nonEmpty(stored.metronPassword) != nil ? String(localized: "Пароль сохранён") : String(localized: "Пароль"),
                        text: $metronPassword)
                .onSubmit { saveLogin() }
            if !metronPassword.isEmpty { Button("Сохранить имя и пароль", action: saveLogin) }
            if stored.hasMetron, metronToken.isEmpty, metronPassword.isEmpty {
                Button("Удалить токен и пароль Metron", role: .destructive) {
                    for account in [ComicCredentials.Account.metronToken, .metronUser, .metronPassword] { ComicCredentials.save(nil, for: account) }
                    reload()
                }
            }
        } header: {
            Text("Metron")
        } footer: {
            Text("Открытая база западных комиксов: выпуски, серии по порядку, сценаристы и художники. Токен — на metron.cloud в профиле; у старых учётных записей можно войти по имени и паролю. Metron пускает 20 запросов в минуту — MBook ходит реже.")
        }

        Section {
            SecureField(stored.hasComicVine ? String(localized: "Ключ сохранён — вставьте новый, чтобы заменить") : String(localized: "API-ключ ComicVine"),
                        text: $comicVineKey)
                .onSubmit { save(comicVineKey, .comicVineKey) }
            if !comicVineKey.isEmpty { Button("Сохранить ключ") { save(comicVineKey, .comicVineKey) } }
            if stored.hasComicVine, comicVineKey.isEmpty {
                Button("Удалить ключ", role: .destructive) { save(nil, .comicVineKey) }
            }
        } header: {
            Text("ComicVine")
        } footer: {
            Text("Ключ — на comicvine.gamespot.com/api после входа. ComicVine разрешает 200 запросов в час к каждому разделу; MBook считает их сам и останавливается раньше, чем ключ заблокируют. Манге ключи не нужны: MangaUpdates и AniList открыты.")
        }

        Section {
            Toggle("Записывать сведения в ComicInfo.xml", isOn: $writesComicInfo)
                .onChange(of: writesComicInfo) { _, value in ComicMetadataSettings.writesComicInfo = value }
        } header: {
            Text("Файлы комиксов")
        } footer: {
            Text("Принятые сведения запишутся и внутрь файла — их увидят Komga, Kavita и другие читалки. Только CBZ: страницы копируются как есть, меняется один ComicInfo.xml. CBR и CB7 не трогаем — RAR закрытый формат, а 7z пришлось бы перепаковывать целиком.")
        }
    }

    private func save(_ value: String?, _ account: ComicCredentials.Account) {
        ComicCredentials.save(value, for: account)
        reload()
    }

    private func saveLogin() {
        guard !metronUser.trimmingCharacters(in: .whitespaces).isEmpty, !metronPassword.isEmpty else { return }
        ComicCredentials.save(metronUser, for: .metronUser)
        ComicCredentials.save(metronPassword, for: .metronPassword)
        reload()
    }

    private func reload() {
        stored = ComicCredentials.stored()
        metronToken = ""
        metronPassword = ""
        comicVineKey = ""
        metronUser = stored.metronUser ?? ""
    }
}
