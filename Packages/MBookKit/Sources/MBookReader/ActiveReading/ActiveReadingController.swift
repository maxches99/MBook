import Foundation
import MBookExport
import MBookLibrary
import MBookTypeset
import Observation

/// Активное чтение открытой книги (ADR-110): включено ли, какая глава дочитана,
/// вопросы и карты в фоне, карточка «Проверь себя», ответы и повторение.
/// Один на сцену читалки.
@MainActor
@Observable
public final class ActiveReadingController {
    /// Карточка «Проверь себя» над страницей.
    public struct Card: Identifiable, Equatable, Sendable {
        public let spine: Int
        /// Повторение: вопросы со сроком, а не вопросы главы.
        public let reviewIDs: [String]?
        /// Свёрнута в плашку «Проверь себя» — вопросы раскрываются по нажатию:
        /// карточка не встаёт поперёк чтения сама.
        public var expanded: Bool
        public var id: String { reviewIDs == nil ? "chapter-\(spine)" : "review" }
    }

    public private(set) var state = ActiveReadingState()
    public private(set) var availability: RecapAvailability
    public private(set) var isLoaded = false
    /// Карточка на экране; nil — нет.
    public private(set) var card: Card?
    /// Главы, по которым сейчас готовятся вопросы.
    public private(set) var preparing: Set<Int> = []
    /// Карты, которые строятся.
    public private(set) var building: Set<Int> = []
    /// Вопросы, ответ на которые сейчас оценивается.
    public private(set) var grading: Set<String> = []
    /// Модель не оценила ответ (нет её или ответила не по формату) — оценку
    /// просим у читателя; ответ ждёт здесь.
    public private(set) var selfGrade: [String: (answer: String, byVoice: Bool)] = [:]
    /// Ошибка последней фоновой работы — для листа.
    public private(set) var lastError: String?
    /// После каждого ответа: план уведомления о повторении переставляет оболочка.
    public var onReviewChanged: (() -> Void)?

    public let reader: ReaderViewModel
    private let model: (any RecapLanguageModel)?
    private var engine: ActiveReadingEngine?
    private var completion = ChapterCompletion()
    private var lengths: [Int: Int] = [:]
    /// Фоновая работа идёт по одной: модель одна, а читатель листает дальше.
    private var queue: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    private var stopped = false

    public init(reader: ReaderViewModel) {
        self.reader = reader
        model = RecapModels.system()
        availability = RecapModels.systemAvailability
    }

    /// Пункт меню показываем, если модель на этом устройстве хоть когда-то будет.
    public var isVisible: Bool { !availability.isHidden }

    public var isOn: Bool { state.isOn }

    /// Предложить включить: книга похожа на нон-фикшн, читатель ещё не решал.
    public var shouldSuggest: Bool {
        isLoaded && isVisible && state.isEnabled == nil && !state.suggestionDismissed
            && NonfictionGenre.isLikely(tags: reader.record.tags ?? [])
    }

    // MARK: - Загрузка

    /// Прочитать состояние книги и подготовить движок. Зовём, когда книга открылась.
    public func load() async {
        state = await reader.store.activeReading(for: reader.record.id)
        isLoaded = true
        if state.isOn {
            await refresh()
            prepareCurrent()
        }
    }

    /// Модель и язык книги — как у пересказа: книга на языке, которого модель не
    /// знает, — честная причина вместо пустых вопросов.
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
        case .answer(let language):
            availability = .available
            if engine == nil || engine?.language != language {
                let cache = ActiveReadingCache(book: reader.record.layoutKey)
                engine = ActiveReadingEngine(book: reader.recapBook(language: bookLanguage ?? language), model: model,
                                             cache: cache, language: language)
            }
            if state.language != language {
                state.language = language
                save()
            }
        }
    }

    // MARK: - Включение

    public func setEnabled(_ on: Bool) {
        state.isEnabled = on
        if !on { card = nil }
        save()
        guard on else {
            queue?.cancel()
            queue = nil
            return
        }
        Task {
            await refresh()
            prepareCurrent()
        }
    }

    /// «Не надо» на предложении: больше не предлагать; включить можно из меню.
    public func dismissSuggestion() {
        state.suggestionDismissed = true
        save()
    }

    // MARK: - По ходу чтения

    /// Место чтения сдвинулось: запомнить, докуда видна глава. Последняя глава
    /// дочитана, когда виден её конец.
    public func positionChanged() {
        guard state.isOn, let limit = reader.recapLimit else { return }
        let spine = limit.spineIndex
        guard let length = lengths[spine] else {
            Task {
                lengths[spine] = await reader.search.chapterText(at: spine).utf16.count
                positionChanged()
            }
            return
        }
        guard length > 0 else { return }
        completion.note(spine: spine, fraction: Double(limit.offset) / Double(length))
        if completion.finishedLast(spine: spine, chapterCount: reader.spineSizes.count, length: length),
           !state.finished.contains(spine) {
            finish(spine)
        }
    }

    /// Переход в другую главу: дочитанная — карточка, новая — готовить вопросы заранее.
    public func chapterChanged(from old: Int, to new: Int) {
        guard state.isOn else { return }
        if completion.finished(leaving: old, to: new, length: lengths[old] ?? 0) {
            finish(old)
        }
        prepare(new)
    }

    /// Глава дочитана: отметить, показать вопросы (если их ещё не показывали) и
    /// построить карту.
    func finish(_ spine: Int) {
        state.finished.insert(spine)
        save()
        let title = reader.title(forSpineIndex: spine)
        enqueue { [weak self] engine in
            let questions = try await engine.questions(spine: spine)
            guard let self else { return }
            self.store(questions, spine: spine, title: title)
            if let chapter = self.state.chapter(spine), chapter.presentedAt == nil, !chapter.dismissed,
               chapter.questions.contains(where: \.isOpen), self.card == nil {
                self.present(spine)
            }
            let map = try await engine.map(spine: spine, title: title)
            self.state.setMap(map)
            self.save()
        }
    }

    /// Вопросы и карту главы — заранее, пока её читают. Показываются они только
    /// после конца главы.
    func prepare(_ spine: Int) {
        guard spine >= 0, spine < reader.spineSizes.count else { return }
        let title = reader.title(forSpineIndex: spine)
        enqueue { engine in
            _ = try await engine.questions(spine: spine)
            _ = try await engine.map(spine: spine, title: title)
        }
    }

    private func prepareCurrent() {
        guard state.isOn else { return }
        prepare(reader.position.spineIndex)
    }

    private func store(_ questions: [QuizQuestion], spine: Int, title: String) {
        guard !questions.isEmpty else { return }
        state.setQuestions(questions, spine: spine, title: title)
        save()
    }

    /// Работа с моделью — по одной, в фоне.
    private func enqueue(_ work: @escaping @MainActor (ActiveReadingEngine) async throws -> Void) {
        guard !stopped else { return }
        let previous = queue
        queue = Task(priority: .utility) { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            if self.engine == nil { await self.refresh() }
            guard let engine = self.engine else { return }
            do {
                try await work(engine)
            } catch is CancellationError {
            } catch {
                self.lastError = RecapController.message(for: error)
            }
        }
    }

    // MARK: - Карточка

    public func present(_ spine: Int, expanded: Bool = false) {
        state.updateChapter(spine) { $0.presentedAt = $0.presentedAt ?? Date() }
        card = Card(spine: spine, reviewIDs: nil, expanded: expanded)
        save()
    }

    /// «Проверь себя» по главе из листа: вопросы уже есть — сразу, нет — готовим.
    public func openQuiz(_ spine: Int) {
        if let chapter = state.chapter(spine), !chapter.questions.isEmpty {
            present(spine, expanded: true)
            return
        }
        let title = reader.title(forSpineIndex: spine)
        preparing.insert(spine)
        enqueue { [weak self] engine in
            defer { self?.preparing.remove(spine) }
            let questions = try await engine.questions(spine: spine)
            guard let self else { return }
            if questions.isEmpty {
                self.lastError = String(localized: "Вопросов по этой главе не получилось: в ней мало текста или модель не нашла, о чём спросить.")
            } else {
                self.store(questions, spine: spine, title: title)
                self.present(spine, expanded: true)
            }
        }
    }

    /// Повторение вопросов этой книги, срок которых настал.
    public func openReview() {
        let ids = due.map(\.id)
        guard !ids.isEmpty else { return }
        card = Card(spine: -1, reviewIDs: ids, expanded: true)
    }

    public func expandCard() {
        card?.expanded = true
    }

    /// Свернуть в плашку — «Показать в тексте»: страница должна быть видна.
    public func collapseCard() {
        card?.expanded = false
    }

    /// Закрыть карточку. Не ответив ни на один вопрос главы — второй раз сама не покажется.
    public func closeCard() {
        if let card, card.reviewIDs == nil, let chapter = state.chapter(card.spine), !chapter.questions.contains(where: \.isAnswered) {
            state.updateChapter(card.spine) { $0.dismissed = true }
            save()
        }
        card = nil
    }

    /// Вопросы карточки по порядку.
    public func records(for card: Card) -> [QuizRecord] {
        if let ids = card.reviewIDs { return ids.compactMap(state.record) }
        return state.chapter(card.spine)?.questions ?? []
    }

    // MARK: - Ответ

    public func submit(_ id: String, answer: String, byVoice: Bool = false) {
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let record = state.record(id), !grading.contains(id) else { return }
        grading.insert(id)
        Task {
            defer { grading.remove(id) }
            var grade: ActiveReadingParser.Grade?
            if let trivial = ActiveReadingParser.trivialVerdict(answer) {
                grade = trivial
            } else if let engine {
                do {
                    grade = try await engine.grade(record.question, answer: answer)
                } catch {
                    lastError = RecapController.message(for: error)
                }
            }
            if let grade {
                self.record(id, answer: answer, verdict: grade.verdict, explanation: grade.explanation, byVoice: byVoice)
            } else {
                selfGrade[id] = (answer, byVoice)
            }
        }
    }

    /// Оценка от читателя: модели нет или её ответ не разобрался.
    public func gradeSelf(_ id: String, verdict: QuizVerdict) {
        guard let pending = selfGrade.removeValue(forKey: id) else { return }
        record(id, answer: pending.answer, verdict: verdict, explanation: "", byVoice: pending.byVoice)
    }

    func record(_ id: String, answer: String, verdict: QuizVerdict, explanation: String, byVoice: Bool) {
        state.recordAnswer(id, answer: answer, verdict: verdict, explanation: explanation, at: Date(), byVoice: byVoice)
        save()
        onReviewChanged?()
    }

    public func skip(_ id: String) {
        state.update(id) { $0.skipped = true }
        save()
    }

    // MARK: - Карта и прочитанное

    /// Прочитанные главы (позади места чтения или дочитанные) — по ним листы.
    public var readSpines: [Int] {
        let limit = reader.recapLimit?.spineIndex ?? 0
        return Array(Set((0..<min(limit, reader.spineSizes.count)).map { $0 } + state.finished)).sorted()
    }

    /// Карты прочитанных глав. Карта главы впереди места чтения не покажется,
    /// даже если уже построена заранее.
    public var visibleMaps: [ArgumentMap] {
        let read = Set(readSpines)
        return state.maps.filter { read.contains($0.spine) }
    }

    public func buildMap(_ spine: Int) {
        guard !building.contains(spine) else { return }
        let title = reader.title(forSpineIndex: spine)
        building.insert(spine)
        enqueue { [weak self] engine in
            defer { self?.building.remove(spine) }
            let map = try await engine.map(spine: spine, title: title)
            self?.state.setMap(map)
            self?.save()
        }
    }

    public func title(_ spine: Int) -> String { reader.title(forSpineIndex: spine) }

    /// Перейти к абзацу с подсветкой — «Показать в тексте».
    public func show(_ anchor: TextAnchor) {
        let hit = SearchHit(spineIndex: anchor.spine, characterOffset: anchor.offset, length: max(anchor.length, 1),
                            snippet: "", highlight: NSRange(location: 0, length: 0))
        Task { await reader.go(to: hit) }
    }

    // MARK: - Повторение и статистика

    /// Вопросы этой книги на сегодня.
    public var due: [QuizRecord] {
        ComprehensionReview.due([(reader.record.id, state)], limit: .max).map(\.record)
    }

    public var stats: ComprehensionStats { ComprehensionStats(state: state) }

    /// Markdown раздела для «Поделиться».
    public func markdown() -> String {
        let reader = reader
        let lines = ["# \(reader.record.title)"] + ActiveReadingMarkdown.lines(state) { reader.title(forSpineIndex: $0) }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Диск

    private func save() {
        let snapshot = state
        let store = reader.store
        let id = reader.record.id
        let previous = saving
        saving = Task {
            await previous?.value
            await store.saveActiveReading(snapshot, for: id)
        }
    }

    /// Закрыли книгу — фоновую работу бросаем; кэш останется.
    public func stop() {
        stopped = true
        queue?.cancel()
        queue = nil
    }
}
