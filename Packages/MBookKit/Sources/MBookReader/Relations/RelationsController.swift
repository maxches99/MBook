import Foundation
import MBookTypeset
import Observation

/// «Связи и события» открытой читалки: доступность модели, ход фоновой работы
/// и то, что можно показывать на этом месте чтения. Один на сцену читалки.
@MainActor
@Observable
public final class RelationsController {
    public enum Phase: Equatable {
        case idle
        /// Готово `done` кусков из `total`.
        case working(done: Int, total: Int)
        case done
        case failed(String)
    }

    public private(set) var availability: RecapAvailability
    public private(set) var phase = Phase.idle
    /// Граф и лента для текущего места чтения: только прочитанное.
    public private(set) var snapshot = RelationsSnapshot.empty
    /// Уже пробовали загрузить сохранённое — чтобы отличить «пусто» от «ещё не смотрели».
    public private(set) var isLoaded = false

    private let reader: ReaderViewModel
    private let model: (any RecapLanguageModel)?
    private var engine: RelationsEngine?
    private var cache: RelationsCache?
    private var names: [NameIndex.Entry] = []
    private var facts = RelationsFacts()
    private var task: Task<Void, Never>?
    private var language: String?

    public init(reader: ReaderViewModel) {
        self.reader = reader
        model = RecapModels.system()
        availability = RecapModels.systemAvailability
    }

    /// Пункт меню показываем, если на этом устройстве разбор хоть когда-то возможен.
    public var isVisible: Bool { !availability.isHidden }

    public var isWorking: Bool {
        if case .working = phase { true } else { false }
    }

    /// Доля готового, 0…1, для полосы хода.
    public var fraction: Double? {
        if case .working(let done, let total) = phase, total > 0 { Double(done) / Double(total) } else { nil }
    }

    /// Проверить модель и язык книги; готовит движок. Зовём при открытии экрана.
    public func refresh() async {
        let system = RecapModels.systemAvailability
        guard system == .available, let model else {
            availability = system
            engine = nil
            return
        }
        let bookLanguage = await reader.recapBookLanguage()
        switch RecapLanguages.resolve(book: bookLanguage, interface: Bundle.main.preferredLocalizations,
                                      supported: RecapModels.supportedLanguages) {
        case .unsupportedBook(let code):
            availability = .unsupportedLanguage(code)
            engine = nil
        case .answer(let answer):
            availability = .available
            let bookCode = bookLanguage ?? answer
            if engine == nil || language != bookCode {
                language = bookCode
                names = await reader.names()
                let cache = RelationsCache(book: reader.record.contentHash)
                self.cache = cache
                engine = RelationsEngine(book: reader.recapBook(language: bookCode), model: model, cache: cache, names: names)
            }
        }
    }

    /// Показать то, что уже посчитано и лежит в кэше, — без обращения к модели.
    public func loadSaved() async {
        guard let engine, let limit = reader.recapLimit else {
            isLoaded = true
            return
        }
        if let saved = try? await engine.process(upTo: limit, generate: false) {
            facts = saved
            updateVisibility()
        }
        isLoaded = true
    }

    /// Пересчитать то, что видно, по нынешнему месту чтения. Дёшево — без модели.
    /// Зовём всегда перед показом: читатель мог вернуться назад по книге.
    public func updateVisibility() {
        guard let limit = reader.recapLimit else {
            snapshot = .empty
            return
        }
        snapshot = RelationsSnapshot.make(facts: facts, names: names, limit: limit)
    }

    /// Разобрать прочитанное в фоне, глава за главой; итог обновляется по ходу.
    public func start() {
        guard availability.isAvailable, let engine, let limit = reader.recapLimit, !isWorking else {
            if !availability.isAvailable { phase = .failed(availability.message) }
            return
        }
        phase = .working(done: 0, total: 0)
        let onProgress: RelationsEngine.ProgressHandler = { [weak self] done, total in
            Task { @MainActor in self?.progressed(done, total) }
        }
        let onFacts: RelationsEngine.FactsHandler = { [weak self] partial in
            Task { @MainActor in self?.received(partial) }
        }
        task = Task(priority: .utility) { [weak self] in
            do {
                let result = try await engine.process(upTo: limit, progress: onProgress, facts: onFacts)
                self?.received(result)
                self?.phase = .done
            } catch is CancellationError {
                self?.phase = .idle
            } catch {
                self?.phase = .failed(RecapController.message(for: error))
            }
            self?.task = nil
        }
    }

    private func progressed(_ done: Int, _ total: Int) {
        if isWorking { phase = .working(done: done, total: total) }
    }

    private func received(_ partial: RelationsFacts) {
        facts = partial
        updateVisibility()
    }

    /// Читатель перешёл в следующую главу: если книгу уже разбирали, дочитанную
    /// главу добираем сразу — экран откроется готовым.
    public func chapterChanged(from previous: Int, to current: Int) {
        guard current == previous + 1, availability.isAvailable, task == nil, let cache else { return }
        Task { [weak self] in
            if await cache.isStarted { self?.start() }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    /// Стереть кэш связей этой книги и начать заново.
    public func rebuild() async {
        stop()
        await cache?.clear()
        facts = RelationsFacts()
        snapshot = .empty
        phase = .idle
    }
}
