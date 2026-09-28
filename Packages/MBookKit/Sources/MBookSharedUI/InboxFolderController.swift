import Foundation
import MBookLibrary
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Папка «Входящие» (ADR-058): выбранная папка отслеживается, новые книги из неё
/// ложатся на полку. На iPhone и iPad — при открытии и возвращении в приложение
/// и, пока оно на экране, по сигналам координатора файлов; на Mac — постоянно,
/// по событиям папки.
@MainActor
@Observable
public final class InboxFolderController {
    public private(set) var folderName: String?
    public private(set) var lastMessage: String?
    /// Сколько файлов ждут: ещё пишутся или качаются из iCloud.
    public private(set) var waitingCount = 0
    public private(set) var isScanning = false

    public var afterImport: InboxFolder.AfterImport {
        didSet { defaults.set(afterImport.rawValue, forKey: Keys.afterImport) }
    }

    /// Файл стоит без изменений столько секунд — значит, дописан.
    static let stabilityInterval: TimeInterval = 5

    private let scanner: InboxFolderScanner
    private let defaults: UserDefaults
    private var isActive = false
    private var accessed: URL?
    private var scheduled: Task<Void, Never>?
    private var needsAnotherPass = false
    #if os(macOS)
    private var source: DispatchSourceFileSystemObject?
    #else
    private var presenter: FolderPresenter?
    #endif

    private enum Keys {
        static let folder = "inboxFolder.bookmark"
        static let afterImport = "inboxFolder.afterImport"
    }

    /// `stateURL` — где помнить разобранное; по умолчанию рядом с библиотекой.
    public init(store: LibraryStore, defaults: UserDefaults = .standard, stateURL: URL? = nil) {
        self.defaults = defaults
        scanner = stateURL.map { InboxFolderScanner(store: store, stabilityInterval: Self.stabilityInterval, stateURL: $0) }
            ?? InboxFolderScanner(store: store, stabilityInterval: Self.stabilityInterval)
        afterImport = InboxFolder.AfterImport(rawValue: defaults.string(forKey: Keys.afterImport) ?? "") ?? .move
        folderName = resolveFolder()?.lastPathComponent
    }

    public var isConfigured: Bool { folderName != nil }

    // MARK: - Настройка

    /// Папка выбрана в «Файлах» или в Finder: доступ после перезапуска держит
    /// закладка с правом доступа.
    public func choose(_ url: URL) {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = []
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        guard let bookmark = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            lastMessage = String(localized: "Не получилось запомнить папку — выберите её ещё раз.")
            return
        }
        stopWatching()
        defaults.set(bookmark, forKey: Keys.folder)
        folderName = url.lastPathComponent
        lastMessage = nil
        waitingCount = 0
        let scanner = self.scanner
        Task {
            await scanner.reset()
            if self.isActive {
                self.startWatching()
                self.scheduleScan(after: 0)
            }
        }
    }

    /// Не следить за папкой: файлы в ней остаются как есть.
    public func reset() {
        stopWatching()
        defaults.removeObject(forKey: Keys.folder)
        folderName = nil
        lastMessage = nil
        waitingCount = 0
        let scanner = self.scanner
        Task { await scanner.reset() }
    }

    // MARK: - Жизненный цикл

    /// Приложение на экране (iOS) или запущено (Mac): проверить папку и следить.
    public func activate() {
        guard !isActive else { return }
        isActive = true
        startWatching()
        scheduleScan(after: 0)
    }

    /// Приложение ушло в фон (iOS): следить перестаём, проверим при возвращении.
    public func deactivate() {
        isActive = false
        scheduled?.cancel()
        scheduled = nil
        stopWatching()
    }

    public func scanNow() {
        scheduleScan(after: 0)
    }

    /// Проверка через `delay` секунд; новая просьба отменяет прежнюю — пачка
    /// событий от одного копирования превращается в один проход.
    private func scheduleScan(after delay: TimeInterval) {
        guard isActive, isConfigured else { return }
        if isScanning {
            needsAnotherPass = true
            return
        }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await self?.scan()
        }
    }

    private func scan() async {
        guard isActive, !isScanning, let folder = accessed ?? resolveFolder() else {
            if isActive, isConfigured, resolveFolder() == nil {
                lastMessage = String(localized: "Папка недоступна — выберите её заново.")
            }
            return
        }
        isScanning = true
        let started = accessed == nil && folder.startAccessingSecurityScopedResource()
        let report = await scanner.scan(folder: folder, afterImport: afterImport)
        if started { folder.stopAccessingSecurityScopedResource() }
        isScanning = false

        waitingCount = report.waiting.count
        if !report.isEmpty {
            lastMessage = Self.message(for: report)
            NotificationCenter.default.post(name: .inboxFolderDidImport, object: nil)
        }
        if needsAnotherPass {
            needsAnotherPass = false
            scheduleScan(after: 1)
        } else if !report.waiting.isEmpty {
            // Кто-то ещё пишет файл или iCloud его качает — заглянуть позже.
            scheduleScan(after: Self.stabilityInterval + 1)
        }
    }

    static func message(for report: InboxFolderScanner.Report) -> String {
        var parts: [String] = []
        if !report.imported.isEmpty { parts.append(String(localized: "Добавлено книг: \(report.imported.count)")) }
        if !report.duplicates.isEmpty { parts.append(String(localized: "Уже были на полке: \(report.duplicates.count)")) }
        for (name, error) in report.failed.sorted(by: { $0.key < $1.key }) {
            parts.append(String(localized: "Не удалось добавить «\(name)»: \(error)"))
        }
        return parts.joined(separator: "\n")
    }

    // MARK: - Слежение

    private func startWatching() {
        guard accessed == nil, let folder = resolveFolder() else { return }
        _ = folder.startAccessingSecurityScopedResource()
        accessed = folder
        #if os(macOS)
        // Событие папки — файл добавили, убрали или переименовали. Рост файла
        // внутри папку не трогает: его ловит повторная проверка, пока файл ждёт.
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .extend], queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleScan(after: 1) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
        #else
        // Файлы и iCloud Drive сообщают о переменах координированным присутствующим.
        let presenter = FolderPresenter(url: folder) { [weak self] in
            Task { @MainActor in self?.scheduleScan(after: 1) }
        }
        NSFileCoordinator.addFilePresenter(presenter)
        self.presenter = presenter
        #endif
    }

    private func stopWatching() {
        #if os(macOS)
        source?.cancel()
        source = nil
        #else
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        presenter = nil
        #endif
        accessed?.stopAccessingSecurityScopedResource()
        accessed = nil
    }

    private func resolveFolder() -> URL? {
        guard let data = defaults.data(forKey: Keys.folder) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale, let fresh = try? url.bookmarkData() { defaults.set(fresh, forKey: Keys.folder) }
        return url
    }
}

#if !os(macOS)
/// Присутствующий в папке: координатор файлов сообщает о новых и изменённых файлах.
final class FolderPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let onChange: @Sendable () -> Void

    init(url: URL, onChange: @escaping @Sendable () -> Void) {
        presentedItemURL = url
        self.onChange = onChange
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
    }

    func presentedItemDidChange() { onChange() }
    func presentedSubitemDidChange(at url: URL) { onChange() }
    func presentedSubitemDidAppear(at url: URL) { onChange() }
}
#endif

/// «Настройки → Папка „Входящие“».
public struct InboxFolderSettingsSection: View {
    @Bindable var inbox: InboxFolderController
    @State private var isPicking = false

    public init(inbox: InboxFolderController) {
        self.inbox = inbox
    }

    public var body: some View {
        Section {
            LabeledContent("Папка") {
                HStack {
                    Text(inbox.folderName ?? String(localized: "Не выбрана")).foregroundStyle(.secondary)
                    Button(inbox.isConfigured ? String(localized: "Сменить…") : String(localized: "Выбрать…")) { pickFolder() }
                }
            }
            // Не `.fileImporter` и не на всей секции: модификатор секции достаётся
            // каждой её строке, а выбор папки Obsidian в той же форме перехватил бы
            // показ — открывался бы чужой. Свой лист — на одной строке.
            #if os(iOS)
            .sheet(isPresented: $isPicking) {
                FolderPicker { url in inbox.choose(url) }.ignoresSafeArea()
            }
            #endif
            Picker("После импорта", selection: $inbox.afterImport) {
                Text("Переложить в «\(InboxFolder.doneFolderName)»").tag(InboxFolder.AfterImport.move)
                Text("Оставить в папке").tag(InboxFolder.AfterImport.keep)
            }
            if inbox.isConfigured {
                Button("Проверить сейчас") { inbox.scanNow() }
                    .disabled(inbox.isScanning)
                Button("Не следить за папкой", role: .destructive) { inbox.reset() }
            }
        } header: {
            Text("Папка «Входящие»")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                #if os(macOS)
                Text("Новые книги из этой папки сразу попадают на полку, пока MBook открыт. Файл берётся, когда его перестали дописывать.")
                #else
                Text("Новые книги из этой папки — например, в iCloud Drive — попадают на полку, когда вы открываете MBook. Файлы из iCloud сначала скачиваются.")
                #endif
                if inbox.waitingCount > 0 {
                    Text("Ждут: \(inbox.waitingCount) — ещё копируются или скачиваются.")
                }
                if let message = inbox.lastMessage { Text(message) }
            }
        }
    }

    private func pickFolder() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Выбрать")
        if panel.runModal() == .OK, let url = panel.url { inbox.choose(url) }
        #else
        isPicking = true
        #endif
    }
}

#if os(iOS)
/// Выбор папки в «Файлах» (iCloud Drive, «На iPhone», другие провайдеры).
struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}
#endif
