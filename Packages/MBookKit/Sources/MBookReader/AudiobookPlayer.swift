@preconcurrency import AVFoundation
import Foundation
import MBookAudio
import MBookDomain
import MBookLibrary
import MediaPlayer
import Observation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Проигрыватель аудиокниги: AVQueuePlayer по файлам книги, одна шкала времени
/// на всю книгу, главы, скорость, таймер сна, экран блокировки и наушники.
/// Место сохраняется как у текста — `ReadingLocator` (секунды в миллисекундах),
/// время прослушивания идёт в статистику чтения.
@MainActor
@Observable
public final class AudiobookPlayer: SleepTimerHost {
    public let record: BookRecord
    public let manifest: AudiobookManifest

    /// Секунды от начала книги.
    public private(set) var currentTime: Double = 0
    public private(set) var isPlaying = false
    public private(set) var rate: Double = UserDefaults.standard.object(forKey: "audiobook.rate") as? Double ?? 1
    public static let rates: [Double] = [0.75, 1, 1.25, 1.5, 1.75, 2]

    public static let skipBack: Double = 15
    public static let skipForward: Double = 30

    public private(set) var sleepTimer: ReadAloudController.SleepTimer?
    public private(set) var sleepDeadline: Date?
    /// Обложка для экрана блокировки; ставит экран, у которого она уже есть.
    @ObservationIgnored public var artwork: Data? {
        didSet { updateNowPlaying() }
    }

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let files: [URL]
    @ObservationIgnored private let player = AVQueuePlayer()
    @ObservationIgnored private var items: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var track = 0
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var remoteTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var sleepChapter: Int?
    @ObservationIgnored private var lastChapter = -1
    @ObservationIgnored private var lastSaved: Double = -1
    /// Сессия прослушивания для статистики и когда звук пошёл в последний раз.
    @ObservationIgnored private var session: ReadingSession?
    @ObservationIgnored private var listeningSince: Date?
    @ObservationIgnored private var lastFlush = Date()
    @ObservationIgnored private var isSeeking = false
    /// Место сдвигали — слушали или перематывали — с открытия книги.
    @ObservationIgnored private var moved = false
    /// Своё место и статистика у записи — у аудиокниги. Озвучка EPUB (ADR-078) играет
    /// для текстовой книги: место — в тексте, время чтения считает читалка.
    @ObservationIgnored private let ownsPlace: Bool
    /// Готов ли файл дорожки: звук озвучки EPUB извлекается из архива по одному
    /// файлу. В очередь встают только готовые, остальные — по `fileBecameReady`.
    @ObservationIgnored private let isFileReady: (Int) -> Bool
    /// Последняя дорожка в очереди проигрывателя.
    @ObservationIgnored private var queuedThrough = -1
    /// Кто знает место отметки момента лучше (ADR-117): «читать и слушать» ставит
    /// закладку на звучащее предложение текста.
    @ObservationIgnored public weak var momentOwner: (any MomentPlaceProvider)?

    /// `ownsPlace: false` — проигрыватель озвучки текстовой книги: место и статистику
    /// ведёт читалка, синхронизация места его не двигает, начинает он с нуля.
    public init(record: BookRecord, document: AudiobookDocument, store: LibraryStore,
                ownsPlace: Bool = true, isFileReady: @escaping (Int) -> Bool = { _ in true }) {
        self.record = record
        manifest = document.manifest
        files = document.files
        self.store = store
        self.ownsPlace = ownsPlace
        self.isFileReady = isFileReady
        var start = ownsPlace ? record.locator.map(\.audioSeconds) ?? 0 : 0
        // Дослушанную до конца книгу открываем с начала.
        if start >= manifest.duration - 1 { start = 0 }
        currentTime = min(max(start, 0), manifest.duration)
        lastSaved = currentTime
        player.actionAtItemEnd = .advance
        player.defaultRate = Float(rate)
        loadQueue(at: currentTime)
        observe()
    }

    public var duration: Double { manifest.duration }
    public var chapters: [AudioChapter] { manifest.chapters }
    public var chapterIndex: Int { manifest.chapterIndex(at: currentTime) }
    public var chapter: AudioChapter? { chapters.indices.contains(chapterIndex) ? chapters[chapterIndex] : nil }
    public var progression: Double { duration > 0 ? min(currentTime / duration, 1) : 0 }

    // MARK: - Управление

    public func play() {
        activateAudio()
        registerRemoteCommands()
        if currentTime >= duration - 0.5 { seek(to: 0) }
        player.play()
        player.rate = Float(rate)
        isPlaying = true
        PlaybackCenter.shared.activate(self)
        // «Где я уснул» (ADR-096) — у своей аудиокниги; озвучку текста ведёт читалка.
        if ownsPlace { SleepCenter.shared.begin(self) }
        listeningSince = Date()
        if session == nil, ownsPlace {
            session = ReadingSession(bookID: record.id, startedAt: Date(), startProgression: progression, endProgression: progression)
        }
        updateNowPlaying()
        if ownsPlace { Task { await store.markOpened(bookID: record.id) } }
    }

    /// Пауза от слушателя: кнопка, наушники, часы.
    public func pause() { pause(reason: .user) }

    enum PauseReason { case user, timer, other }

    private func pause(reason: PauseReason) {
        player.pause()
        guard isPlaying else { return }
        // Место для «Где я уснул» — до того, как звук встал.
        SleepCenter.shared.end(self, byUser: reason == .user, byTimer: reason == .timer)
        isPlaying = false
        updateNowPlaying()
        Task { await saveNow() }
    }

    public func togglePlay() { isPlaying ? pause() : play() }

    /// Перемотка на `delta` секунд вперёд или назад.
    public func skip(by delta: Double) { seek(to: currentTime + delta) }

    public func seek(to seconds: Double) {
        SleepCenter.shared.noteActivity()
        let time = min(max(seconds, 0), duration)
        let (index, offset) = manifest.trackPosition(at: time)
        currentTime = time
        moved = true
        if index != track || player.items().isEmpty {
            loadQueue(at: time)
        } else {
            isSeeking = true
            player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
                Task { @MainActor in self?.isSeeking = false }
            }
        }
        if isPlaying { player.play(); player.rate = Float(rate) }
        // Сам перешёл в другую главу — «до конца главы» теперь про неё.
        if sleepTimer == .endOfChapter { sleepChapter = chapterIndex }
        chapterMaybeChanged()
        updateNowPlaying()
        scheduleSave(force: true)
    }

    public func go(toChapter index: Int) {
        guard chapters.indices.contains(index) else { return }
        seek(to: chapters[index].start)
    }

    /// Назад: в начало главы, а если только что началась — в предыдущую.
    public func previousChapter() {
        guard let chapter else { return }
        if currentTime - chapter.start > 3 || chapterIndex == 0 { seek(to: chapter.start) } else { go(toChapter: chapterIndex - 1) }
    }

    public func nextChapter() {
        if chapterIndex + 1 < chapters.count { go(toChapter: chapterIndex + 1) } else { seek(to: duration) }
    }

    public func setRate(_ value: Double) {
        SleepCenter.shared.noteActivity()
        rate = min(max(value, 0.5), 3)
        UserDefaults.standard.set(rate, forKey: "audiobook.rate")
        player.defaultRate = Float(rate)
        if isPlaying { player.rate = Float(rate) }
        updateNowPlaying()
    }

    public func setSleepTimer(_ timer: ReadAloudController.SleepTimer?) {
        SleepCenter.shared.noteActivity()
        applySleepTimer(timer)
    }

    private func applySleepTimer(_ timer: ReadAloudController.SleepTimer?) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = timer
        sleepDeadline = nil
        sleepChapter = nil
        switch timer {
        case .minutes(let minutes):
            sleepDeadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
            sleepTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Double(minutes * 60)))
                guard !Task.isCancelled else { return }
                self?.fallAsleep()
            }
        case .endOfChapter:
            sleepChapter = chapterIndex
        case nil:
            break
        }
        PlaybackCenter.shared.changed(self)
    }

    private func fallAsleep() {
        applySleepTimer(nil)
        pause(reason: .timer)
    }

    /// Экран закрыли: сохранить место и отпустить звук и экран блокировки.
    public func close() {
        sleepFade?.cancel()
        player.pause()
        SleepCenter.shared.end(self)
        isPlaying = false
        Task { await saveNow() }
        sleepTask?.cancel()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
        PlaybackCenter.shared.resign(self)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        player.removeAllItems()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    // MARK: - Место и статистика

    public var locator: ReadingLocator {
        .audio(seconds: currentTime, duration: duration, chapter: chapterIndex)
    }

    public func saveNow() async {
        guard ownsPlace else { return }
        flushListening()
        if let session { await store.record(session) }
        // Открыть и закрыть, не слушая, — не повод перебить место с другого устройства.
        guard moved else { return }
        lastSaved = currentTime
        await store.updateProgress(bookID: record.id, locator: locator)
    }

    /// Место пишем раз в несколько секунд прослушивания, а после перемотки — сразу.
    private func scheduleSave(force: Bool = false) {
        guard ownsPlace, force || abs(currentTime - lastSaved) >= 5 else { return }
        lastSaved = currentTime
        let locator = locator
        let id = record.id
        let store = store
        Task { await store.updateProgress(bookID: id, locator: locator) }
        if Date().timeIntervalSince(lastFlush) >= 30 {
            flushListening()
            if let session { Task { await store.record(session) } }
        }
    }

    /// Прослушанное время — в сессию чтения: слушать книгу — тоже читать.
    private func flushListening() {
        let now = Date()
        lastFlush = now
        guard var current = session else { return }
        if let since = listeningSince {
            current.activeSeconds += max(now.timeIntervalSince(since), 0)
            current.endedAt = now
            listeningSince = isPlaying ? now : nil
        }
        current.endProgression = progression
        session = current
    }

    // MARK: - Очередь файлов

    /// Очередь с файла, где звучит `time`, и перемотка внутри него. Прошлые файлы
    /// в очереди не нужны: назад — это пересборка очереди.
    private func loadQueue(at time: Double) {
        let (index, offset) = manifest.trackPosition(at: time)
        player.removeAllItems()
        items.removeAll()
        track = index
        queuedThrough = index - 1
        for number in index..<files.count {
            guard isFileReady(number) else { break }
            queuedThrough = number
            let item = AVPlayerItem(url: files[number])
            item.audioTimePitchAlgorithm = .timeDomain
            items[ObjectIdentifier(item)] = number
            player.insert(item, after: nil)
        }
        if offset > 0 {
            isSeeking = true
            player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
                Task { @MainActor in self?.isSeeking = false }
            }
        }
    }

    private func observe() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        // Файл доиграл: очередь сама перешла к следующему; последний — книга кончилась.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let id = (note.object as AnyObject?).map { ObjectIdentifier($0) }
            MainActor.assumeIsolated {
                guard let self, let id, let number = self.items[id] else { return }
                if number + 1 >= self.files.count {
                    self.finished()
                } else {
                    self.track = number + 1
                    // Следующий файл ещё извлекается — играем с его начала, как только будет.
                    if number + 1 > self.queuedThrough {
                        self.currentTime = self.manifest.trackStarts[number + 1]
                        self.fileBecameReady(number + 1)
                    }
                }
            }
        })
        // Новое место пришло с другого устройства или из текста («Слушать с этого
        // места» в уже открытое окно) — если здесь не слушают, переходим. У озвучки
        // текстовой книги место — текстовое: его ведёт читалка.
        guard ownsPlace else { return }
        let bookID = record.id
        for name in [Notification.Name.syncDidUpdateBook, .libraryBookStateChanged] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard note.userInfo?["bookID"] as? UUID == bookID else { return }
                MainActor.assumeIsolated {
                    guard let self, !self.isPlaying else { return }
                    Task {
                        guard let fresh = await self.store.book(id: bookID)?.locator, !self.isPlaying,
                              abs(fresh.audioSeconds - self.currentTime) > 1 else { return }
                        self.seek(to: fresh.audioSeconds)
                    }
                }
            })
        }
    }

    private func tick(_ seconds: Double) {
        guard !isSeeking, seconds.isFinite else { return }
        if let item = player.currentItem, let number = items[ObjectIdentifier(item)] { track = number }
        let starts = manifest.trackStarts
        guard starts.indices.contains(track) else { return }
        // Файл звучит дольше, чем записано (у озвучки EPUB длина дорожки — из SMIL), —
        // хвост остаётся в своей дорожке, а не залезает в следующую.
        currentTime = min(starts[track] + min(seconds, manifest.tracks[track].duration), duration)
        chapterMaybeChanged()
        if isPlaying {
            moved = true
            scheduleSave()
        }
    }

    /// Файл дорожки извлечён: следующий по очереди — в хвост очереди; если ждали
    /// именно его (очередь пуста) — очередь с него, и, если играло, играем дальше.
    public func fileBecameReady(_ index: Int) {
        guard files.indices.contains(index), isFileReady(index) else { return }
        if player.items().isEmpty {
            guard index == manifest.trackPosition(at: currentTime).track else { return }
            loadQueue(at: currentTime)
            if isPlaying { player.play(); player.rate = Float(rate) }
            return
        }
        // Готовые раньше времени (извлекали ради перемотки) встают следом.
        while queuedThrough + 1 < files.count, isFileReady(queuedThrough + 1) {
            let number = queuedThrough + 1
            let item = AVPlayerItem(url: files[number])
            item.audioTimePitchAlgorithm = .timeDomain
            items[ObjectIdentifier(item)] = number
            player.insert(item, after: nil)
            queuedThrough = number
        }
    }

    private func chapterMaybeChanged() {
        let index = chapterIndex
        guard index != lastChapter else { return }
        let previous = lastChapter
        lastChapter = index
        // «До конца главы»: глава сменилась сама, пока играло, — спать.
        if isPlaying, previous >= 0, let sleepChapter, index != sleepChapter {
            fallAsleep()
            return
        }
        updateNowPlaying()
    }

    private func finished() {
        SleepCenter.shared.end(self)
        currentTime = duration
        isPlaying = false
        player.pause()
        updateNowPlaying()
        Task { await saveNow() }
    }

    // MARK: - Звук, экран блокировки, наушники

    private func activateAudio() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
        guard !sessionObserved else { return }
        sessionObserved = true
        // Звонок или будильник — пауза; если система разрешит — продолжаем.
        let interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init)
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == .began, self.isPlaying { self.pause(reason: .other); self.resumeAfterInterruption = true }
                if type == .ended, options?.contains(.shouldResume) == true, self.resumeAfterInterruption {
                    self.resumeAfterInterruption = false
                    self.play()
                }
            }
        }
        // Выдернули наушники — пауза, а не книга на всю комнату.
        let route = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                if reason == .oldDeviceUnavailable, self?.isPlaying == true { self?.pause(reason: .other) }
            }
        }
        observers.append(contentsOf: [interruption, route])
        #endif
    }

    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored private var sleepFade: Task<Void, Never>?
    @ObservationIgnored private var sessionObserved = false

    private func registerRemoteCommands() {
        guard remoteTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor (AudiobookPlayer, MPRemoteCommandEvent) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] event in
                nonisolated(unsafe) let event = event
                MainActor.assumeIsolated {
                    guard let self else { return }
                    action(self, event)
                }
                return .success
            }
            remoteTargets.append((command, target))
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForward)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBack)]
        center.changePlaybackRateCommand.supportedPlaybackRates = Self.rates.map { NSNumber(value: $0) }
        add(center.playCommand) { player, _ in player.play() }
        add(center.pauseCommand) { player, _ in player.pause() }
        add(center.togglePlayPauseCommand) { player, _ in player.togglePlay() }
        add(center.skipForwardCommand) { player, _ in player.skip(by: Self.skipForward) }
        add(center.skipBackwardCommand) { player, _ in player.skip(by: -Self.skipBack) }
        add(center.nextTrackCommand) { player, _ in player.nextChapter() }
        add(center.previousTrackCommand) { player, _ in player.previousChapter() }
        add(center.changePlaybackPositionCommand) { player, event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { player.seek(to: event.positionTime) }
        }
        add(center.changePlaybackRateCommand) { player, event in
            if let event = event as? MPChangePlaybackRateCommandEvent { player.setRate(Double(event.playbackRate)) }
        }
        #if os(iOS)
        // «Отметить момент» (ADR-117): закладка с экрана блокировки, из Пункта управления, машины.
        center.bookmarkCommand.localizedTitle = String(localized: "Отметить момент")
        center.bookmarkCommand.localizedShortTitle = String(localized: "Момент")
        add(center.bookmarkCommand) { _, _ in Task { await MomentCenter.shared.mark(source: .remote) } }
        #endif
    }

    private func updateNowPlaying() {
        PlaybackCenter.shared.changed(self)
        guard !remoteTargets.isEmpty else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: chapter?.title ?? manifest.title,
            MPMediaItemPropertyAlbumTitle: manifest.title,
            MPMediaItemPropertyArtist: record.authorLine,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
            MPNowPlayingInfoPropertyChapterNumber: chapterIndex,
            MPNowPlayingInfoPropertyChapterCount: chapters.count,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artwork = Self.artwork(from: artwork) { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        #endif
    }

    /// Картинку система просит не с главного потока — замыкание не должно
    /// принадлежать главному актору.
    nonisolated private static func artwork(from data: Data?) -> MPMediaItemArtwork? {
        guard let data else { return nil }
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        #else
        guard let image = NSImage(data: data) else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        #endif
    }
}

// MARK: - «Где я уснул» (ADR-096)

extension AudiobookPlayer: SleepHost {
    public var sleepSubject: SleepSubject { SleepSubject(bookID: record.id, title: record.title, kind: .audiobook) }
    public var sleepTimerIsSet: Bool { sleepTimer != nil }

    public func sleepCheckpoint() -> SleepCheckpoint? {
        SleepCheckpoint(at: Date(), locator: locator, chapter: chapter?.title)
    }

    /// Громкость к нулю за 15 секунд, потом пауза — не обрывая на полуслове.
    public func fadeOutForSleep() {
        guard isPlaying, sleepFade == nil else { return }
        sleepFade = Task { [weak self] in
            for step in 1...20 {
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, let self else { return }
                self.player.volume = Float(1 - Double(step) / 20)
            }
            guard !Task.isCancelled, let self else { return }
            self.pause(reason: .other)
            self.player.volume = 1
            self.sleepFade = nil
        }
    }

    public func cancelSleepFade() {
        sleepFade?.cancel()
        sleepFade = nil
        player.volume = 1
    }
}

// MARK: - Отметить момент (ADR-117)

extension AudiobookPlayer: MomentHost {
    public var momentIsSounding: Bool { isPlaying }
    public var momentLanguage: String? { record.language }

    /// Внутри «читать и слушать» место знает она (звучащее предложение текста). Своя
    /// аудиокнига, сопоставленная с текстом, — предложение текста по карте; без карты
    /// — время, на несколько секунд раньше нажатия, с главой.
    public func momentPlace(at date: Date) async -> MomentPlace? {
        if let momentOwner { return await momentOwner.momentPlace(at: date) }
        // Озвучка EPUB без «читать и слушать»: время звука не место в этой книге.
        guard ownsPlace else { return nil }
        if let place = await textMomentPlace() { return place }
        let start = chapter?.start ?? 0
        let seconds = MomentPlacement.audioTime(currentTime, rate: rate, chapterStart: start)
        let index = manifest.chapterIndex(at: seconds)
        let title = chapters.indices.contains(index) ? chapters[index].title : nil
        let chapterStart = chapters.indices.contains(index) ? chapters[index].start : 0
        return MomentPlace(
            bookID: record.id, bookTitle: record.title, chapterTitle: title, kind: .audio(seconds: seconds, chapter: index),
            preview: MomentNotes.audioPreview(chapter: title, secondsInChapter: seconds - chapterStart), store: store
        )
    }

    /// Аудиокнига с картой синхронизации (ADR-049): закладка — в текстовую книгу, на
    /// предложение по правилу отката.
    private func textMomentPlace() async -> MomentPlace? {
        guard let text = await store.textBook(forAudiobook: record.id),
              let map = await AudioSyncCenter.shared.map(audiobookID: record.id, store: store),
              let window = MomentPlacement.window(map, at: currentTime) else { return nil }
        let pick = MomentPlacement.pick(window.sentences, current: window.current, time: currentTime, rate: rate)
        let sentence = window.sentences[pick.index]
        let preview = await MomentCenter.shared.sentenceText(record: text, store: store, spine: sentence.spine,
                                                            offset: sentence.offset, length: sentence.length)
        return MomentPlace(
            bookID: text.id, bookTitle: text.title, chapterTitle: chapter?.title,
            kind: .text(spine: sentence.spine, offset: sentence.offset),
            preview: preview ?? chapter?.title ?? text.title, steppedBack: pick.back, store: store
        )
    }

    public func momentHold(_ mode: MomentBookAudio) {
        guard isPlaying else { return }
        switch mode {
        case .pause: pause()
        case .duck: player.volume = 0.2
        }
    }

    /// Сессия звука книги — ещё до сигнала «записал»: он должен прозвучать в наушниках
    /// обычным звуком, а не через микрофонный канал гарнитуры.
    public func momentRestoreAudio() {
        player.volume = 1
        activateAudio()
    }

    /// `play` и так возвращает сессию звука книги.
    public func momentResume() {
        if !isPlaying { play() }
    }
}
