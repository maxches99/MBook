import Foundation
import MBookLibrary
import MBookOPDS
import Observation
#if os(iOS)
import UIKit
#endif

/// Загрузки из каталогов. Качает фоновая сессия системы (ADR-022): закрыли
/// каталог, свернули приложение, система его выгрузила — книга докачается и
/// ляжет на полку. Один экземпляр на приложение: фоновую сессию с тем же
/// идентификатором нельзя открывать дважды, а окон на iPad может быть несколько.
@MainActor
@Observable
public final class DownloadCenter {
    enum State: Equatable {
        case queued
        case downloading(Double)
        case importing
        case done(UUID)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .queued, .downloading, .importing: true
            default: false
            }
        }
    }

    private(set) var states: [URL: State] = [:]
    /// Растёт после каждого импорта — полки всех окон обновляются по нему.
    public private(set) var importedCount = 0
    private var jobs: [URL: BackgroundDownloader.Job] = [:]
    /// С какого места докачивать после обрыва.
    private var resumeData: [URL: Data] = [:]
    /// Папки входящих, которые сейчас импортируются, → для какой загрузки.
    /// Хвост после перезапуска и событие о той же загрузке не должны взять
    /// один файл дважды.
    private var importing: [URL: URL?] = [:]

    let store: LibraryStore
    public let catalogStore: CatalogStore
    private let downloader: BackgroundDownloader

    public init(store: LibraryStore, catalogStore: CatalogStore, identifier: String) {
        self.store = store
        self.catalogStore = catalogStore
        downloader = BackgroundDownloader(
            identifier: identifier,
            incoming: LibraryStore.defaultRoot().appendingPathComponent("Incoming", isDirectory: true),
            credentials: { id in await catalogStore.credentials(forCatalogID: id) }
        )
        downloader.setEventHandler { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        Task { await restore() }
    }

    public var activeCount: Int { states.values.filter(\.isActive).count }

    func state(for url: URL) -> State? { states[url] }

    func enqueue(_ url: URL, catalog: OPDSCatalog, title: String) {
        if let state = states[url], state.isActive { return }
        if case .done? = states[url] { return }
        let job = BackgroundDownloader.Job(url: url, catalogID: catalog.id, title: title)
        jobs[url] = job
        states[url] = .queued
        downloader.start(job)
    }

    /// Повтор после ошибки: с того же места, если сервер это позволяет.
    func retry(_ url: URL) {
        guard let job = jobs[url] else {
            states[url] = nil
            return
        }
        states[url] = .queued
        downloader.start(job, resumeData: resumeData.removeValue(forKey: url))
    }

    func cancel(_ url: URL) {
        downloader.cancel(url)
        states[url] = nil
        resumeData[url] = nil
    }

    // MARK: - События сессии

    private func handle(_ event: BackgroundDownloader.Event) {
        switch event {
        case .progress(let job, let fraction):
            jobs[job.url] = job
            // Отменённая загрузка может прислать последний процент вдогонку.
            guard states[job.url]?.isActive == true || states[job.url] == nil else { return }
            states[job.url] = .downloading(fraction)
        case .finished(let job, let file):
            jobs[job.url] = job
            states[job.url] = .importing
            Task { await importFile(file, for: job.url) }
        case .failed(let job, let message, let data):
            jobs[job.url] = job
            resumeData[job.url] = data
            states[job.url] = .failed(message)
        case .cancelled(let job):
            states[job.url] = nil
        }
    }

    /// Импорт скачанного. Приложение могли разбудить в фоне ради одной этой книги:
    /// просим у системы время, чтобы успеть положить её на полку.
    private func importFile(_ file: URL, for url: URL?) async {
        let folder = file.deletingLastPathComponent()
        if let owner = importing[folder] {
            // Уже импортируется: только запоминаем, чью строку обновить в конце.
            if owner == nil, let url { importing[folder] = url }
            return
        }
        importing[folder] = url
        #if os(iOS)
        let background = UIApplication.shared.beginBackgroundTask(withName: "Импорт книги")
        defer { UIApplication.shared.endBackgroundTask(background) }
        #endif
        defer {
            try? FileManager.default.removeItem(at: folder)
            importing[folder] = nil
        }
        do {
            let result = try await store.importBook(from: file)
            if let url = importing[folder] ?? url {
                switch result {
                case .imported(let record), .duplicate(let record):
                    states[url] = .done(record.id)
                }
            }
            importedCount += 1
        } catch {
            if let url = importing[folder] ?? url { states[url] = .failed(error.localizedDescription) }
        }
    }

    /// После перезапуска: загрузки, которые система продолжала без нас, и файлы,
    /// скачанные, но не успевшие попасть на полку.
    private func restore() async {
        for running in await downloader.running() where states[running.job.url] == nil {
            jobs[running.job.url] = running.job
            states[running.job.url] = .downloading(running.fraction)
        }
        let incoming = downloader.incoming
        let folders = (try? FileManager.default.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            guard let file = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first else {
                try? FileManager.default.removeItem(at: folder)
                continue
            }
            await importFile(file, for: nil)
        }
    }
}
