import Foundation
import MBookLibrary
import MBookReader
import MBookTypeset
import Observation
#if os(iOS)
import UIKit
#endif

/// Ход калибровки на экране (ADR-106): отрывок → вопросы и оценка → следующий.
/// Подбор и итог считает `CalibrationPlanner`; здесь — время, прерывания, сохранение
/// после каждого отрывка (закрыли экран — продолжится с того же места) и вопросы
/// от модели к отрывкам из книги.
@MainActor
@Observable
final class CalibrationController {
    enum Phase: Equatable {
        case intro
        case preparing
        case reading(CalibrationPassage, CalibrationPlanner.Step)
        case questions(CalibrationPassage, CalibrationPlanner.Step, seconds: Double)
        case paused
        case result(CalibrationResult)
    }

    let context: TypographyContext
    private(set) var phase: Phase = .intro
    private(set) var session: CalibrationSessionRecord?
    /// Ответы на вопросы текущего отрывка: номер варианта по вопросу.
    var choices: [Int: Int] = [:]
    var comfort: CalibrationComfort?
    private var readingStarted: Date?
    private let calibration: TypographyCalibration
    private var questionTask: Task<Void, Never>?
    private(set) var error: String?

    init(context: TypographyContext, calibration: TypographyCalibration = .shared) {
        self.context = context
        self.calibration = calibration
        session = calibration.session(for: context)
    }

    var hasSavedSession: Bool { session?.trials.isEmpty == false }

    // MARK: - Начало

    /// Новая сессия: сетка вокруг нынешних настроек, отрывки из источника.
    func begin(settings: ReaderSettings, source: CalibrationSource, store: LibraryStore) async {
        phase = .preparing
        error = nil
        var passages: [CalibrationPassage]
        var title = source.title
        switch source {
        case .builtIn(let language):
            passages = CalibrationLibrary.passages(language: language).shuffled()
        case .book(let id, let name):
            guard let record = await store.book(id: id), let found = await CalibrationSources.bookPassages(record, store: store) else {
                error = String(localized: "Из этой книги отрывки не набрались — возьмите встроенные тексты.")
                phase = .intro
                return
            }
            passages = found
            title = name
        }
        let device: TypographyContext = context == .night ? Self.deviceContext : context
        let grid = CalibrationGrid.around(settings, device: device, fonts: CalibrationSources.candidateFonts(for: passages))
        let start = grid.variant(nearest: TypographySet(settings))
        let record = CalibrationSessionRecord(context: context, grid: grid, start: start, passages: passages, sourceTitle: title)
        session = record
        calibration.store(record)
        generateQuestions()
        advance()
    }

    /// Продолжить сохранённую сессию.
    func resume() {
        guard session != nil else { return }
        generateQuestions()
        advance()
    }

    func discard() {
        questionTask?.cancel()
        calibration.discardSession(for: context)
        session = nil
        phase = .intro
    }

    /// Устройство, на котором идёт калибровка.
    static var deviceContext: TypographyContext {
        #if os(macOS)
        .mac
        #else
        UIDeviceIdiom.isPad ? .pad : .phone
        #endif
    }

    // MARK: - Ход

    /// Следующий отрывок или итог.
    private func advance() {
        guard let session else { return }
        choices = [:]
        comfort = nil
        if let step = session.planner.next(after: session.trials), let passage = session.nextPassage {
            readingStarted = Date()
            phase = .reading(passage, step)
        } else {
            finish()
        }
    }

    /// «Прочитал».
    func doneReading() {
        guard case .reading(let passage, let step) = phase, let started = readingStarted else { return }
        let seconds = Date().timeIntervalSince(started)
        // Вопросы к отрывку из книги могли дойти, пока его читали.
        let current = session?.passages.first { $0.id == passage.id } ?? passage
        phase = .questions(current, step, seconds: seconds)
    }

    /// Ответы и оценка — записать отрывок и дальше.
    func submit() {
        guard case .questions(let passage, let step, let seconds) = phase, var session else { return }
        let answers: [Bool]? = passage.questions.isEmpty ? nil
            : passage.questions.enumerated().map { index, question in choices[index] == question.correct }
        session.trials.append(CalibrationTrial(
            variant: step.variant, passageID: passage.id, characters: passage.characters, seconds: seconds,
            answers: answers, comfort: comfort, warmup: step.isWarmup
        ))
        self.session = session
        calibration.store(session)
        advance()
    }

    /// Пауза или уход из приложения посреди отрывка: отрывок не считается.
    func interrupt() {
        guard case .reading(let passage, let step) = phase, var session, let started = readingStarted else { return }
        session.trials.append(CalibrationTrial(
            variant: step.variant, passageID: passage.id, characters: passage.characters,
            seconds: Date().timeIntervalSince(started), interrupted: true, warmup: step.isWarmup
        ))
        self.session = session
        calibration.store(session)
        phase = .paused
    }

    func continueAfterPause() {
        advance()
    }

    /// Закончить раньше: итог по тому, что уже прочитано.
    func finishEarly() {
        finish()
    }

    private func finish() {
        questionTask?.cancel()
        guard let session else { return }
        let report = CalibrationReport.make(planner: session.planner, trials: session.trials)
        let result = CalibrationResult(
            context: context, sourceTitle: session.sourceTitle, report: report,
            seconds: session.trials.reduce(0) { $0 + $1.seconds }
        )
        calibration.finish(session, result: result)
        self.session = nil
        phase = .result(result)
    }

    var progress: (done: Int, left: Int, minutes: Int) {
        guard let session else { return (0, 0, 0) }
        let left = session.planner.remainingEstimate(after: session.trials)
        let minutes = Int((Double(left) * session.averageTrialSeconds / 60).rounded(.up))
        return (session.trials.count, left, max(minutes, left > 0 ? 1 : 0))
    }

    // MARK: - Вопросы от модели

    /// У отрывков из книги вопросов нет — их пишет модель на устройстве, заранее и по
    /// очереди, пока человек читает. Модели нет — отрывки без вопросов.
    private func generateQuestions() {
        guard let session, session.passages.contains(where: { $0.questions.isEmpty }),
              RecapModels.systemAvailability.isAvailable, let model = RecapModels.system() else { return }
        let supported = RecapModels.supportedLanguages
        questionTask?.cancel()
        questionTask = Task { [weak self] in
            let shown = Set(session.trials.map(\.passageID))
            for passage in session.passages where passage.questions.isEmpty && !shown.contains(passage.id) {
                guard !Task.isCancelled else { return }
                guard supported.contains(RecapLanguages.code(passage.language)) else { continue }
                let questions = await CalibrationQuiz.questions(for: passage, model: model)
                guard !questions.isEmpty else { continue }
                self?.attach(questions, to: passage.id)
            }
        }
    }

    private func attach(_ questions: [CalibrationQuestion], to passageID: String) {
        guard var session, let index = session.passages.firstIndex(where: { $0.id == passageID }) else { return }
        session.passages[index].questions = questions
        self.session = session
        calibration.store(session)
    }
}

/// iPad или iPhone — без UIKit в общей логике.
enum UIDeviceIdiom {
    @MainActor static var isPad: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }
}

