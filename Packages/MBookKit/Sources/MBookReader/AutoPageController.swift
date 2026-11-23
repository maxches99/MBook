import Foundation
import MBookTypeset
import Observation

/// Сколько держать страницу при автолистании: знаки страницы на личный темп
/// читателя плюс фиксированное время на каждую картинку. Чистая функция —
/// проверяется тестами без часов и без экрана.
public enum AutoPageTiming {
    /// Темп, пока своего нет: около 900 знаков в минуту — неторопливое чтение.
    /// Быстрее — кнопкой в плашке, а статистика тем временем узнает настоящий.
    public static let defaultCharactersPerSecond: Double = 15
    /// Картинку разглядывают, а не читают: её время от темпа не зависит.
    public static let secondsPerImage: Double = 5
    /// Меньше 3 секунд на страницу статистика считает пролистыванием (ADR-019) —
    /// автолистание не должно так выглядеть.
    public static let minimumSeconds: Double = 4
    /// Статистика засчитывает между событиями не больше 4 минут (`ReadingTracker.idleCap`):
    /// страница дольше оборвала бы учёт времени.
    public static let maximumSeconds: Double = 180
    /// Шаг «быстрее/медленнее» — 10 %.
    public static let speedStep: Double = 0.1
    public static let speedRange: ClosedRange<Double> = 0.3...3

    /// Секунд на экран. `speed` — поправка читателя к темпу: 1,1 — на 10 % быстрее.
    public static func seconds(
        characters: Int, images: Int, charactersPerSecond: Double?, speed: Double = 1
    ) -> Double {
        let pace = (charactersPerSecond.flatMap { $0 > 0 ? $0 : nil } ?? defaultCharactersPerSecond)
            * min(max(speed, speedRange.lowerBound), speedRange.upperBound)
        let text = Double(max(characters, 0)) / pace
        let pictures = Double(max(images, 0)) * secondsPerImage
        return min(max(text + pictures, minimumSeconds), maximumSeconds)
    }

    /// Знаки и картинки диапазона главы. Знаки — как в статистике: без мягких
    /// переносов, но с пробелами; символ-заместитель картинки знаком не считается.
    public static func content(of chapter: TypesetChapter, in range: NSRange) -> (characters: Int, images: Int) {
        let end = range.location + range.length
        let images = chapter.images.keys.filter { $0 >= range.location && $0 < end }.count
        let characters = chapter.plainOffset(for: end) - chapter.plainOffset(for: range.location) - images
        return (max(characters, 0), images)
    }
}

/// Автолистание в темпе читателя: страница держится столько, сколько читатель
/// читал бы её сам, и перелистывается. Пауза — от касания, выделения, листов и
/// ухода в фон; продолжение — тапом. С чтением вслух не совмещается: страницы
/// листают или голос, или темп.
@MainActor
@Observable
public final class AutoPageController {
    public enum State: Sendable, Equatable { case idle, running, paused }

    public private(set) var state: State = .idle
    public var isActive: Bool { state != .idle }

    /// Поправка к темпу на этот раз: 1,1 — на 10 % быстрее. Не запоминается:
    /// перелистанные страницы идут в статистику, и темп в следующий раз уже её учтёт.
    public private(set) var speed: Double = 1

    /// Остановиться на последней странице главы, а не уходить в следующую.
    public var stopsAtChapterEnd: Bool = UserDefaults.standard.bool(forKey: "autoPage.stopsAtChapterEnd") {
        didSet { UserDefaults.standard.set(stopsAtChapterEnd, forKey: "autoPage.stopsAtChapterEnd") }
    }

    /// Не гасить экран, пока страницы листаются сами.
    public var keepsScreenOn: Bool = UserDefaults.standard.object(forKey: "autoPage.keepsScreenOn") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(keepsScreenOn, forKey: "autoPage.keepsScreenOn")
            updateScreenLock()
        }
    }

    /// Экран должен гореть: режим идёт и читатель этого хочет. На iPhone это
    /// выполняет читалка (`isIdleTimerDisabled`), на Mac — сам контроллер.
    public var holdsScreenOn: Bool { state == .running && keepsScreenOn }

    /// Сколько держится текущая страница, секунд.
    public private(set) var pageDuration: Double = AutoPageTiming.minimumSeconds
    /// Время страницы до последней паузы.
    @ObservationIgnored private var elapsedBeforePause: Double = 0
    /// С какого момента страница идёт без пауз; nil — стоим.
    public private(set) var runningSince: Date?

    /// Как перелистнуть: читалка iPhone листает с анимацией. Без неё — сразу моделью.
    @ObservationIgnored public var turnPage: (() -> Void)?

    @ObservationIgnored private weak var model: ReaderViewModel?
    @ObservationIgnored private weak var readAloud: ReadAloudController?
    /// Темп на момент включения: иначе перелистанные автолистанием страницы
    /// сдвигали бы темп текущей сессии, а он — время следующей страницы.
    @ObservationIgnored private var basePace: Double?
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// Перелистнули сами и ждём, пока позиция сменится.
    @ObservationIgnored private var awaitingTurn = false
    #if os(macOS)
    @ObservationIgnored private var screenActivity: NSObjectProtocol?
    #endif

    /// Перед стартом: «читать и слушать» (ADR-049) тоже листает сам — выключается.
    @ObservationIgnored public var onWillStart: (() -> Void)?

    public init(model: ReaderViewModel, readAloud: ReadAloudController? = nil) {
        self.model = model
        self.readAloud = readAloud
        // Чтение вслух и автолистание друг друга выключают.
        readAloud?.onWillStart = { [weak self] in self?.stop() }
    }

    // MARK: - Управление

    public func start() {
        guard let model, model.visibleRange != nil else { return }
        if readAloud?.isActive == true { readAloud?.stop() }
        onWillStart?()
        basePace = model.charactersPerSecond
        speed = 1
        state = .running
        restartPage()
        updateScreenLock()
        SleepCenter.shared.begin(self)
    }

    public func toggle() {
        isActive ? stop() : start()
    }

    public func stop() {
        guard state != .idle else { return }
        SleepCenter.shared.end(self)
        timer?.cancel()
        timer = nil
        awaitingTurn = false
        runningSince = nil
        elapsedBeforePause = 0
        state = .idle
        updateScreenLock()
    }

    /// Касание, выделение, лист, фон, звонок: страница замирает там, где была.
    public func pause() {
        guard state == .running else { return }
        SleepCenter.shared.end(self)
        timer?.cancel()
        timer = nil
        if let runningSince { elapsedBeforePause += Date().timeIntervalSince(runningSince) }
        runningSince = nil
        state = .paused
        updateScreenLock()
    }

    public func resume() {
        guard state == .paused else { return }
        state = .running
        schedule()
        updateScreenLock()
        SleepCenter.shared.begin(self)
    }

    public func togglePause() {
        switch state {
        case .running: pause()
        case .paused: resume()
        case .idle: start()
        }
    }

    /// Быстрее или медленнее на 10 %. Пройденная доля страницы сохраняется.
    public func adjustSpeed(faster: Bool) {
        SleepCenter.shared.noteActivity()
        let step = faster ? AutoPageTiming.speedStep : -AutoPageTiming.speedStep
        let new = min(max(((speed + step) * 10).rounded() / 10, AutoPageTiming.speedRange.lowerBound),
                      AutoPageTiming.speedRange.upperBound)
        guard new != speed else { return }
        let fraction = progress(at: Date())
        speed = new
        let duration = currentPageDuration()
        elapsedBeforePause = fraction * duration
        pageDuration = duration
        if state == .running {
            runningSince = Date()
            schedule()
        }
    }

    /// Доля времени страницы, которая прошла, — для полоски под текстом.
    public func progress(at date: Date) -> Double {
        guard isActive, pageDuration > 0 else { return 0 }
        var elapsed = elapsedBeforePause
        if let runningSince { elapsed += date.timeIntervalSince(runningSince) }
        return min(max(elapsed / pageDuration, 0), 1)
    }

    /// Позиция сменилась — нами или читателем: новая страница, время с нуля.
    public func positionChanged() {
        guard isActive else { return }
        awaitingTurn = false
        restartPage()
    }

    // MARK: - Ход

    private func currentPageDuration() -> Double {
        guard let model, let chapter = model.chapter, let range = model.visibleRange else {
            return AutoPageTiming.minimumSeconds
        }
        let content = AutoPageTiming.content(of: chapter.typeset, in: range)
        return AutoPageTiming.seconds(
            characters: content.characters, images: content.images,
            charactersPerSecond: basePace, speed: speed
        )
    }

    private func restartPage() {
        pageDuration = currentPageDuration()
        elapsedBeforePause = 0
        runningSince = nil
        if state == .running { schedule() }
    }

    private func schedule() {
        timer?.cancel()
        runningSince = Date()
        let left = max(pageDuration - elapsedBeforePause, 0)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(left))
            guard !Task.isCancelled else { return }
            self?.pageTimeUp()
        }
    }

    private func pageTimeUp() {
        guard let model, state == .running else { return }
        // Последняя страница главы и «остановиться в конце главы» — стоп.
        if stopsAtChapterEnd, model.pagesLeftInChapter == 0 {
            stop()
            return
        }
        // Последняя страница книги: листнуть — покажется «Конец книги», дальше стоять.
        let isLastScreen = model.pagesLeftInChapter == 0 && model.nextReadingSpine(after: model.position.spineIndex) == nil
        awaitingTurn = true
        if let turnPage {
            turnPage()
        } else {
            Task { await model.goToNextPage() }
        }
        if isLastScreen {
            stop()
            return
        }
        // Страница не перелистнулась (её как раз тянут пальцем) — попробуем ещё раз.
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self, self.awaitingTurn, self.state == .running else { return }
            self.awaitingTurn = false
            self.restartPage()
        }
    }

    private func updateScreenLock() {
        #if os(macOS)
        if holdsScreenOn, screenActivity == nil {
            screenActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Автолистание"
            )
        } else if !holdsScreenOn, let activity = screenActivity {
            ProcessInfo.processInfo.endActivity(activity)
            screenActivity = nil
        }
        #endif
    }
}

// MARK: - «Где я уснул» (ADR-096)

extension AutoPageController: SleepHost {
    public var sleepSubject: SleepSubject {
        SleepSubject(bookID: model?.record.id ?? UUID(), title: model?.title ?? "", kind: .autoPage)
    }

    /// Таймера сна у автолистания нет.
    public var sleepTimerIsSet: Bool { false }

    public func sleepCheckpoint() -> SleepCheckpoint? {
        guard let model, let locator = model.handoffLocator else { return nil }
        return SleepCheckpoint(at: Date(), locator: locator, chapter: model.chapterTitle)
    }

    /// Звука нет — просто пауза; экран погаснет сам, раз его больше не держат.
    public func fadeOutForSleep() { pause() }

    public func cancelSleepFade() {}
}
