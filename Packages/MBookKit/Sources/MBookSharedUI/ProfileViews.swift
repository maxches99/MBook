import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookSync
import MBookTypeset
import MBookUpdates
import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Файл профиля — `.mbookprofile` (ADR-074). Объявлен в Info.plist приложений
    /// iOS и Mac как экспортируемый тип.
    public static let mbookProfile = UTType(exportedAs: ProfileArchive.typeIdentifier)
}

extension Notification.Name {
    /// Приложению отдали файл `.mbookprofile` (из «Файлов», AirDrop, Finder): userInfo["url"] — URL.
    public static let profileFileReceived = Notification.Name("MBookProfileFileReceived")
}

extension ProfileStores {
    /// Хранилища профиля приложения — те же экземпляры, что у экранов: каталоги — у
    /// загрузок, подписки, ленты, наборы правил и серии — у центра обновлений,
    /// прочитанные главы — у `ChapterReadCenter`.
    @MainActor
    public static func app(store: LibraryStore, catalogStore: CatalogStore, updates: UpdateCenter) -> ProfileStores {
        ProfileStores(
            library: store, catalogs: catalogStore, ruleSources: updates.ruleSources,
            subscriptions: updates.feeds, marks: updates.marks, articleFeeds: updates.articleFeeds.service.feeds,
            presets: .shared, places: .shared, ruleSubscriptions: updates.ruleSubscriptionStore,
            seriesSubscriptions: updates.seriesStore, chapterReads: ChapterReadCenter.shared.store,
            digestURL: QuoteDigestService.historyURL
        )
    }
}

public enum ProfileFile {
    /// Файл профиля среди того, что открыли или перетащили: его — не на полку, а в слияние.
    public static func isProfile(_ url: URL) -> Bool { ProfileArchive.isProfile(url) }

    public static func receive(_ url: URL) {
        NotificationCenter.default.post(name: .profileFileReceived, object: nil, userInfo: ["url": url])
    }
}

/// Профиль одним файлом (ADR-074): выгрузить для «Поделиться» и «Сохранить в Файлы»,
/// принять открытый файл и показать, что добавилось.
@MainActor
@Observable
public final class ProfileCenter {
    public let stores: ProfileStores
    public let device: SyncDevice
    public private(set) var isWorking = false
    /// Сводка после импорта — показать.
    public var report: String?
    public var errorMessage: String?
    @ObservationIgnored private var observer: NSObjectProtocol?

    public init(stores: ProfileStores, device: SyncDevice) {
        self.stores = stores
        self.device = device
        observer = NotificationCenter.default.addObserver(forName: .profileFileReceived, object: nil, queue: .main) { [weak self] note in
            guard let url = note.userInfo?["url"] as? URL else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.importFile(url) }
            }
        }
    }

    public var isPresenting: Bool { report != nil || errorMessage != nil }

    public func exportFile() async throws -> URL {
        try await ProfileArchive.export(stores, device: device)
    }

    public func importFile(_ url: URL) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let summary = try await ProfileArchive.importFile(url, into: stores, device: device)
            NotificationCenter.default.post(name: .profileDidSync, object: nil)
            if summary.changed { NotificationCenter.default.post(name: .wishlistChanged, object: nil) }
            let lines = summary.lines
            report = lines.isEmpty
                ? String(localized: "Нового в файле нет: всё это уже есть на этом устройстве.")
                : String(localized: "Добавлено:") + "\n" + lines.joined(separator: "\n")
        } catch {
            errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)"
        }
    }
}

/// Файл профиля строится, когда его действительно берут, а не при показе кнопки.
public struct ProfileFileItem: Transferable, Sendable {
    let stores: ProfileStores
    let device: SyncDevice

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mbookProfile) { item in
            SentTransferredFile(try await ProfileArchive.export(item.stores, device: item.device))
        }
    }
}

/// Раздел настроек «Профиль»: выгрузить в файл, слить с файлом.
public struct ProfileSettingsSection: View {
    let center: ProfileCenter
    @State private var isPicking = false

    public init(center: ProfileCenter) {
        self.center = center
    }

    public var body: some View {
        Section {
            ShareLink(
                item: ProfileFileItem(stores: center.stores, device: center.device),
                preview: SharePreview(String(localized: "Профиль MBook"))
            ) {
                Label("Сохранить профиль в файл", systemImage: "square.and.arrow.up")
            }
            Button {
                isPicking = true
            } label: {
                if center.isWorking {
                    Label("Добавляю из файла…", systemImage: "hourglass")
                } else {
                    Label("Добавить из файла профиля…", systemImage: "square.and.arrow.down")
                }
            }
            .disabled(center.isWorking)
        } header: {
            Text("Профиль")
        } footer: {
            Text("Каталоги OPDS, источники по правилам, подписки и ленты, «Хочу прочитать», словарик, пресеты оформления и места в комиксах из каталогов — одним файлом .mbookprofile: резервная копия или перенос без iCloud. Пароли каталогов и cookies сайтов в файл не попадают. Файл не заменяет ваше, а добавляется к нему: удалённое здесь не вернётся. С включённой синхронизацией профиль и так переносится через ту же папку.")
        }
        .fileImporter(isPresented: $isPicking, allowedContentTypes: [.mbookProfile, .json]) { result in
            if case .success(let url) = result { Task { await center.importFile(url) } }
        }
    }
}

extension View {
    /// Сводка после импорта файла профиля — на полке, куда файл пришёл.
    public func profileImportReport(_ center: ProfileCenter?) -> some View {
        modifier(ProfileImportReport(center: center))
    }
}

private struct ProfileImportReport: ViewModifier {
    let center: ProfileCenter?

    func body(content: Content) -> some View {
        content
            .alert(
                "Профиль",
                isPresented: Binding(get: { center?.report != nil }, set: { if !$0 { center?.report = nil } })
            ) {
                Button("Хорошо", role: .cancel) {}
            } message: {
                Text(center?.report ?? "")
            }
            .alert(
                "Не получилось",
                isPresented: Binding(get: { center?.errorMessage != nil }, set: { if !$0 { center?.errorMessage = nil } })
            ) {
                Button("Ладно", role: .cancel) {}
            } message: {
                Text(center?.errorMessage ?? "")
            }
    }
}

// MARK: - Пресеты оформления

/// Пресеты в настройках читалки: сохранить текущее оформление под именем, применить,
/// удалить. Общие для iPhone, iPad и Mac и синхронизируются профилем.
public struct ReaderPresetsSection: View {
    @Binding var settings: ReaderSettings
    let store: ReaderPresetStore
    @State private var presets: [ReaderPreset] = []
    @State private var newName: String?

    public init(settings: Binding<ReaderSettings>, store: ReaderPresetStore = .shared) {
        _settings = settings
        self.store = store
    }

    public var body: some View {
        Section {
            ForEach(presets) { preset in
                Button {
                    settings = settings.applying(preset.settings)
                } label: {
                    HStack {
                        Label(preset.name, systemImage: "paintpalette")
                        Spacer()
                        if settings.applying(preset.settings) == settings {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                .accessibilityLabel("Применён")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        Task { await save(ReaderPreset(id: preset.id, name: preset.name, settings: settings)) }
                    } label: { Label("Заменить текущими", systemImage: "arrow.triangle.2.circlepath") }
                    Button(role: .destructive) {
                        Task { await delete(preset) }
                    } label: { Label("Удалить", systemImage: "trash") }
                }
                .swipeActions {
                    Button(role: .destructive) { Task { await delete(preset) } } label: { Label("Удалить", systemImage: "trash") }
                }
            }
            Button {
                newName = ""
            } label: {
                Label("Сохранить текущее как пресет…", systemImage: "plus")
            }
        } header: {
            Text("Пресеты")
        } footer: {
            Text("Шрифт, кегль, поля, абзацы и темы под именем. Листание и зоны касаний пресет не меняет.")
        }
        .alert("Новый пресет", isPresented: Binding(get: { newName != nil }, set: { if !$0 { newName = nil } })) {
            TextField("Название", text: Binding(get: { newName ?? "" }, set: { newName = $0 }))
            Button("Отмена", role: .cancel) { newName = nil }
            Button("Сохранить") {
                let name = (newName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                newName = nil
                guard !name.isEmpty else { return }
                Task { await save(ReaderPreset(name: name, settings: settings)) }
            }
        }
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .profileDidSync)) { _ in Task { await reload() } }
    }

    private func reload() async {
        presets = await store.presets()
    }

    private func save(_ preset: ReaderPreset) async {
        try? await store.save(preset)
        await reload()
    }

    private func delete(_ preset: ReaderPreset) async {
        try? await store.delete(preset.id)
        await reload()
    }
}
