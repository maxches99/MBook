import AVFoundation
import MBookDomain
import MBookSpeech
import MBookTypeset
import MediaPlayer
import Observation

/// Чтение вслух в читалке: ведёт синтезатор по главе, подсвечивает звучащее
/// предложение, листает страницы и переходит к следующей главе. Звук играет и
/// с выключенным экраном; пауза и перемотка — с экрана блокировки и наушников.
@MainActor
@Observable
public final class ReadAloudController {
    public private(set) var state: Speaker.State = .idle
    public var isActive: Bool { state != .idle }
    /// Читаем по ролям (ADR-104): реплики — голосами персонажей, слова автора — рассказчиком.
    public private(set) var byRoles = false
    /// Состав и голоса «радиоспектакля» и экспорт в M4B.
    @ObservationIgnored public let roles: RolePlayController
    @ObservationIgnored public let roleExport: RoleExportController

    /// Скорость, запоминается между книгами.
    public private(set) var rate: Double = UserDefaults.standard.object(forKey: "readAloud.rate") as? Double ?? 1

    public static let rates: [Double] = [0.75, 1, 1.25, 1.5, 2]

    /// Таймер сна: остановиться через время или в конце главы.
    public enum SleepTimer: Equatable, Sendable {
        case minutes(Int)
        case endOfChapter
    }

    public private(set) var sleepTimer: SleepTimer?
    /// Когда остановимся по таймеру — для обратного отсчёта в плашке.
    public private(set) var sleepDeadline: Date?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var sleepFade: Task<Void, Never>?

    public func setSleepTimer(_ timer: SleepTimer?) {
        SleepCenter.shared.noteActivity()
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = timer
        sleepDeadline = nil
        defer { PlaybackCenter.shared.changed(self) }
        guard case .minutes(let minutes)? = timer else { return }
        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepDeadline = deadline
        sleepTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(minutes * 60)))
            guard !Task.isCancelled else { return }
            self?.sleepTimerFired()
        }
    }

    /// Таймер сна сработал: сначала — «Где я уснул» (долгая тишина перед таймером), потом стоп.
    private func sleepTimerFired() {
        SleepCenter.shared.end(self, byTimer: true)
        stop()
    }

    @ObservationIgnored private let speaker = Speaker()
    @ObservationIgnored private weak var model: ReaderViewModel?
    /// Книга и глава — для пульта на часах (ADR-093).
    var remoteModel: ReaderViewModel? { model }
    /// Куда читалка пришла сама. Любая другая позиция — читатель перелистнул
    /// или прыгнул по оглавлению: читаем оттуда.
    @ObservationIgnored private var expectedPosition: ReaderViewModel.Position?
    @ObservationIgnored private var turning = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var remoteTargets: [(MPRemoteCommand, Any)] = []
    /// Перед стартом: страницы листает или голос, или автолистание (ADR-052).
    @ObservationIgnored public var onWillStart: (() -> Void)?
    /// Что прозвучало недавно и когда — для отметки момента (ADR-117).
    @ObservationIgnored private var history = SpokenHistory()

    public init(model: ReaderViewModel) {
        self.model = model
        roles = RolePlayController(reader: model)
        roleExport = RoleExportController(reader: model, roles: roles)
        speaker.rate = rate
        speaker.onSentence = { [weak self] sentence in self?.sentenceStarted(sentence) }
        speaker.onFinished = { [weak self] in self?.chapterFinished() }
        speaker.onStateChange = { [weak self] state in
            guard let self else { return }
            self.state = state
            self.updateNowPlaying()
            // Голос зазвучал — прослушивание идёт (ADR-096); паузу и стоп центр узнаёт от нас.
            if state == .speaking { SleepCenter.shared.begin(self) }
        }
        // Правка голоса или ответ модели — текущая фраза переговаривается уже новым голосом.
        roles.onCastChange = { [weak self] in
            guard let self, self.byRoles else { return }
            self.voiceChanged()
        }
    }

    // MARK: - Управление

    public func start(byRoles: Bool = false) {
        guard let model, model.visibleRange != nil else { return }
        let roles = byRoles && RolePlaySettings.isEnabled
        if roles != self.byRoles, isActive { speaker.stop() }
        self.byRoles = roles
        guard roles else { begin(); return }
        // Имена книги и голоса — до первой фразы: «Имена» считаются один раз на книгу.
        Task {
            await self.roles.prepare()
            guard self.byRoles else { return }
            self.begin()
        }
    }

    private func begin() {
        onWillStart?()
        activateAudio()
        registerRemoteCommands()
        speakFromVisible()
        PlaybackCenter.shared.activate(self)
    }

    public func togglePause() {
        switch state {
        case .speaking:
            SleepCenter.shared.end(self, byUser: true)
            history.pausedAt = Date()
            speaker.pause()
        case .paused:
            speaker.volume = 1
            history.pausedAt = nil
            speaker.resume()
        case .idle: start(byRoles: byRoles)
        }
    }

    public func stop() {
        SleepCenter.shared.end(self)
        sleepFade?.cancel()
        sleepFade = nil
        speaker.volume = 1
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = nil
        sleepDeadline = nil
        speaker.stop()
        byRoles = false
        roles.stop()
        model?.speechRange = nil
        expectedPosition = nil
        history.reset()
        unregisterRemoteCommands()
        PlaybackCenter.shared.resign(self)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    public func skip(forward: Bool) {
        SleepCenter.shared.noteActivity()
        if !speaker.skip(by: forward ? 1 : -1), forward { chapterFinished() }
    }

    public func cycleRate() {
        let index = Self.rates.firstIndex { $0 >= rate - 0.01 } ?? 0
        setRate(Self.rates[(index + 1) % Self.rates.count])
    }

    /// Скорость прямо — с часов выбирают из списка, а не по кругу.
    public func setRate(_ value: Double) {
        SleepCenter.shared.noteActivity()
        rate = min(max(value, 0.5), 3)
        UserDefaults.standard.set(rate, forKey: "readAloud.rate")
        speaker.rate = rate
        speaker.applyRate()
        PlaybackCenter.shared.changed(self)
    }

    /// Читатель выбрал другой голос для языка книги — продолжаем им же.
    public func voiceChanged() {
        speaker.reloadVoice(language: model?.bookLanguage)
    }

    /// Позиция читалки сменилась. Если не нами — читатель сам перелистнул:
    /// продолжаем с новой страницы, как Apple Books.
    public func positionChanged(to position: ReaderViewModel.Position) {
        guard isActive, !turning, position != expectedPosition else { return }
        // Перелистнул сам: прозвучавшее до этого — уже не «только что» для отметки момента.
        history.reset()
        speakFromVisible()
    }

    // MARK: - Ход чтения

    private func speakFromVisible() {
        guard let model, let chapter = model.chapter, let visible = model.visibleRange else { return }
        expectedPosition = model.position
        let wasPaused = state == .paused
        if byRoles {
            let plan = roles.plan(for: chapter.typeset, from: visible.location)
            speaker.speak(plan.sentences, language: model.bookLanguage) { [weak roles] index in
                plan.lines.indices.contains(index) ? roles?.style(spine: plan.spine, line: plan.lines[index]) : nil
            }
        } else {
            speaker.speak(SentenceSplitter.sentences(in: chapter.typeset, from: visible.location), language: model.bookLanguage)
        }
        if wasPaused { speaker.pause() }
    }

    private func sentenceStarted(_ sentence: SpokenSentence) {
        guard let model, let chapter = model.chapter else { return }
        model.speechRange = (chapter.typeset.spineIndex, sentence.range)
        let start = chapter.typeset.plainOffset(for: sentence.range.location)
        let end = chapter.typeset.plainOffset(for: sentence.range.location + sentence.range.length)
        history.started(SpokenHistory.Entry(spine: chapter.typeset.spineIndex, offset: start, length: max(end - start, 0),
                                            text: sentence.text, startedAt: Date()))
        updateNowPlaying()
        // Предложение ушло за край экрана — листаем, пока оно не станет видно.
        guard let visible = model.visibleRange, sentence.range.location >= visible.location + visible.length else { return }
        turning = true
        Task {
            defer { turning = false }
            while let visible = model.visibleRange, sentence.range.location >= visible.location + visible.length,
                  model.chapter?.typeset === chapter.typeset {
                guard await model.goToNextPage() else { break }
            }
            expectedPosition = model.position
        }
    }

    /// Глава дочитана — открываем следующую и читаем с начала. Книга кончилась — стоп.
    private func chapterFinished() {
        guard let model else { return }
        // «До конца главы» — глава кончилась: спокойной ночи.
        if sleepTimer == .endOfChapter {
            sleepTimerFired()
            return
        }
        let spine = model.position.spineIndex
        turning = true
        Task {
            defer { turning = false }
            while model.position.spineIndex == spine {
                guard await model.goToNextPage() else {
                    stop()
                    return
                }
            }
            speakFromVisible()
        }
    }

    // MARK: - Звук и экран блокировки

    private func activateAudio() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
        guard observers.isEmpty else { return }
        // Звонок или будильник: встаём на паузу; если система разрешит — продолжаем.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init)
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == .began, self.state == .speaking { self.speaker.pause() }
                if type == .ended, options?.contains(.shouldResume) == true, self.state == .paused { self.speaker.resume() }
            }
        })
        // Выдернули наушники — пауза, а не чтение на всю комнату.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                if reason == .oldDeviceUnavailable, self?.state == .speaking { self?.speaker.pause() }
            }
        })
        #endif
    }

    private func registerRemoteCommands() {
        guard remoteTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor (ReadAloudController) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    action(self)
                }
                return .success
            }
            remoteTargets.append((command, target))
        }
        add(center.playCommand) { if $0.state == .paused { $0.togglePause() } }
        add(center.pauseCommand) { if $0.state == .speaking { $0.togglePause() } }
        add(center.togglePlayPauseCommand) { $0.togglePause() }
        add(center.nextTrackCommand) { $0.skip(forward: true) }
        add(center.previousTrackCommand) { $0.skip(forward: false) }
        #if os(iOS)
        // «Отметить момент» (ADR-117) с экрана блокировки, из Пункта управления, машины.
        center.bookmarkCommand.localizedTitle = String(localized: "Отметить момент")
        center.bookmarkCommand.localizedShortTitle = String(localized: "Момент")
        add(center.bookmarkCommand) { _ in Task { await MomentCenter.shared.mark(source: .remote) } }
        #endif
    }

    private func unregisterRemoteCommands() {
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func updateNowPlaying() {
        PlaybackCenter.shared.changed(self)
        guard let model, isActive else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: model.chapterTitle,
            MPMediaItemPropertyArtist: model.record.authorLine,
            MPMediaItemPropertyAlbumTitle: model.title,
            MPNowPlayingInfoPropertyPlaybackRate: state == .speaking ? 1.0 : 0.0,
        ]
    }
}

// MARK: - «Где я уснул» (ADR-096)

extension ReadAloudController: SleepHost {
    public var sleepSubject: SleepSubject {
        SleepSubject(bookID: model?.record.id ?? UUID(), title: model?.title ?? "", kind: .readAloud)
    }

    public var sleepTimerIsSet: Bool { sleepTimer != nil }

    /// Звучащее предложение — точнее начала страницы.
    public func sleepCheckpoint() -> SleepCheckpoint? {
        guard let model else { return nil }
        if let speech = model.speechRange, let chapter = model.chapter, chapter.typeset.spineIndex == speech.spineIndex {
            let locator = ReadingLocator(spineIndex: speech.spineIndex,
                                         characterOffset: chapter.typeset.plainOffset(for: speech.range.location),
                                         progression: model.progression)
            return SleepCheckpoint(at: Date(), locator: locator, chapter: model.chapterTitle)
        }
        return model.handoffLocator.map { SleepCheckpoint(at: Date(), locator: $0, chapter: model.chapterTitle) }
    }

    /// Голос тише с каждым новым предложением, через 20 секунд — пауза на границе слова.
    /// Уже отданные синтезатору фразы звучат как были: громкость у фразы своя.
    public func fadeOutForSleep() {
        guard state == .speaking, sleepFade == nil else { return }
        sleepFade = Task { [weak self] in
            for step in 1...10 {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                self.speaker.volume = Float(1 - Double(step) * 0.08)
            }
            guard !Task.isCancelled, let self else { return }
            SleepCenter.shared.end(self)
            self.speaker.pause()
            self.speaker.volume = 1
            self.sleepFade = nil
        }
    }

    public func cancelSleepFade() {
        sleepFade?.cancel()
        sleepFade = nil
        speaker.volume = 1
    }
}

// MARK: - Отметить момент (ADR-117)

extension ReadAloudController: MomentHost {
    public var momentIsSounding: Bool { state == .speaking }
    public var momentLanguage: String? { model?.bookLanguage }

    /// Предложение по истории звучания и правилу отката; истории нет (только начали) —
    /// звучащее предложение.
    public func momentPlace(at date: Date) async -> MomentPlace? {
        guard let model else { return nil }
        guard let line = history.timeline(at: date) else { return highlightedPlace(model) }
        let pick = MomentPlacement.pick(line.sentences, current: line.current, time: line.time)
        let entry = history.entries[pick.index]
        let text = entry.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return MomentPlace(
            bookID: model.record.id, bookTitle: model.title, chapterTitle: model.title(forSpineIndex: entry.spine),
            kind: .text(spine: entry.spine, offset: entry.offset),
            preview: ReaderViewModel.preview(text.isEmpty ? model.chapterTitle : text, limit: 160),
            steppedBack: pick.back, store: model.store
        )
    }

    /// Истории нет (перелистнули на паузе) — подсвеченное предложение.
    private func highlightedPlace(_ model: ReaderViewModel) -> MomentPlace? {
        guard let chapter = model.chapter, let speech = model.speechRange,
              speech.spineIndex == chapter.typeset.spineIndex else { return nil }
        let typeset = chapter.typeset
        let text = typeset.plainText(in: speech.range).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return MomentPlace(
            bookID: model.record.id, bookTitle: model.title, chapterTitle: model.title(forSpineIndex: speech.spineIndex),
            kind: .text(spine: speech.spineIndex, offset: typeset.plainOffset(for: speech.range.location)),
            preview: ReaderViewModel.preview(text.isEmpty ? model.chapterTitle : text, limit: 160), store: model.store
        )
    }

    /// У голоса громкость фразы своя, а несколько фраз уже отдано синтезатору, — тише
    /// не сделать: на время диктовки всегда пауза.
    public func momentHold(_ mode: MomentBookAudio) {
        guard state == .speaking else { return }
        history.pausedAt = Date()
        speaker.pause()
    }

    public func momentRestoreAudio() {
        activateAudio()
    }

    public func momentResume() {
        guard state == .paused else { return }
        history.pausedAt = nil
        speaker.resume()
    }
}
