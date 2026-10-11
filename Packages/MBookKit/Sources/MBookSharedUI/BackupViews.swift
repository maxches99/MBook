import Foundation
import MBookLibrary
import MBookSync
import MBookTypeset
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

extension UTType {
    /// Резервная копия — `.mbookbackup` (ADR-095). Объявлена в Info.plist приложений
    /// iOS и Mac как экспортируемый тип.
    public static let mbookBackup = UTType(exportedAs: BackupArchive.typeIdentifier)
}

extension Notification.Name {
    /// Приложению отдали файл `.mbookbackup`: userInfo["url"] — URL.
    public static let backupFileReceived = Notification.Name("MBookBackupFileReceived")
}

extension MBookFileType {
    /// Резервная копия: экран восстановления. Строки карточки «Поделиться» нет —
    /// копия бывает в гигабайты, и расширение её не читает.
    public static let backup = MBookFileType(
        typeIdentifier: BackupArchive.typeIdentifier, fileExtension: BackupArchive.fileExtension, shareSummary: nil,
        receive: { url in
            let url = BackupCenter.keepReceived(url)
            NotificationCenter.default.post(name: .backupFileReceived, object: nil, userInfo: ["url": url])
        }
    )
}

public enum BackupRestoreMode: String, CaseIterable, Identifiable, Sendable {
    case merge
    case replace

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .merge: String(localized: "Объединить")
        case .replace: String(localized: "Заменить всё")
        }
    }
}

/// Резервная копия одним файлом (ADR-095): сделать, открыть присланную, восстановить
/// (объединить или заменить всё), автокопии раз в неделю в выбранную папку.
@MainActor
@Observable
public final class BackupCenter {
    public let library: LibraryStore
    public let profile: ProfileStores
    public let device: SyncDevice
    @ObservationIgnored private let sync: SyncController?
    @ObservationIgnored private let defaults: UserDefaults

    // MARK: Восстановление

    /// Открытая копия, ждёт решения.
    public private(set) var file: BackupFile?
    public private(set) var preview: BackupPreview?
    public private(set) var isOpening = false
    /// Идёт восстановление: доля и что делается.
    public private(set) var progress: Double?
    /// Готово — строки сводки.
    public var result: [String]?
    public var errorMessage: String?
    /// Экран настроек копии на виду — восстановление показывается в нём, а не на полке.
    public var settingsVisible = false
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var accessed: URL?
    @ObservationIgnored private var temporary: URL?
    @ObservationIgnored private var observer: NSObjectProtocol?

    // MARK: Создание

    public private(set) var isCreating = false
    public private(set) var createProgress: Double?
    /// Последняя сделанная вручную копия — отдать «Поделиться» или в «Файлы».
    public var created: URL?

    // MARK: Автокопии

    public var autoEnabled: Bool {
        didSet { defaults.set(autoEnabled, forKey: Keys.auto) }
    }
    public var autoIncludesBooks: Bool {
        didSet { defaults.set(autoIncludesBooks, forKey: Keys.withBooks) }
    }
    public var keepCount: Int {
        didSet { defaults.set(keepCount, forKey: Keys.keep) }
    }
    public private(set) var folderName: String?
    public private(set) var lastAuto: Date?
    public private(set) var lastAutoError: String?
    public private(set) var isAutoRunning = false

    private enum Keys {
        static let auto = "backup.auto"
        static let withBooks = "backup.withBooks"
        static let keep = "backup.keep"
        static let folder = "backup.folderBookmark"
        static let folderName = "backup.folderName"
        static let last = "backup.lastAuto"
    }

    static let interval: TimeInterval = 7 * 86_400

    public init(library: LibraryStore, profile: ProfileStores, device: SyncDevice, sync: SyncController?, defaults: UserDefaults = .standard) {
        self.library = library
        self.profile = profile
        self.device = device
        self.sync = sync
        self.defaults = defaults
        autoEnabled = defaults.bool(forKey: Keys.auto)
        autoIncludesBooks = defaults.bool(forKey: Keys.withBooks)
        keepCount = defaults.object(forKey: Keys.keep) as? Int ?? 5
        folderName = defaults.data(forKey: Keys.folder) == nil ? nil : defaults.string(forKey: Keys.folderName)
        lastAuto = defaults.object(forKey: Keys.last) as? Date
        observer = NotificationCenter.default.addObserver(forName: .backupFileReceived, object: nil, queue: .main) { [weak self] note in
            guard let url = note.userInfo?["url"] as? URL else { return }
            MainActor.assumeIsolated { self?.open(url) }
        }
    }

    public static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    /// Файл из входящих «Поделиться» убирается, как только приём вернулся, — его клон
    /// (на том же томе — мгновенно) уходит во временную папку. Остальное читается на месте.
    nonisolated static func keepReceived(_ url: URL) -> URL {
        guard let inbox = SharedInbox.directory?.resolvingSymlinksInPath().path,
              url.resolvingSymlinksInPath().path.hasPrefix(inbox) else { return url }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)", isDirectory: true)
        let copy = directory.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        } catch {
            return url
        }
    }

    public var isPresenting: Bool { file != nil || isOpening || errorMessage != nil || result != nil }
    public var isWorking: Bool { progress != nil }

    // MARK: - Открыть

    public func open(_ url: URL) {
        guard !isWorking else { return }
        close()
        if temporaryRoot(of: url) { temporary = url.deletingLastPathComponent() }
        if url.startAccessingSecurityScopedResource() { accessed = url }
        isOpening = true
        let library = library, profile = profile
        work = Task {
            let opened = await Task.detached { () -> Result<(BackupFile, BackupPreview), Error> in
                do {
                    let file = try BackupFile.open(url)
                    return .success((file, await BackupRestore.preview(file, library: library, profile: profile)))
                } catch {
                    return .failure(error)
                }
            }.value
            isOpening = false
            switch opened {
            case .success(let (file, preview)):
                self.file = file
                self.preview = preview
            case .failure(let error):
                errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)"
                releaseFile()
            }
        }
    }

    private func temporaryRoot(of url: URL) -> Bool {
        url.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
            && url.deletingLastPathComponent().lastPathComponent.hasPrefix("backup-")
    }

    // MARK: - Восстановить

    public func restore(_ mode: BackupRestoreMode) {
        guard let file, !isWorking else { return }
        progress = 0
        sync?.stopPeriodic()
        let library = library, profile = profile, device = device
        let relay = ProgressRelay { [weak self] value in self?.progress = value }
        work = Task {
            let outcome = await Task.detached { () -> Result<BackupRestoreReport, Error> in
                do {
                    switch mode {
                    case .merge:
                        return .success(try await BackupRestore.merge(from: file, library: library, profile: profile, device: device,
                                                                      progress: relay.report))
                    case .replace:
                        return .success(try await BackupRestore.replaceAll(from: file, library: library, profile: profile,
                                                                           progress: relay.report))
                    }
                } catch {
                    return .failure(error)
                }
            }.value
            progress = nil
            switch outcome {
            case .success(let report):
                if mode == .replace, let settings = report.settings, let domain = Bundle.main.bundleIdentifier,
                   let values = try? PropertyListSerialization.propertyList(from: settings, format: nil) as? [String: Any] {
                    BackupSettings.replace(in: defaults, domain: domain, with: values)
                }
                FontLibrary.shared.reloadInstalled()
                for name: Notification.Name in [.libraryDidRestore, .profileDidSync, .wishlistChanged, .libraryDuplicatesResolved] {
                    NotificationCenter.default.post(name: name, object: nil)
                }
                result = report.lines.isEmpty ? [String(localized: "Нового в копии нет: всё это уже есть на этом устройстве.")] : report.lines
                self.file = nil
                preview = nil
                releaseFile()
            case .failure(let error) where error is CancellationError:
                errorMessage = String(localized: "Восстановление отменено. Всё осталось как было.")
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
            sync?.startPeriodic()
        }
    }

    /// Отменить — до подмены папок восстановление прерывается без следа; слияние откатывается.
    public func cancel() {
        work?.cancel()
    }

    /// Закрыть экран восстановления.
    public func close() {
        guard !isWorking else { return }
        work?.cancel()
        work = nil
        file = nil
        preview = nil
        result = nil
        errorMessage = nil
        isOpening = false
        releaseFile()
    }

    private func releaseFile() {
        accessed?.stopAccessingSecurityScopedResource()
        accessed = nil
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
        temporary = nil
    }

    // MARK: - Создать

    /// Копия во временной папке — потом «Поделиться» или «Сохранить в Файлы».
    public func create(includesBooks: Bool) {
        guard !isCreating else { return }
        isCreating = true
        createProgress = 0
        created = nil
        let relay = ProgressRelay { [weak self] value in self?.createProgress = value }
        Task {
            do {
                created = try await makeBackup(in: FileManager.default.temporaryDirectory
                    .appendingPathComponent("backup-out-\(UUID().uuidString)", isDirectory: true),
                    includesBooks: includesBooks, progress: relay.report)
            } catch {
                errorMessage = error.localizedDescription
            }
            isCreating = false
            createProgress = nil
        }
    }

    private func makeBackup(in directory: URL, includesBooks: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let url = directory.appendingPathComponent(BackupWriter.fileName())
        let options = BackupOptions(
            includesBooks: includesBooks, appVersion: Self.appVersion, device: device,
            settings: Bundle.main.bundleIdentifier.flatMap { BackupSettings.archive(defaults, domain: $0) }
        )
        let library = library, profile = profile
        #if os(iOS)
        let background = UIApplication.shared.beginBackgroundTask(withName: "MBook backup")
        defer { UIApplication.shared.endBackgroundTask(background) }
        #endif
        try await Task.detached {
            try await BackupWriter.create(at: url, library: library, profile: profile, options: options, progress: progress)
        }.value
        return url
    }

    // MARK: - Автокопии

    public func chooseFolder(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = []
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        guard let data = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            lastAutoError = String(localized: "Не удалось запомнить папку — выберите её ещё раз.")
            return
        }
        defaults.set(data, forKey: Keys.folder)
        defaults.set(url.lastPathComponent, forKey: Keys.folderName)
        folderName = url.lastPathComponent
        lastAutoError = nil
    }

    private func resolveFolder() -> URL? {
        guard let data = defaults.data(forKey: Keys.folder) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale, let fresh = try? url.bookmarkData() { defaults.set(fresh, forKey: Keys.folder) }
        return url
    }

    /// Приложение на экране — не пора ли сделать автокопию.
    public func checkIfDue(now: Date = Date()) {
        guard autoEnabled, folderName != nil, !isAutoRunning else { return }
        if let lastAuto, now.timeIntervalSince(lastAuto) < Self.interval { return }
        Task { await runAutoBackup() }
    }

    /// Копия в выбранную папку сейчас; старые сверх «хранить последние» — прочь.
    public func runAutoBackup() async {
        guard !isAutoRunning, let folder = resolveFolder() else {
            if resolveFolder() == nil { lastAutoError = String(localized: "Папка недоступна — выберите её заново.") }
            return
        }
        isAutoRunning = true
        defer { isAutoRunning = false }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("backup-auto-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            let made = try await makeBackup(in: staging, includesBooks: autoIncludesBooks, progress: { _ in })
            let keep = keepCount
            try await Task.detached {
                let accessed = folder.startAccessingSecurityScopedResource()
                defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
                let target = folder.appendingPathComponent(made.lastPathComponent)
                var coordination: NSError?
                var moveError: Error?
                NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordination) { url in
                    do {
                        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                        try FileManager.default.moveItem(at: made, to: url)
                    } catch {
                        moveError = error
                    }
                }
                if let coordination { throw coordination }
                if let moveError { throw moveError }
                BackupWriter.prune(in: folder, keep: keep)
            }.value
            let now = Date()
            lastAuto = now
            defaults.set(now, forKey: Keys.last)
            lastAutoError = nil
        } catch {
            lastAutoError = error.localizedDescription
        }
    }
}

/// Доля готовности из фоновой задачи — на главный поток, не чаще чем раз в полпроцента.
final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1.0
    private let update: @MainActor (Double) -> Void

    init(_ update: @escaping @MainActor (Double) -> Void) {
        self.update = update
    }

    var report: @Sendable (Double) -> Void {
        { [self] value in
            let send = lock.withLock { () -> Bool in
                guard value >= 1 || value - last >= 0.005 else { return false }
                last = value
                return true
            }
            guard send else { return }
            let update = update
            Task { @MainActor in update(value) }
        }
    }
}

// MARK: - Настройки

/// Строка в настройках: «Резервная копия» — по нажатию экран копии.
public struct BackupSettingsSection: View {
    let center: BackupCenter

    public init(center: BackupCenter) {
        self.center = center
    }

    public var body: some View {
        Section {
            NavigationLink {
                BackupSettingsView(center: center)
            } label: {
                LabeledContent("Резервная копия") {
                    if let last = center.lastAuto {
                        Text(last, format: .relative(presentation: .named))
                    }
                }
            }
        }
    }
}

/// Экран копии: сделать, восстановить, автокопии.
public struct BackupSettingsView: View {
    @Bindable var center: BackupCenter
    @State private var includesBooks = true
    @State private var picking: Picking?
    @State private var isMoving = false

    private enum Picking {
        case backup
        case folder
    }

    public init(center: BackupCenter) {
        self.center = center
    }

    public var body: some View {
        Form {
            Section {
                Toggle("С файлами книг", isOn: $includesBooks)
                if let progress = center.createProgress {
                    ProgressView(value: progress) { Text("Делаю копию…") }
                } else {
                    Button {
                        center.create(includesBooks: includesBooks)
                    } label: {
                        Label("Сделать резервную копию", systemImage: "archivebox")
                    }
                }
                if let created = center.created {
                    ShareLink(item: created) {
                        Label("Отправить копию…", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        isMoving = true
                    } label: {
                        Label("Сохранить в Файлы…", systemImage: "folder")
                    }
                }
            } header: {
                Text("Сделать")
            } footer: {
                Text("Один файл .mbookbackup: полка и правки книг, место чтения, закладки, цитаты с тегами, заметки и рукописные пометки, словарик с повторениями, статистика, оценки и отзывы, коллекции и умные полки, «Хочу прочитать», каталоги OPDS, источники, подписки, ленты, пресеты, настройки читалки, свои шрифты и обложки. «Без файлов книг» — только данные: копия маленькая, а книга вернётся, когда добавите тот же файл. Кэши (вёрстка, поиск, переводы, распознанный текст) не входят — приложение пересоберёт их само.")
            }

            Section {
                Button {
                    picking = .backup
                } label: {
                    Label("Восстановить из копии…", systemImage: "arrow.counterclockwise")
                }
                .disabled(center.isWorking)
            } header: {
                Text("Восстановить")
            } footer: {
                Text("Пароли каталогов, токен Notion, вход в KOReader и доступ к выбранным папкам (синхронизация, «Входящие», общая полка, Obsidian) в копию не входят: они хранятся в Связке ключей или выданы этому устройству. После восстановления каталог с логином покажет «Нужен пароль», остальное — выберите или введите заново в настройках.")
            }

            Section {
                Toggle("Раз в неделю", isOn: $center.autoEnabled)
                Button {
                    picking = .folder
                } label: {
                    LabeledContent("Папка") {
                        Text(center.folderName ?? String(localized: "Выбрать…"))
                    }
                }
                Stepper(value: $center.keepCount, in: 1...30) {
                    LabeledContent("Хранить последние", value: "\(center.keepCount)")
                }
                Toggle("С файлами книг", isOn: $center.autoIncludesBooks)
                if center.isAutoRunning {
                    ProgressView { Text("Делаю копию…") }
                } else if center.folderName != nil {
                    Button("Сделать копию сейчас") { Task { await center.runAutoBackup() } }
                }
                if let last = center.lastAuto {
                    LabeledContent("Последняя", value: last.formatted(date: .abbreviated, time: .shortened))
                }
                if let error = center.lastAutoError {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
            } header: {
                Text("Автоматически")
            } footer: {
                #if os(iOS)
                Text("Копия делается, когда MBook открыт и прошла неделя с прошлой. Папка — в «Файлах»: iCloud Drive, «На iPhone» или другая. Старые копии сверх заданного числа удаляются; другие файлы в папке не трогаются.")
                #else
                Text("Копия делается, когда MBook запущен и прошла неделя с прошлой. Папка — любая, в том числе в iCloud Drive или на внешнем диске. Старые копии сверх заданного числа удаляются; другие файлы в папке не трогаются.")
                #endif
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Резервная копия")
        .fileImporter(
            isPresented: Binding(get: { picking != nil }, set: { if !$0 { picking = nil } }),
            allowedContentTypes: picking == .folder ? [.folder] : [.mbookBackup, .zip, .data]
        ) { result in
            let kind = picking
            picking = nil
            guard case .success(let url) = result else { return }
            if kind == .folder { center.chooseFolder(url) } else { center.open(url) }
        }
        .fileMover(isPresented: $isMoving, file: center.created) { result in
            if case .success = result { center.created = nil }
        }
        .onAppear { center.settingsVisible = true }
        .onDisappear { center.settingsVisible = false }
        .sheet(isPresented: Binding(
            get: { center.settingsVisible && center.isPresenting },
            set: { if !$0 { center.close() } }
        )) {
            BackupRestoreView(center: center)
        }
    }
}

// MARK: - Восстановление

/// Экран восстановления: что в копии, что изменится, «Объединить» или «Заменить всё».
public struct BackupRestoreView: View {
    @Bindable var center: BackupCenter
    @State private var mode: BackupRestoreMode = .merge
    @State private var confirmsReplace = false
    @Environment(\.dismiss) private var dismiss

    public init(center: BackupCenter) {
        self.center = center
    }

    public var body: some View {
        NavigationStack {
            Form {
                if center.isOpening {
                    Section { ProgressView { Text("Читаю копию…") } }
                }
                if let lines = center.result {
                    Section("Готово") {
                        ForEach(lines, id: \.self) { Text($0) }
                    }
                }
                if let error = center.errorMessage {
                    Section("Не получилось") {
                        Text(error)
                    }
                }
                if let file = center.file {
                    details(file.manifest)
                    if let progress = center.progress {
                        Section {
                            ProgressView(value: progress) {
                                Text(mode == .merge ? "Объединяю…" : "Восстанавливаю…")
                            }
                            Button("Отменить", role: .cancel) { center.cancel() }
                        }
                    } else {
                        choice(file.manifest)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Резервная копия")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(center.result != nil ? "Готово" : "Закрыть") {
                        center.close()
                        dismiss()
                    }
                    .disabled(center.isWorking)
                }
            }
            .confirmationDialog("Заменить всё?", isPresented: $confirmsReplace, titleVisibility: .visible) {
                Button("Заменить всё", role: .destructive) { center.restore(.replace) }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Книги, заметки, статистика, профиль и настройки на этом устройстве будут заменены содержимым копии. Вернуть их можно только из другой копии.")
            }
        }
        .interactiveDismissDisabled(center.isWorking)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    @ViewBuilder
    private func details(_ manifest: BackupManifest) -> some View {
        Section {
            LabeledContent("Сделана", value: manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("Устройство", value: manifest.deviceName)
            LabeledContent("Версия MBook", value: manifest.appVersion)
            LabeledContent("Размер", value: Int64(manifest.totalBytes).formatted(.byteCount(style: .file)))
            LabeledContent("Файлы книг", value: manifest.includesBooks ? String(localized: "есть") : String(localized: "нет, только данные"))
        } header: {
            Text("Копия")
        }
        Section {
            ForEach(manifest.counts.lines, id: \.self) { Text($0) }
        } header: {
            Text("В копии")
        } footer: {
            if !manifest.offloadedTitles.isEmpty {
                Text("Выгружены в iCloud, в копии — только записи и заметки: \(manifest.offloadedTitles.joined(separator: ", ")). Их файлы вернутся из папки синхронизации или если добавить тот же файл.")
            }
        }
    }

    @ViewBuilder
    private func choice(_ manifest: BackupManifest) -> some View {
        Section {
            Picker("Как восстановить", selection: $mode) {
                ForEach(BackupRestoreMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if let preview = center.preview {
                switch mode {
                case .merge:
                    if preview.mergeLines.isEmpty {
                        Text("Нового в копии нет: книги и заметки уже на этом устройстве. Место, оценки и профиль всё равно сверятся.")
                    } else {
                        ForEach(preview.mergeLines, id: \.self) { Text($0) }
                    }
                case .replace:
                    if preview.currentBooks == 0 {
                        Text("Полка пуста — копия станет библиотекой этого устройства.")
                    } else {
                        Text("Сейчас на полке: книг \(preview.currentBooks), цитат \(preview.currentHighlights). Всё это будет заменено содержимым копии.")
                    }
                }
            }
        } header: {
            Text("Что изменится")
        } footer: {
            switch mode {
            case .merge:
                Text("Как синхронизация с ещё одним устройством: книги узнаются по файлу, заметки и цитаты добавляются, место чтения — более позднее, удалённое здесь не возвращается. Настройки этого устройства остаются.")
            case .replace:
                Text("Копия распаковывается и проверяется рядом, и только потом занимает место библиотеки: если что-то пойдёт не так, всё останется как было.")
            }
        }
        Section {
            Button(mode == .merge ? "Объединить" : "Заменить всё…", role: mode == .replace ? .destructive : nil) {
                if mode == .merge { center.restore(.merge) } else { confirmsReplace = true }
            }
        }
    }
}

extension View {
    /// Присланная копия — экран восстановления поверх полки (если экран копии в
    /// настройках не открыт — тогда он показывает его сам).
    public func backupRestoreSheet(_ center: BackupCenter?) -> some View {
        modifier(BackupRestoreSheet(center: center))
    }
}

private struct BackupRestoreSheet: ViewModifier {
    let center: BackupCenter?

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { center.map { $0.isPresenting && !$0.settingsVisible } ?? false },
            set: { if !$0 { center?.close() } }
        )) {
            if let center { BackupRestoreView(center: center) }
        }
    }
}
