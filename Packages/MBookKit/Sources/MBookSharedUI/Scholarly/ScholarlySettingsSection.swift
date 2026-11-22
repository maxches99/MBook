import MBookLibrary
import SwiftUI

/// «Настройки → Научный режим» (ADR-118): формат ссылки по умолчанию, адрес для Unpaywall
/// и подписи запросов. Адрес — только на этом устройстве, в профиль и синхронизацию не идёт.
public struct ScholarlySettingsSection: View {
    @State private var settings = ScholarlySettings.load()

    public init() {}

    public var body: some View {
        Section {
            Picker("Ссылка на источник", selection: $settings.style) {
                ForEach(CitationStyle.allCases) { Text($0.title).tag($0) }
            }
            Picker("Статьи arXiv", selection: $settings.arxivFormat) {
                ForEach(ArXivFormat.allCases) { Text($0.title).tag($0) }
            }
            TextField("E-mail для научных сервисов", text: $settings.email)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                #endif
            Toggle("Искать открытые версии статей (Unpaywall)", isOn: $settings.usesUnpaywall)
                .disabled(settings.validEmail == nil)
            Toggle("Подписывать запросы этим адресом", isOn: $settings.signsRequests)
                .disabled(settings.validEmail == nil)
        } header: {
            Text("Научный режим")
        } footer: {
            Text("«Скопировать с источником» ставит ссылку в этом формате. Статью можно добавить по DOI или номеру arXiv в «Книге по ссылке»: сведения дают Crossref и arXiv. Статья arXiv ложится книгой из HTML-версии: формулы, сноски, нажимаемые ссылки на литературу, текст под размер экрана; нет HTML-версии — PDF. Для DOI открытую версию ищет Unpaywall — ему без адреса почты нельзя, поэтому он выключен, пока вы его не включите. Подпись запросов адресом Crossref и arXiv просят, чтобы связаться при сбоях; без неё запросы анонимные.")
        }
        .onChange(of: settings) { _, new in
            var value = new
            if value.validEmail == nil {
                value.usesUnpaywall = false
                value.signsRequests = false
            }
            value.save()
        }
    }
}
