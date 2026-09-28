import Foundation
import MBookAudio
import MBookDomain
import MBookLibrary
import Observation

/// «Читать и слушать» (ADR-049): аудиокнига играет в читалке текста, звучащее
/// предложение подсвечивается, страница листается сама. Тап по предложению —
/// перемотка туда; ручное листание — слушаем с новой страницы; пауза — место
/// чтения стоит на звучавшем предложении.
///
/// Нужна карта синхронизации (`AudioSyncCenter`): без неё предложения не найти.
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

    /// Перед стартом: другие режимы, которые сами листают (автолистание), выключаются.
    @ObservationIgnored public var onWillStart: (() -> Void)?

    public init(model: ReaderViewModel) {
        self.model = model
    }

    /// Есть ли у книги готовая карта — пункт меню показываем только тогда.
    public func isAvailable() async -> Bool {
        guard let model, let audioID = model.record.audiobookID else { return false }
        return await AudioSyncCenter.shared.map(audiobookID: audioID, store: model.store) != nil
    }

    // MARK: - Управление

    /// Открыть аудиокнигу, перемотать к первому предложению экрана и играть.
    public func start() async {
        guard !isActive, !isStarting, let model, let audioID = model.record.audiobookID else { return }
        isStarting = true
        defer { isStarting = false }
        guard let map = await AudioSyncCenter.shared.map(audiobookID: audioID, store: model.store),
              let audio = await model.store.book(id: audioID),
              let document = try? await model.store.open(audio) as? AudiobookDocument else { return }
        self.map = map
        onWillStart?()
        let player = AudiobookPlayer(record: audio, document: document, store: model.store)
        self.player = player
        seekToVisible()
        player.play()
        startFollowing()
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
        player?.skip(by: seconds)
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
        current = nil
        expectedPosition = nil
        model?.speechRange = nil
    }

    /// Тап по тексту: перемотать звук к предложению под пальцем. `false` — это место
    /// чтец не читал (или режим выключен): тап идёт дальше, как обычно.
    @discardableResult
    public func seek(toTypesetIndex index: Int) -> Bool {
        guard let player, let map, let model, let chapter = model.chapter else { return false }
        let spine = chapter.typeset.spineIndex
        let offset = chapter.typeset.plainOffset(for: index)
        guard let found = map.sentenceIndex(spine: spine, offset: offset) else { return false }
        let sentence = map.sentences[found]
        guard sentence.spine == spine, sentence.offset <= offset + 1 else { return false }
        player.seek(to: sentence.start)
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

    private func startFollowing() {
        follow?.cancel()
        follow = Task { [weak self] in
            while !Task.isCancelled {
                self?.update()
                try? await Task.sleep(for: .milliseconds(250))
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
        guard let player, let map, let model, let chapter = model.chapter, let visible = model.visibleRange else { return }
        let offset = chapter.typeset.plainOffset(for: visible.location)
        guard let found = map.sentenceIndex(spine: chapter.typeset.spineIndex, offset: offset) else { return }
        player.seek(to: map.sentences[found].start)
        current = nil
        expectedPosition = model.position
        update()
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
