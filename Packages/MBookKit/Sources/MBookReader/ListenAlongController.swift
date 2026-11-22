import Foundation
import MBookAudio
import MBookDomain
import MBookFormatEPUB
import MBookLibrary
import Observation
#if os(iOS)
import UIKit
#endif

/// «Читать и слушать» (ADR-049): аудиокнига играет в читалке текста, звучащее
/// предложение подсвечивается, страница листается сама. Тап по предложению —
/// перемотка туда; ручное листание — слушаем с новой страницы; пауза — место
/// чтения стоит на звучавшем предложении.
///
/// Нужна карта синхронизации (`AudioSyncCenter`): без неё предложения не найти.
/// У EPUB 3 со встроенной озвучкой (ADR-078) карта и звук — из самой книги: фразы
/// SMIL вместо распознанных предложений, файлы из архива вместо аудиокниги.
@MainActor
@Observable
public final class ListenAlongController {
    public private(set) var player: AudiobookPlayer?
    public private(set) var isStarting = false
    public var isActive: Bool { player != nil }
    public var isPlaying: Bool { player?.isPlaying ?? false }

    @ObservationIgnored private weak var model: ReaderViewModel?
    @ObservationIgnored private var map: AudioSyncMap?
    @ObservationIgnored private var follow: Task<Void, Never>?
    /// Звучащее предложение — номер в карте.
    @ObservationIgnored private var current: Int?
    /// Куда читалка пришла сама; другая позиция — читатель листал сам.
    @ObservationIgnored private var expectedPosition: ReaderViewModel.Position?
    @ObservationIgnored private var turning = false
    /// Приложение ушло в фон (экран погас): страницу никто не видит — не следим (ADR-122).
    @ObservationIgnored private var inBackground = false
    @ObservationIgnored private var lifecycle: [any NSObjectProtocol] = []
    /// Звук озвучки EPUB, извлекаемый из архива; nil — играет аудиокнига.
    @ObservationIgnored private var overlayAudio: MediaOverlayAudio?
    /// Собранные однажды дорожки и карта озвучки — второй запуск без разбора SMIL.
    @ObservationIgnored private var overlayPlan: (overlay: MediaOverlay, manifest: AudiobookManifest, map: AudioSyncMap)?

    /// Перед стартом: другие режимы, которые сами листают (автолистание), выключаются.
    @ObservationIgnored public var onWillStart: (() -> Void)?

    public init(model: ReaderViewModel) {
        self.model = model
        #if os(iOS)
        // Слушают с погасшим экраном часами: подсветку и листание откладываем до
        // возвращения — тогда страница сразу встанет на звучащее предложение.
        let center = NotificationCenter.default
        lifecycle.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.inBackground = true
                self.follow?.cancel()
                self.follow = nil
            }
        })
        lifecycle.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.inBackground = false
                if self.isActive { self.startFollowing() }
            }
        })
        #endif
    }

    /// Озвучка — из самой книги (EPUB Media Overlays), а не из связанной аудиокниги.
    public var isMediaOverlay: Bool { model?.mediaOverlayDocument != nil }

    /// Есть ли у книги готовая карта — пункт меню показываем только тогда.
    public func isAvailable() async -> Bool {
        if isMediaOverlay { return true }
        guard let model, let audioID = model.record.audiobookID else { return false }
        return await AudioSyncCenter.shared.map(audiobookID: audioID, store: model.store) != nil
    }

    // MARK: - Управление

    /// Открыть аудиокнигу, перемотать к первому предложению экрана и играть.
    public func start() async {
        guard !isActive, !isStarting, let model else { return }
        if let epub = model.mediaOverlayDocument { return await startOverlay(epub) }
        guard let audioID = model.record.audiobookID else { return }
        isStarting = true
        defer { isStarting = false }
        guard let map = await AudioSyncCenter.shared.map(audiobookID: audioID, store: model.store),
              let audio = await model.store.book(id: audioID),
              let document = try? await model.store.open(audio) as? AudiobookDocument else { return }
        self.map = map
        onWillStart?()
        let player = AudiobookPlayer(record: audio, document: document, store: model.store)
        player.momentOwner = self
        self.player = player
        seekToVisible()
        player.play()
        startFollowing()
    }

    /// Озвучка EPUB: фразы SMIL → карта по якорям сверстанных глав, звук — файлы из
    /// архива, первый — до начала игры, следующие — в фоне.
    private func startOverlay(_ epub: EPUBDocument) async {
        guard let model else { return }
        isStarting = true
        defer { isStarting = false }
        let plan: (overlay: MediaOverlay, manifest: AudiobookManifest, map: AudioSyncMap)
        if let overlayPlan {
            plan = overlayPlan
        } else {
            guard let overlay = await Task.detached(priority: .userInitiated, operation: { epub.mediaOverlay() }).value else { return }
            var chapters: [Int: MediaOverlaySync.Chapter] = [:]
            for spine in Set(overlay.clips.map(\.spine)).sorted() {
                let (text, anchors) = await model.search.chapterAnchors(at: spine)
                chapters[spine] = MediaOverlaySync.Chapter(text: text, anchors: anchors)
            }
            let titles = Dictionary(uniqueKeysWithValues: chapters.keys.map { ($0, model.title(forSpineIndex: $0)) })
            let manifest = MediaOverlaySync.manifest(overlay: overlay, title: model.record.title, authors: model.record.authors,
                                                     chapterTitles: titles)
            let map = MediaOverlaySync.map(overlay: overlay, manifest: manifest, chapters: chapters,
                                           bookHash: model.record.contentHash, language: model.bookLanguage)
            guard !map.sentences.isEmpty else { return }
            plan = (overlay, manifest, map)
            overlayPlan = plan
        }
        let audio = MediaOverlayAudio(document: epub, paths: plan.manifest.tracks.map(\.fileName), key: model.record.contentHash)
        // Первым — файл, с которого начнём: фраза в начале экрана.
        let first = visibleSentence(in: plan.map).map { plan.manifest.trackPosition(at: plan.map.sentences[$0].start).track } ?? 0
        guard await audio.prepare(first), !isActive else {
            audio.discard()
            return
        }
        map = plan.map
        overlayAudio = audio
        onWillStart?()
        let document = AudiobookDocument(manifest: plan.manifest, files: audio.urls)
        let player = AudiobookPlayer(record: model.record, document: document, store: model.store,
                                     ownsPlace: false, isFileReady: { [weak audio] in audio?.isReady($0) ?? false })
        audio.onReady = { [weak player] in player?.fileBecameReady($0) }
        player.momentOwner = self
        self.player = player
        seekToVisible()
        player.play()
        startFollowing()
        audio.prefetch(from: first)
    }

    /// Перемотка: у озвучки EPUB нужный файл может быть ещё в архиве — извлекаем его
    /// вне очереди, проигрыватель подхватит, как только он ляжет на диск.
    private func seekPlayer(to seconds: Double) {
        guard let player else { return }
        player.seek(to: seconds)
        if let overlayAudio {
            let track = player.manifest.trackPosition(at: seconds).track
            if !overlayAudio.isReady(track) {
                Task {
                    await overlayAudio.prepare(track)
                    overlayAudio.prefetch(from: track)
                }
            }
        }
    }

    public func togglePlay() {
        guard let player else { return }
        if player.isPlaying {
            pause()
        } else {
            // Пока стояли, читатель ушёл на другую страницу — слушаем оттуда.
            if !isCurrentVisible { seekToVisible() }
            player.play()
        }
    }

    public func pause() {
        player?.pause()
        anchorReading()
    }

    public func skip(by seconds: Double) {
        guard let player else { return }
        seekPlayer(to: player.currentTime + seconds)
        current = nil
        update()
    }

    public func setRate(_ rate: Double) {
        player?.setRate(rate)
    }

    public func stop() {
        follow?.cancel()
        follow = nil
        anchorReading()
        player?.close()
        player = nil
        overlayAudio?.discard()
        overlayAudio = nil
        current = nil
        expectedPosition = nil
        model?.speechRange = nil
    }

    /// Тап по тексту: перемотать звук к предложению под пальцем. `false` — это место
    /// чтец не читал (или режим выключен): тап идёт дальше, как обычно.
    @discardableResult
    public func seek(toTypesetIndex index: Int) -> Bool {
        guard player != nil, let map, let model, let chapter = model.chapter else { return false }
        let spine = chapter.typeset.spineIndex
        let offset = chapter.typeset.plainOffset(for: index)
        guard let found = map.sentenceIndex(spine: spine, offset: offset) else { return false }
        let sentence = map.sentences[found]
        guard sentence.spine == spine, sentence.offset <= offset + 1 else { return false }
        seekPlayer(to: sentence.start)
        current = nil
        update()
        return true
    }

    /// Позиция читалки сменилась. Если не нами — читатель сам перелистнул: при
    /// игре слушаем с новой страницы, как у чтения вслух.
    public func positionChanged(to position: ReaderViewModel.Position) {
        guard isActive, !turning, position != expectedPosition else { return }
        expectedPosition = position
        if isPlaying, !isCurrentVisible {
            seekToVisible()
        }
    }

    // MARK: - Ход

    /// Четыре раза в секунду, пока звучит; на паузе — раз в секунду: звук могли
    /// перемотать или включить с экрана блокировки, наушниками, списком глав, и
    /// страница должна его догнать. В фоне цикла нет (ADR-122).
    private func startFollowing() {
        follow?.cancel()
        follow = nil
        guard !inBackground else { return }
        follow = Task { [weak self] in
            while !Task.isCancelled {
                // Сильная ссылка — только на шаг, не на сон: иначе контроллер не освободится.
                guard let playing = self?.isPlaying else { return }
                self?.update()
                try? await Task.sleep(for: playing ? .milliseconds(250) : .seconds(1),
                                      tolerance: playing ? .milliseconds(50) : .milliseconds(250))
            }
        }
    }

    /// Предложение под временем проигрывателя — подсветить и, если оно за краем, листать.
    private func update() {
        guard let player, let map, let model, !turning else { return }
        // Время меняется только от игры и перемотки — стоящий звук страницу не двигает.
        guard let index = map.sentenceIndex(at: player.currentTime) else {
            model.speechRange = nil
            current = nil
            return
        }
        guard index != current else { return }
        current = index
        let sentence = map.sentences[index]
        if showHighlight(sentence), isVisible(sentence) { return }
        turning = true
        Task {
            defer { turning = false }
            await model.reveal(spine: sentence.spine, plainOffset: sentence.offset)
            expectedPosition = model.position
            _ = showHighlight(sentence)
        }
    }

    /// Подсветка — если глава предложения открыта. `false` — открыта другая.
    @discardableResult
    private func showHighlight(_ sentence: AudioSyncMap.Sentence) -> Bool {
        guard let model, let chapter = model.chapter, chapter.typeset.spineIndex == sentence.spine else { return false }
        let start = chapter.typeset.index(forPlainOffset: sentence.offset)
        let end = chapter.typeset.index(forPlainOffset: sentence.offset + sentence.length)
        model.speechRange = (sentence.spine, NSRange(location: start, length: max(end - start, 1)))
        return true
    }

    private func isVisible(_ sentence: AudioSyncMap.Sentence) -> Bool {
        guard let model, let chapter = model.chapter, chapter.typeset.spineIndex == sentence.spine,
              let visible = model.visibleRange else { return false }
        let index = chapter.typeset.index(forPlainOffset: sentence.offset)
        return index >= visible.location && index < visible.location + visible.length
    }

    private var isCurrentVisible: Bool {
        guard let map, let current, map.sentences.indices.contains(current) else { return false }
        return isVisible(map.sentences[current])
    }

    /// Звук — к первому предложению экрана (или ближайшему после него в карте).
    private func seekToVisible() {
        guard player != nil, let map, let model, let found = visibleSentence(in: map) else { return }
        seekPlayer(to: map.sentences[found].start)
        current = nil
        expectedPosition = model.position
        update()
    }

    /// Первое предложение экрана в карте (или ближайшее после него).
    private func visibleSentence(in map: AudioSyncMap) -> Int? {
        guard let model, let chapter = model.chapter, let visible = model.visibleRange else { return nil }
        let offset = chapter.typeset.plainOffset(for: visible.location)
        return map.sentenceIndex(spine: chapter.typeset.spineIndex, offset: offset)
    }

    /// Место чтения — звучавшее предложение, а не начало страницы.
    private func anchorReading() {
        guard let model, let map, let current, map.sentences.indices.contains(current) else { return }
        let sentence = map.sentences[current]
        Task {
            await model.reveal(spine: sentence.spine, plainOffset: sentence.offset)
            expectedPosition = model.position
            await model.saveNow()
        }
    }
}

// MARK: - Отметить момент (ADR-117)

extension ListenAlongController: MomentPlaceProvider {
    /// Звучащее предложение по карте и правилу отката — закладка в эту книгу.
    public func momentPlace(at date: Date) async -> MomentPlace? {
        guard let model, let map, let player,
              let window = MomentPlacement.window(map, at: player.currentTime) else { return nil }
        let pick = MomentPlacement.pick(window.sentences, current: window.current, time: player.currentTime, rate: player.rate)
        let sentence = window.sentences[pick.index]
        let title = model.title(forSpineIndex: sentence.spine)
        let text = await model.search.chapterText(at: sentence.spine)
        return MomentPlace(
            bookID: model.record.id, bookTitle: model.title, chapterTitle: title,
            kind: .text(spine: sentence.spine, offset: sentence.offset),
            preview: MomentCenter.sentence(in: text, offset: sentence.offset, length: sentence.length) ?? title,
            steppedBack: pick.back, store: model.store
        )
    }
}
