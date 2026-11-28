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
        #if os(iOS)
        // Вернулись в приложение — продолжаем главы, прерванные в фоне.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.chaptersSuspended = false
                self?.startChapters()
            }
        }
        #endif
    }

    public var activeCount: Int {
        states.values.filter(\.isActive).count + chapterStates.values.filter(\.isActive).count
    }

    /// Книги из каталогов для списка загрузок: что качается и что не вышло.
    var bookJobs: [(url: URL, title: String, state: State)] {
        jobs.compactMap { url, job in
            guard let state = states[url], state.isActive || isFailed(state) else { return nil }
            return (url, job.title, state)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func isFailed(_ state: State) -> Bool {
        if case .failed = state { return true }
        return false
    }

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

    /// Файл, собранный на месте (глава источника комиксов в CBZ), — на полку.
    /// Папка файла удаляется.
    func importLocal(_ file: URL) async throws -> LibraryStore.ImportResult {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let result = try await store.importBook(from: file)
        if case .imported(let record) = result { await store.setOrigin(bookID: record.id, .rules) }
        importedCount += 1
        return result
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
            // Для условия «Источник» умных полок (ADR-082): по записи каталог не видно.
            if case .imported(let record) = result { await store.setOrigin(bookID: record.id, .catalog) }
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

    // MARK: - Главы источников комиксов

    /// Глава источника по правилам: собирается в CBZ на месте, запросами клиента
    /// источника (его cookies, Referer, пауза), — системе фоновой загрузки её не
    /// отдать. Поэтому очередь своя: по одной главе, пока приложение открыто, а
    /// свернули — дочитываем текущую, сколько даст система, и продолжаем по возвращении.
    struct ChapterJob {
        let chapter: RuleSourceChapter
        let number: Int
        let series: RuleSourceSeries
        let client: RuleSourceClient
    }

    private(set) var chapterStates: [URL: State] = [:]
    /// Главы в порядке добавления — для списка загрузок.
    private(set) var chapterOrder: [URL] = []
    private(set) var chapterJobs: [URL: ChapterJob] = [:]
    private var chapterQueue: [URL] = []
    private var chapterTask: Task<Void, Never>?
    private var currentChapter: URL?
    /// Система забрала фоновое время: текущая глава вернулась в очередь.
    private var chaptersSuspended = false

    func chapterState(for url: URL) -> State? { chapterStates[url] }

    /// Глава серии, которая ещё не на полке: в очереди, качается или не скачалась.
    public struct PendingChapter: Identifiable, Sendable {
        public let url: URL
        /// Номер выпуска — место главы в серии.
        public let number: Int
        public let title: String
        /// Доля скачанного; `nil` — в очереди или уже добавляется на полку.
        public let fraction: Double?
        public let failed: Bool
        public var id: URL { url }
    }

    /// Выпуски серии в работе — полупрозрачными на экране серии, пока не встанут
    /// на полку. По номеру.
    public func pendingChapters(series: URL) -> [PendingChapter] {
        chapterOrder.compactMap { url -> PendingChapter? in
            guard let job = chapterJobs[url], job.series.url == series, let state = chapterStates[url] else { return nil }
            switch state {
            case .done: return nil
            case .failed:
                return PendingChapter(url: url, number: job.number, title: job.chapter.title, fraction: nil, failed: true)
            case .downloading(let fraction):
                return PendingChapter(url: url, number: job.number, title: job.chapter.title, fraction: fraction, failed: false)
            case .queued, .importing:
                return PendingChapter(url: url, number: job.number, title: job.chapter.title, fraction: nil, failed: false)
            }
        }
        .sorted { $0.number < $1.number }
    }

    public func cancelPendingChapter(_ url: URL) { cancelChapter(url) }
    public func retryPendingChapter(_ url: URL) { retryChapter(url) }

    /// Главы — в очередь; уже скачанные и стоящие в очереди пропускаются.
    func enqueueChapters(_ chapters: [(chapter: RuleSourceChapter, number: Int)], series: RuleSourceSeries, client: RuleSourceClient) {
        for (chapter, number) in chapters {
            let url = chapter.url
            if let state = chapterStates[url], state.isActive { continue }
            if case .done? = chapterStates[url] { continue }
            chapterJobs[url] = ChapterJob(chapter: chapter, number: number, series: series, client: client)
            if !chapterOrder.contains(url) { chapterOrder.append(url) }
            chapterStates[url] = .queued
            chapterQueue.append(url)
        }
        startChapters()
    }

    func retryChapter(_ url: URL) {
        guard let job = chapterJobs[url] else { return }
        chapterStates[url] = nil
        enqueueChapters([(job.chapter, job.number)], series: job.series, client: job.client)
    }

    func cancelChapter(_ url: URL) {
        chapterQueue.removeAll { $0 == url }
        forget(url)
        if currentChapter == url { chapterTask?.cancel() }
    }

    /// Остановить главы — все или одной серии.
    func cancelChapters(series: URL? = nil) {
        let urls = chapterOrder.filter { url in
            chapterStates[url]?.isActive == true && (series == nil || chapterJobs[url]?.series.url == series)
        }
        for url in urls { cancelChapter(url) }
    }

    /// Убрать из списка скачанные и неудавшиеся.
    func clearFinishedChapters() {
        for url in chapterOrder where chapterStates[url]?.isActive != true { forget(url) }
    }

    private func forget(_ url: URL) {
        chapterStates[url] = nil
        chapterJobs[url] = nil
        chapterOrder.removeAll { $0 == url }
    }

    private func startChapters() {
        guard chapterTask == nil, !chaptersSuspended, !chapterQueue.isEmpty else { return }
        chapterTask = Task { [weak self] in
            #if os(iOS)
            // Свернули приложение — система даёт немного времени дочитать главу.
            let background = UIApplication.shared.beginBackgroundTask(withName: "Главы комиксов") { [weak self] in
                Task { @MainActor in self?.suspendChapters() }
            }
            defer { UIApplication.shared.endBackgroundTask(background) }
            #endif
            while let self, !Task.isCancelled, !self.chaptersSuspended, !self.chapterQueue.isEmpty {
                let url = self.chapterQueue.removeFirst()
                await self.downloadChapter(url)
            }
            guard let self else { return }
            self.chapterTask = nil
            // Задачу отменили ради одной главы — остальные ждут своей очереди.
            self.startChapters()
        }
    }

    private func suspendChapters() {
        chaptersSuspended = true
        chapterTask?.cancel()
    }

    private func downloadChapter(_ url: URL) async {
        guard let job = chapterJobs[url] else { return }
        currentChapter = url
        defer { currentChapter = nil }
        chapterStates[url] = .downloading(0)
        do {
            let file = try await job.client.downloadChapter(job.chapter, series: job.series, number: job.number) { done, total in
                Task { @MainActor [weak self] in
                    guard total > 0, case .downloading? = self?.chapterStates[url] else { return }
                    self?.chapterStates[url] = .downloading(Double(done) / Double(total))
                }
            }
            chapterStates[url] = .importing
            let result = try await importLocal(file)
            switch result {
            case .imported(let record), .duplicate(let record):
                // Откуда глава — экрану серии на полке, чтобы было откуда дозагрузить (ADR-115).
                await store.setSeriesOrigin(bookID: record.id, SeriesOrigin(
                    source: job.client.rules.id, series: job.series.url, chapter: job.chapter.url
                ))
                if chapterJobs[url] != nil { chapterStates[url] = .done(record.id) }
            }
        } catch {
            if chaptersSuspended, chapterJobs[url] != nil {
                // Прервала система, а не человек: глава — снова первой в очередь.
                chapterStates[url] = .queued
                chapterQueue.insert(url, at: 0)
            } else if error is CancellationError || (error as? URLError)?.code == .cancelled {
                forget(url)
            } else if chapterJobs[url] != nil {
                chapterStates[url] = .failed(error.localizedDescription)
            }
        }
    }
}
