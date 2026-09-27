import Foundation
import MBookTypeset
import Observation

/// «Что было раньше» и вопросы по книге для открытой читалки: доступность
/// модели, ход работы, текст пересказа и переписка. Один на сцену читалки.
@MainActor
@Observable
public final class RecapController {
    public enum Phase: Equatable {
        case idle
        case working(RecapStage)
        case done
        case failed(String)
    }

    /// Вопрос и ответ в переписке. Ответ растёт по мере генерации.
    public struct Message: Identifiable, Equatable {
        public let id = UUID()
        public let question: String
        public var answer = ""
        public var isDone = false
        public var isError = false
    }

    public struct ChapterItem: Identifiable, Equatable, Sendable {
        public let spine: Int
        public let title: String
        public var id: Int { spine }
    }

    /// Долгий перерыв — после него предлагаем вспомнить.
    public static let longBreak: TimeInterval = 7 * 24 * 3600

    public private(set) var availability: RecapAvailability
    public private(set) var phase = Phase.idle
    /// Что пересказываем: «Что было раньше» или название главы.
    public private(set) var subject = ""
    public private(set) var text = ""
    public private(set) var messages: [Message] = []
    public private(set) var isAnswering = false
    /// Чем занят ответ: ищет выдержки или пишет.
    public private(set) var answerStage: RecapStage?
    public private(set) var readChapters: [ChapterItem] = []
    /// Плашка «Напомнить, что было?» после долгого перерыва.
    public private(set) var offersRecap: Bool
    /// Язык ответа, если он не совпадает с интерфейсом, — предупредить.
    public private(set) var answerLanguage: String?

    private let reader: ReaderViewModel
    private let model: (any RecapLanguageModel)?
    private var engine: RecapEngine?
    private var cache: RecapCache?
    private var task: Task<Void, Never>?
    private var answerTask: Task<Void, Never>?
    private var backgroundTask: Task<Void, Never>?
    /// Какой пересказ сейчас главный: события отменённого до экрана не доходят.
    private var runID: UUID?

    public init(reader: ReaderViewModel, now: Date = Date()) {
        self.reader = reader
        model = RecapModels.system()
        availability = RecapModels.systemAvailability
        let record = reader.record
        let away = record.openedAt.map { now.timeIntervalSince($0) > Self.longBreak } ?? false
        offersRecap = away && record.locator != nil && record.progression > 0.01
    }

    /// Пункт меню показываем, если на этом устройстве пересказ хоть когда-то возможен.
    public var isVisible: Bool { !availability.isHidden }

    public var isWorking: Bool {
        if case .working = phase { true } else { false }
    }

    /// «Читаю главу 5 из 12…», «Пишу пересказ…».
    public var stageText: String {
        switch phase {
        case .working(.reading(let chapter, let total)):
            total > 1 ? String(localized: "Читаю главу \(chapter) из \(total)…") : String(localized: "Читаю главу…")
        case .working(.writing): String(localized: "Пишу пересказ…")
        default: ""
        }
    }

    /// Проверить модель и язык книги. Зовём при открытии листа: Apple Intelligence
    /// могли включить, модель — докачать.
    public func refresh() async {
        let system = RecapModels.systemAvailability
        guard system == .available, let model else {
            availability = system
            return
        }
        let bookLanguage = await reader.recapBookLanguage()
        let supported = RecapModels.supportedLanguages
        switch RecapLanguages.resolve(book: bookLanguage, interface: Bundle.main.preferredLocalizations, supported: supported) {
        case .unsupportedBook(let code):
            availability = .unsupportedLanguage(code)
            engine = nil
        case .answer(let language):
            availability = .available
            let interface = Bundle.main.preferredLocalizations.first.map(RecapLanguages.code)
            answerLanguage = language == interface ? nil : language
            if engine == nil {
                let cache = RecapCache(book: reader.record.contentHash)
                self.cache = cache
                engine = RecapEngine(book: reader.recapBook(language: bookLanguage ?? language), model: model, cache: cache,
                                     answerLanguage: language)
            }
        }
    }

    /// Прочитанные главы — для «Напомнить о главе…».
    public func loadChapters() async {
        guard let engine, let limit = reader.recapLimit else { return }
        let spines = await engine.readChapters(upTo: limit)
        var seen: [String: Int] = [:]
        readChapters = spines.map { spine in
            let title = reader.title(forSpineIndex: spine)
            seen[title, default: 0] += 1
            let count = seen[title] ?? 1
            return ChapterItem(spine: spine, title: count > 1 ? "\(title) · \(count)" : title)
        }
    }

    public func dismissOffer() {
        offersRecap = false
    }

    // MARK: - Пересказ

    public func recap(mode: RecapMode) {
        subject = String(localized: "Что было раньше")
        run { engine, limit, stage, partial in
            try await engine.recap(upTo: limit, mode: mode, stage: stage, partial: partial)
        }
    }

    public func recapChapter(_ item: ChapterItem) {
        subject = item.title
        run { engine, limit, stage, partial in
            try await engine.chapterRecap(spine: item.spine, upTo: limit, stage: stage, partial: partial)
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        runID = nil
        if isWorking { phase = text.isEmpty ? .idle : .done }
    }

    private enum Event: Sendable {
        case stage(RecapStage)
        case partial(String)
    }

    private func run(
        _ body: @escaping @Sendable (RecapEngine, RecapLimit, @escaping RecapEngine.StageHandler, @escaping RecapEngine.PartialHandler) async throws -> String
    ) {
        offersRecap = false
        task?.cancel()
        guard let engine, let limit = reader.recapLimit else {
            phase = .failed(availability.isAvailable ? String(localized: "Книга ещё не открылась.") : availability.message)
            return
        }
        text = ""
        phase = .working(.reading(chapter: 1, of: 1))
        let id = UUID()
        runID = id
        // События из движка — по порядку через поток, а не россыпью задач.
        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        task = Task { [weak self] in
            let consumer = Task { @MainActor [weak self] in
                for await event in events {
                    guard let self, self.runID == id else { continue }
                    switch event {
                    case .stage(let stage): self.phase = .working(stage)
                    case .partial(let partial): self.text = partial
                    }
                }
            }
            do {
                let result = try await body(engine, limit, { continuation.yield(.stage($0)) }, { continuation.yield(.partial($0)) })
                continuation.finish()
                await consumer.value
                guard !Task.isCancelled, self?.runID == id else { return }
                self?.text = result
                self?.phase = .done
            } catch {
                continuation.finish()
                await consumer.value
                guard !Task.isCancelled, !(error is CancellationError), self?.runID == id else { return }
                self?.phase = .failed(Self.message(for: error))
            }
        }
    }

    // MARK: - Вопросы

    public func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isAnswering else { return }
        var message = Message(question: question)
        guard let engine, let limit = reader.recapLimit else {
            message.answer = availability.isAvailable ? String(localized: "Книга ещё не открылась.") : availability.message
            message.isDone = true
            message.isError = true
            messages.append(message)
            return
        }
        messages.append(message)
        let id = message.id
        isAnswering = true
        answerStage = .reading(chapter: 1, of: 1)
        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        answerTask = Task { [weak self] in
            let names = await self?.reader.names() ?? []
            let consumer = Task { @MainActor [weak self] in
                for await event in events {
                    guard let self else { continue }
                    switch event {
                    case .stage(let stage): self.answerStage = stage
                    case .partial(let partial): self.update(id) { $0.answer = partial }
                    }
                }
            }
            do {
                let answer = try await engine.answer(question, upTo: limit, names: names,
                                                     stage: { continuation.yield(.stage($0)) },
                                                     partial: { continuation.yield(.partial($0)) })
                continuation.finish()
                await consumer.value
                self?.update(id) {
                    $0.answer = answer
                    $0.isDone = true
                }
            } catch {
                continuation.finish()
                await consumer.value
                let cancelled = error is CancellationError || Task.isCancelled
                self?.update(id) {
                    if cancelled {
                        if $0.answer.isEmpty { $0.answer = String(localized: "Остановлено.") }
                    } else {
                        $0.answer = Self.message(for: error)
                        $0.isError = true
                    }
                    $0.isDone = true
                }
            }
            self?.isAnswering = false
            self?.answerStage = nil
        }
    }

    /// Вопрос из меню выделения: имя или слово — спрашиваем сразу, фразу —
    /// подставляем в поле, чтобы читатель дописал, что именно непонятно.
    public nonisolated static func question(about selection: String) -> (text: String, send: Bool) {
        let text = selection.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let words = text.split(separator: " ").count
        if words <= 3 { return (String(localized: "Что известно о «\(text)»?"), true) }
        return ("«\(text)» — ", false)
    }

    public func stopAnswer() {
        answerTask?.cancel()
    }

    public func clearMessages() {
        guard !isAnswering else { return }
        messages = []
    }

    private func update(_ id: UUID, _ change: (inout Message) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[index])
    }

    // MARK: - По ходу чтения

    /// Читатель перешёл в следующую главу: если книгу уже пересказывали,
    /// конспект только что дочитанной главы готовим сразу — следующий пересказ
    /// будет быстрым.
    public func chapterChanged(from previous: Int, to current: Int) {
        guard current == previous + 1, availability.isAvailable, backgroundTask == nil, task == nil || !isWorking,
              let engine, let cache, let limit = reader.recapLimit else { return }
        backgroundTask = Task(priority: .background) { [weak self] in
            if await cache.isStarted {
                try? await engine.prepareChapter(previous, upTo: limit)
            }
            self?.backgroundTask = nil
        }
    }

    /// Закрыли книгу — работу бросаем.
    public func stop() {
        task?.cancel()
        answerTask?.cancel()
        backgroundTask?.cancel()
    }

    static func message(for error: any Error) -> String {
        switch error {
        case RecapError.nothingRead:
            return String(localized: "Пересказывать пока нечего: вы в самом начале книги.")
        case RecapError.chapterNotRead:
            return String(localized: "Эта глава ещё впереди.")
        case RecapModelError.unsupportedLanguage:
            return String(localized: "Модель на устройстве не понимает язык этой книги.")
        case RecapModelError.refused:
            return String(localized: "Модель отказалась отвечать на этот текст.")
        case RecapModelError.contextOverflow:
            return String(localized: "Слишком много текста для модели на устройстве.")
        case RecapModelError.unavailable:
            return RecapModels.systemAvailability.message
        case RecapModelError.other(let text):
            return text
        default:
            return error.localizedDescription
        }
    }
}
