import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary
import Observation

/// Оглавление PDF и DjVu без своего (ADR-113): собирается в фоне с низким приоритетом по
/// тексту, который уже есть, — свой слой и распознанные страницы. Распознавание само не
/// запускается: у скана, где текста мало, — кнопка «Собрать оглавление», которая
/// распознаёт начало и конец книги (там «Содержание») и страницы для проверки пунктов, а
/// если содержания нет — предлагает распознать книгу целиком (ADR-062).
@MainActor
@Observable
public final class AutoTOCCenter {
    public static let shared = AutoTOCCenter()

    public enum Phase: Sendable, Equatable {
        case idle
        /// Читаем текст страниц и собираем.
        case building
        /// Распознаём страницы для оглавления.
        case recognizing(done: Int, total: Int)
        /// Содержания в начале и в конце нет — заголовки найдутся, только если распознать всю книгу.
        case needsFullRecognition
        case failed(String)
    }

    public struct Dependencies: Sendable {
        public var store: OCRPageStore
        public var makeRunner: @Sendable (OCRPageStore) -> OCRRunner
        public var supportedLanguages: @Sendable () -> [String]?
        /// Идёт ли распознавание этой книги целиком (тогда своё не запускаем).
        public var isRecognizing: @MainActor (UUID) -> Bool

        public init(
            store: OCRPageStore = .shared,
            makeRunner: @escaping @Sendable (OCRPageStore) -> OCRRunner = { OCRRunner(store: $0) },
            supportedLanguages: @escaping @Sendable () -> [String]? = { VisionPageRecognizer.supportedLanguages() },
            isRecognizing: @escaping @MainActor (UUID) -> Bool = { OCRCenter.shared.state(for: $0).isActive }
        ) {
            self.store = store
            self.makeRunner = makeRunner
            self.supportedLanguages = supportedLanguages
            self.isRecognizing = isRecognizing
        }
    }

    public private(set) var tocs: [UUID: AutoTOC] = [:]
    public private(set) var phases: [UUID: Phase] = [:]
    /// Страниц без текста у книги — по последней сборке; пара пустых страниц (обложка,
    /// форзац) у PDF с текстом не в счёт.
    public private(set) var missing: [UUID: Int] = [:]

    nonisolated static func significant(missing: Int, pageCount: Int) -> Int {
        missing >= max(3, pageCount / 20) ? missing : 0
    }
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let dependencies: Dependencies

    public init(dependencies: Dependencies = Dependencies()) {
        self.dependencies = dependencies
    }

    public func toc(for id: UUID) -> AutoTOC? { tocs[id] }
    public func phase(for id: UUID) -> Phase { phases[id] ?? .idle }
    public func isBusy(_ id: UUID) -> Bool { tasks[id] != nil }

    /// Можно ли по кнопке распознать что-то для оглавления: у книги есть страницы без текста,
    /// а оглавления нет или в нём есть непроверенные пункты.
    public func canCollect(_ id: UUID) -> Bool {
        guard (missing[id] ?? 0) > 0, !isBusy(id) else { return false }
        guard let toc = tocs[id] else { return true }
        if case .needsFullRecognition = phase(for: id) { return false }
        return toc.source == .none || toc.entries.contains { !$0.verified && !$0.manual }
    }

    /// Читалка открыла книгу без своего оглавления: показать сохранённое и, если текста
    /// с прошлой сборки прибавилось (или собирали ни разу), тихо собрать заново.
    public func prepare(_ record: BookRecord, library: LibraryStore) {
        guard ScanSources.supports(record.format), tasks[record.id] == nil else { return }
        let id = record.id
        let ocr = dependencies.store
        tasks[id] = Task { [weak self] in
            let saved = await library.autoTOC(for: id)
            guard let self else { return }
            if let saved { self.tocs[id] = saved }
            let recognized = await Task.detached(priority: .utility) { ocr.doneCount(hash: record.contentHash) }.value
            self.tasks[id] = nil
            if let saved, saved.recognizedPages >= recognized {
                self.missing[id] = Self.significant(missing: max(saved.pageCount - saved.textPages, 0), pageCount: saved.pageCount)
                return
            }
            self.rebuild(record, library: library)
        }
    }

    /// Собрать заново по тому, что есть (правки читателя сохраняются).
    public func rebuild(_ record: BookRecord, library: LibraryStore) {
        guard tasks[record.id] == nil else { return }
        let id = record.id
        tasks[id] = Task { [weak self] in
            await self?.assemble(record, library: library)
            self?.tasks[id] = nil
        }
    }

    /// Распознавание продвинулось (лист оглавления смотрит на `OCRCenter`): прибавилось
    /// заметно страниц или работа встала — собрать заново.
    public func recognitionChanged(_ record: BookRecord, library: LibraryStore, finished: Bool) {
        guard tasks[record.id] == nil else { return }
        let ocr = dependencies.store
        let known = tocs[record.id]?.recognizedPages ?? 0
        tasks[record.id] = Task { [weak self] in
            let done = await Task.detached(priority: .utility) { ocr.doneCount(hash: record.contentHash) }.value
            self?.tasks[record.id] = nil
            guard done > known, finished || done - known >= 25 else { return }
            self?.rebuild(record, library: library)
        }
    }

    /// «Собрать оглавление» у скана: распознать начало и конец книги, собрать, а если нашлось
    /// содержание — распознать страницы вокруг его пунктов, чтобы сверить номера.
    public func collect(_ record: BookRecord, library: LibraryStore) {
        guard tasks[record.id] == nil else { return }
        let id = record.id
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.tasks[id] = nil }
            guard var collected = await self.read(record, library: library) else { return }
            if !self.dependencies.isRecognizing(id) {
                let probe = AutoTOCPages.probePages(pageCount: collected.pageCount, missing: collected.missing)
                if !probe.isEmpty {
                    guard await self.recognize(record, library: library, pages: probe) else { return }
                    guard let again = await self.read(record, library: library) else { return }
                    collected = again
                }
            }
            guard let toc = await self.assemble(record, library: library, collected: collected) else { return }
            if toc.source == .contents {
                let have = Set(collected.pages.map(\.index))
                let wanted = AutoTOCBuilder.verificationPages(for: toc, have: have)
                if !wanted.isEmpty, !self.dependencies.isRecognizing(id) {
                    guard await self.recognize(record, library: library, pages: wanted) else { return }
                    await self.assemble(record, library: library)
                }
            } else if !collected.missing.isEmpty {
                self.phases[id] = .needsFullRecognition
            }
        }
    }

    /// Остановить сборку книги (закрыли читалку — распознавание для оглавления не нужно).
    public func cancel(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        if phase(for: id) != .needsFullRecognition { phases[id] = .idle }
    }

    // MARK: - Правки

    public func rename(_ entry: UUID, to title: String, bookID: UUID, library: LibraryStore) {
        edit(bookID, library: library) { $0.rename(entry, to: title) }
    }

    public func remove(_ entry: UUID, bookID: UUID, library: LibraryStore) {
        edit(bookID, library: library) { $0.remove(entry) }
    }

    /// Пункт с текущей страницы. Оглавления ещё нет — появится из одного пункта.
    public func add(title: String, page: Int, pageCount: Int, bookID: UUID, library: LibraryStore) {
        if tocs[bookID] == nil {
            tocs[bookID] = AutoTOC(source: .none, entries: [], map: PrintedPageMap(pageCount: pageCount), textPages: 0, pageCount: pageCount)
        }
        edit(bookID, library: library) { $0.add(title: title, page: page) }
    }

    private func edit(_ bookID: UUID, library: LibraryStore, _ change: (inout AutoTOC) -> Void) {
        guard var toc = tocs[bookID] else { return }
        change(&toc)
        tocs[bookID] = toc
        Task { await library.saveAutoTOC(toc, for: bookID) }
    }

    // MARK: - Работа

    private func read(_ record: BookRecord, library: LibraryStore) async -> AutoTOCPages.Collected? {
        let url = await library.fileURL(for: record)
        let ocr = dependencies.store
        let collected = await Task.detached(priority: .utility) { () -> AutoTOCPages.Collected? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return AutoTOCPages.collect(format: record.format, data: data, hash: record.contentHash, store: ocr)
        }.value
        if collected == nil, !Task.isCancelled { phases[record.id] = .failed(String(localized: "Файл не открылся")) }
        if let collected { missing[record.id] = Self.significant(missing: collected.missing.count, pageCount: collected.pageCount) }
        return collected
    }

    @discardableResult
    private func assemble(_ record: BookRecord, library: LibraryStore, collected known: AutoTOCPages.Collected? = nil) async -> AutoTOC? {
        let id = record.id
        phases[id] = .building
        var collected = known
        if collected == nil { collected = await read(record, library: library) }
        guard let collected else { return nil }
        let ocr = dependencies.store
        let fresh = await Task.detached(priority: .utility) {
            AutoTOCPages.build(collected, recognized: ocr.doneCount(hash: record.contentHash))
        }.value
        guard !Task.isCancelled else { return nil }
        var saved = tocs[id]
        if saved == nil { saved = await library.autoTOC(for: id) }
        let toc = saved.map { fresh.keepingEdits(of: $0) } ?? fresh
        tocs[id] = toc
        await library.saveAutoTOC(toc, for: id)
        phases[id] = .idle
        return toc
    }

    /// Распознать страницы для оглавления (тем же распознаванием и кэшем, что ADR-062).
    private func recognize(_ record: BookRecord, library: LibraryStore, pages: [Int]) async -> Bool {
        let id = record.id
        let url = await library.fileURL(for: record)
        let dependencies = dependencies
        phases[id] = .recognizing(done: 0, total: pages.count)
        let work = Task.detached(priority: .utility) { [weak self] () -> OCRRunner.Outcome? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let source = ScanSources.make(format: record.format, data: data) else { return nil }
            let languages = OCRLanguages.languages(forBookLanguage: record.language, supported: dependencies.supportedLanguages())
            let runner = dependencies.makeRunner(dependencies.store)
            return await runner.run(source: source, hash: record.contentHash, languages: languages, only: Set(pages)) { progress in
                Task { @MainActor in
                    guard case .recognizing = self?.phase(for: id) else { return }
                    self?.phases[id] = .recognizing(done: progress.done, total: progress.total)
                }
            }
        }
        // «Остановить» — отмена доходит и до распознавания: страница доводится, дальше — нет.
        let outcome = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        switch outcome {
        case .finished: return true
        case .interrupted, .none:
            phases[id] = Task.isCancelled ? .idle : .failed(String(localized: "Распознавание прервалось"))
            return false
        case .lowMemory:
            phases[id] = .failed(String(localized: "Не хватило памяти — попробуйте позже"))
            return false
        }
    }
}
