import Foundation
import MBookTypeset
import Observation

/// Быстрое чтение по слову (ADR-079): слова по одному в центре экрана в заданном
/// темпе. Начинается с места на странице, по выходу место в книге — текущее слово.
/// Главы режутся в кадры по одной (`RapidTokenizer`), следующая готовится заранее.
/// С чтением вслух и автолистанием не совмещается: перед стартом они выключаются.
@MainActor
@Observable
public final class RapidReadingController {
    public enum State: Sendable, Equatable { case idle, loading, running, paused }

    public private(set) var state: State = .idle
    public var isActive: Bool { state != .idle }

    /// Кадры главы, которая идёт.
    public private(set) var plan: RapidPlan?
    public private(set) var index = 0
    public var frame: RapidFrame? {
        guard let plan, plan.frames.indices.contains(index) else { return nil }
        return plan.frames[index]
    }

    /// Темп, слов в минуту.
    public private(set) var wordsPerMinute = RapidTiming.defaultWordsPerMinute
    /// Темп взят из статистики чтения, а не выбран читателем.
    public private(set) var paceFromStats = false
    public private(set) var chapterTitle = ""
    /// Дошли до конца книги — стоим на последнем слове.
    public private(set) var reachedEnd = false
    /// Удержание: показан абзац с текущим словом, кадры стоят.
    public private(set) var showsContext = false

    public var progress: Double { plan?.progress(at: index) ?? 0 }
    public var context: (text: String, range: NSRange)? { plan?.context(of: index) }

    /// Экран не гаснет, пока слова идут. На iPhone это выполняет читалка
    /// (`isIdleTimerDisabled`), на Mac — сам контроллер.
    public var holdsScreenOn: Bool { state == .running }

    /// Перед стартом: чтение вслух, «читать и слушать», автолистание — выключаются.
    @ObservationIgnored public var onWillStart: (() -> Void)?

    @ObservationIgnored private weak var model: ReaderViewModel?
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// Номер кадра от последнего продолжения — для разгона.
    @ObservationIgnored private var warmupStep = 0
    @ObservationIgnored private var lastActivity = Date.distantPast
    @ObservationIgnored private var nextPlan: (spine: Int, task: Task<RapidPlan?, Never>)?
    @ObservationIgnored private var resumesAfterContext = false
    #if os(macOS)
    @ObservationIgnored private var screenActivity: NSObjectProtocol?
    #endif

    /// Темп, выбранный читателем руками: дальше начинаем с него, а не со статистики.
    private static let speedKey = "rapidReading.wordsPerMinute"
    /// Как часто кадры отмечаются в статистике как действие читателя.
    private static let activityInterval: TimeInterval = 5

    public init(model: ReaderViewModel) {
        self.model = model
    }

    // MARK: - Старт и выход

    /// С текущего места на странице: якорь чтения (ADR-004), а не начало страницы.
    public func start() async {
        guard state == .idle, let model, let locator = model.handoffLocator else { return }
        onWillStart?()
        state = .loading
        reachedEnd = false
        showsContext = false
        model.beginRapidReading()
        var spine = locator.spineIndex
        var loaded = await makePlan(spine: spine)
        var offset = locator.characterOffset
        // Глава без слов (обложка без подписи) — со следующей.
        while let current = loaded, current.isEmpty, let next = model.nextReadingSpine(after: spine) {
            spine = next
            offset = 0
            loaded = await makePlan(spine: spine)
        }
        guard state == .loading, let plan = loaded, !plan.isEmpty else {
            if state == .loading { await stop() }
            return
        }
        self.plan = plan
        index = plan.frameIndex(atPlainOffset: offset)
        chapterTitle = model.title(forSpineIndex: spine)
        if let saved = UserDefaults.standard.object(forKey: Self.speedKey) as? Int {
            wordsPerMinute = RapidTiming.clamp(saved)
            paceFromStats = false
        } else if let pace = RapidTiming.wordsPerMinute(
            charactersPerSecond: model.charactersPerSecond, charactersPerWord: plan.charactersPerWord
        ) {
            wordsPerMinute = pace
            paceFromStats = true
        } else {
            wordsPerMinute = RapidTiming.defaultWordsPerMinute
            paceFromStats = false
        }
        state = .running
        warmupStep = 0
        lastActivity = Date()
        schedule()
        updateScreenLock()
    }

    /// Выход: место в книге — слово, на котором стоим.
    public func stop() async {
        guard state != .idle else { return }
        timer?.cancel()
        timer = nil
        nextPlan?.task.cancel()
        nextPlan = nil
        let target = frame.flatMap { frame in plan.map { ($0.spineIndex, frame.plainOffset) } }
        state = .idle
        showsContext = false
        updateScreenLock()
        model?.endRapidReading()
        if let target { await model?.reveal(spine: target.0, plainOffset: target.1) }
        plan = nil
        index = 0
        reachedEnd = false
    }

    /// Читалку закрывают, не выходя из режима: время дочитано, место не трогаем —
    /// книга уже закрывается.
    public func abandon() {
        guard state != .idle else { return }
        timer?.cancel()
        timer = nil
        nextPlan?.task.cancel()
        nextPlan = nil
        state = .idle
        showsContext = false
        updateScreenLock()
        model?.endRapidReading()
        plan = nil
    }

    // MARK: - Пауза

    public func pause() {
        guard state == .running else { return }
        timer?.cancel()
        timer = nil
        state = .paused
        model?.pauseTracking()
        updateScreenLock()
    }

    public func resume() {
        guard state == .paused, !reachedEnd else { return }
        state = .running
        warmupStep = 0
        model?.resumeTracking()
        schedule()
        updateScreenLock()
    }

    public func togglePause() {
        switch state {
        case .running: pause()
        case .paused: resume()
        case .idle, .loading: break
        }
    }

    /// Удержание: абзац с текущим словом, пока держат; отпустили — дальше, если шли.
    public func showContext(_ shown: Bool) {
        guard isActive, shown != showsContext else { return }
        if shown {
            resumesAfterContext = state == .running
            pause()
            showsContext = true
        } else {
            showsContext = false
            if resumesAfterContext { resume() }
            resumesAfterContext = false
        }
    }

    // MARK: - Темп

    public func setSpeed(_ value: Int) {
        let clamped = RapidTiming.clamp(value)
        guard clamped != wordsPerMinute else { return }
        wordsPerMinute = clamped
        paceFromStats = false
        UserDefaults.standard.set(clamped, forKey: Self.speedKey)
    }

    /// Быстрее или медленнее на шаг — кнопками, +/− и стрелками.
    public func adjustSpeed(faster: Bool) {
        let step = RapidTiming.step
        let snapped = (wordsPerMinute + (faster ? step : -step)) / step * step
        setSpeed(faster ? max(snapped, wordsPerMinute + 1) : snapped)
    }

    // MARK: - Навигация

    /// Свайп: на фразу вперёд или назад, через границу главы.
    public func stepPhrase(forward: Bool) async {
        guard state != .idle, state != .loading, let plan else { return }
        if forward {
            if let next = plan.nextPhrase(from: index) {
                index = next
            } else if let following = await loadPlan(after: plan.spineIndex) {
                switchTo(following, at: 0)
            } else {
                return
            }
        } else {
            if let previous = plan.previousPhrase(from: index) {
                index = previous
            } else if index > 0 {
                index = 0
            } else if let preceding = await loadPlan(before: plan.spineIndex) {
                switchTo(preceding, at: preceding.phraseStart(containing: preceding.frames.count - 1))
            } else {
                return
            }
        }
        reachedEnd = false
        warmupStep = 0
        if state == .running { schedule() }
    }

    // MARK: - Ход

    private func schedule() {
        timer?.cancel()
        guard state == .running, let frame else { return }
        let seconds = RapidTiming.seconds(for: frame, wordsPerMinute: wordsPerMinute) * RapidTiming.warmup(warmupStep)
        warmupStep += 1
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.advance()
        }
    }

    private func advance() async {
        guard state == .running, let plan else { return }
        let now = Date()
        if now.timeIntervalSince(lastActivity) >= Self.activityInterval {
            lastActivity = now
            model?.noteRapidActivity()
        }
        if index + 1 < plan.frames.count {
            index += 1
            prefetchIfNeeded()
            schedule()
            return
        }
        guard let following = await loadPlan(after: plan.spineIndex) else {
            // Конец книги: стоим на последнем слове.
            guard state == .running else { return }
            reachedEnd = true
            timer = nil
            state = .paused
            model?.pauseTracking()
            updateScreenLock()
            return
        }
        guard state != .idle, self.plan?.spineIndex == plan.spineIndex else { return }
        switchTo(following, at: 0)
        schedule()
    }

    private func switchTo(_ plan: RapidPlan, at index: Int) {
        self.plan = plan
        self.index = min(max(index, 0), max(plan.frames.count - 1, 0))
        chapterTitle = model?.title(forSpineIndex: plan.spineIndex) ?? ""
        if let next = nextPlan, next.spine <= plan.spineIndex {
            next.task.cancel()
            nextPlan = nil
        }
    }

    /// Следующая глава режется заранее, пока до конца этой меньше 60 кадров.
    private func prefetchIfNeeded() {
        guard let plan, nextPlan == nil, plan.frames.count - index < 60,
              let model, let spine = model.nextReadingSpine(after: plan.spineIndex) else { return }
        nextPlan = (spine, Task { [weak self] in await self?.makePlan(spine: spine) })
    }

    /// Ближайшая непустая глава после `spine`.
    private func loadPlan(after spine: Int) async -> RapidPlan? {
        guard let model else { return nil }
        var next = model.nextReadingSpine(after: spine)
        while let candidate = next {
            let loaded: RapidPlan?
            if let next = nextPlan, next.spine == candidate {
                loaded = await next.task.value
                nextPlan = nil
            } else {
                loaded = await makePlan(spine: candidate)
            }
            if let loaded, !loaded.isEmpty { return loaded }
            next = model.nextReadingSpine(after: candidate)
        }
        return nil
    }

    /// Ближайшая непустая глава до `spine`.
    private func loadPlan(before spine: Int) async -> RapidPlan? {
        var previous = model?.previousReadingSpine(before: spine)
        while let candidate = previous {
            if let loaded = await makePlan(spine: candidate), !loaded.isEmpty { return loaded }
            previous = model?.previousReadingSpine(before: candidate)
        }
        return nil
    }

    /// Глава — в кадры, не на главном потоке: «Война и мир» режется по главам, а
    /// глава в сотню тысяч знаков — это токенизатор и словарь переносов.
    private func makePlan(spine: Int) async -> RapidPlan? {
        guard let model, let typeset = await model.typesetChapter(at: spine) else { return nil }
        let language = model.textLanguage
        return await Task.detached(priority: .userInitiated) {
            RapidTokenizer.plan(spineIndex: spine, paragraphs: RapidSource.paragraphs(of: typeset), language: language)
        }.value
    }

    private func updateScreenLock() {
        #if os(macOS)
        if holdsScreenOn, screenActivity == nil {
            screenActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Быстрое чтение"
            )
        } else if !holdsScreenOn, let activity = screenActivity {
            ProcessInfo.processInfo.endActivity(activity)
            screenActivity = nil
        }
        #endif
    }
}
