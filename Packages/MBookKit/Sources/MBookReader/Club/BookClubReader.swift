import Foundation
import MBookLibrary
import Observation

/// Пометки друзей в открытой книге (ADR-098): граница дочитанного, что из слоёв уже
/// видно, ветки с ответами и свои ответы и реакции. Одна на читалку, как
/// `InterlinearController`; страницу пересобирает `ReaderViewModel` по `onChange`.
@MainActor
@Observable
public final class BookClubReader {
    /// Одна реплика ветки.
    public struct Item: Identifiable, Hashable, Sendable {
        public let id: UUID
        public let author: String
        public let initials: String
        /// Номер цвета; у своих — nil.
        public let color: Int?
        public let isMine: Bool
        public let text: String?
        public let reaction: String?
        public let date: Date
    }

    /// Ветка: корень (цитата или заметка друга, ваша цитата) и ответы под ним.
    public struct Thread: Identifiable, Hashable, Sendable {
        public let id: UUID
        public let spineIndex: Int
        public let startOffset: Int
        /// Текст под пометкой — цитата.
        public let quote: String?
        public let root: Item
        public let replies: [Item]
    }

    /// Значок на полях: одна ветка, где есть видимое от друзей.
    public struct Mark: Hashable, Sendable {
        public let threadID: UUID
        public let spineIndex: Int
        public let startOffset: Int
        public let endOffset: Int
        /// Подчеркнуть текст цветом друга — у цитаты.
        public let underline: Bool
        public let label: String
        public let color: Int
        /// Сколько реплик под корнем.
        public let replies: Int
    }

    /// Быстрые реакции под пометкой.
    public static let reactions = ["❤️", "👍", "😂", "😮", "😢", "🔥"]

    public private(set) var state = BookClubState()
    public private(set) var isRefreshing = false
    public private(set) var lastError: String?
    public private(set) var lastRefresh: Date?

    public var isConfigured: Bool { BookClubSettings.isConfigured(defaults: defaults) }

    private let store: LibraryStore
    private let record: BookRecord
    private let defaults: UserDefaults
    /// Длины глав — для «сплошного чтения» в гейте.
    var sizes: [Int] = []
    /// Ваши цитаты — корни веток, на которые отвечают друзья.
    var ownHighlights: @MainActor () -> [Highlight] = { [] }
    /// Текст главы — якорь своего ответа на свою цитату.
    var chapterText: @Sendable (Int) async -> String = { _ in "" }
    /// Видимое изменилось — перерисовать страницу.
    var onChange: (@MainActor () -> Void)?

    private var saveTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var observer: (any NSObjectProtocol)?
    private var loaded = false

    public init(store: LibraryStore, record: BookRecord, defaults: UserDefaults = .standard) {
        self.store = store
        self.record = record
        self.defaults = defaults
    }

    // MARK: - Жизненный цикл

    /// Первая встреча клуба с книгой: граница — место чтения (до него читатель дошёл
    /// сам); дальше она двигается только чтением. В клубе — сразу проход по папке.
    func load(initial: ReadPoint?) async {
        guard !loaded else { return }
        loaded = true
        state = await store.clubState(for: record.id)
        if state.furthest == nil, let initial, !state.layers.isEmpty || isConfigured {
            state.furthest = initial
            let point = initial
            try? await store.updateClubState(for: record.id, notify: false) { $0.reveal(upTo: point) }
        }
        observe()
        onChange?()
        if isConfigured { refresh() }
    }

    private func observe() {
        guard observer == nil else { return }
        let id = record.id
        observer = NotificationCenter.default.addObserver(forName: .bookClubChanged, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?["bookID"] as? UUID == id else { return }
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    private func reload() {
        Task {
            let fresh = await store.clubState(for: record.id)
            // Своя граница могла уйти вперёд, пока файл читался: берём большую.
            var merged = fresh
            if let mine = state.furthest { merged.reveal(upTo: mine) }
            guard merged != state else { return }
            state = merged
            onChange?()
        }
    }

    /// Проход по папке клуба для этой книги: опубликовать своё, забрать чужое.
    public func refresh() {
        guard isConfigured, !isRefreshing else { return }
        isRefreshing = true
        let store = store, record = record, defaults = defaults
        Task {
            do {
                _ = try await BookClubSettings.withEngine(store: store, defaults: defaults) { engine in
                    try await engine.pass(record)
                }
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
            lastRefresh = Date()
            isRefreshing = false
            reload()
        }
    }

    /// Свои цитаты или ответы поменялись — опубликовать чуть позже, одним проходом.
    func publishSoon() {
        guard isConfigured else { return }
        publishTask?.cancel()
        publishTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            refresh()
        }
    }

    /// Книгу закрыли: отложенное — сейчас.
    func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        flushFurthest()
        if publishTask != nil {
            publishTask?.cancel()
            publishTask = nil
            refresh()
        }
    }

    // MARK: - Граница дочитанного

    /// Экран показан: граница растёт, если это сплошное чтение (`SpoilerGate.advanced`).
    func shown(start: ReadPoint, end: ReadPoint) {
        // Без клуба и без слоёв границу не ведём — незачем писать файл у каждой книги.
        guard loaded, hasLayers || isConfigured else { return }
        let next = SpoilerGate.advanced(state.furthest, start: start, end: end, sizes: sizes)
        guard next != state.furthest else { return }
        setFurthest(next)
    }

    /// «Я уже прочитал(а) до этого места»: открыть пометки до конца текущего экрана.
    public func reveal(upTo point: ReadPoint) {
        guard state.furthest.map({ point > $0 }) ?? true else { return }
        setFurthest(point)
    }

    private func setFurthest(_ point: ReadPoint) {
        let before = visibleCount
        state.furthest = point
        if visibleCount != before { onChange?() }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            flushFurthest()
        }
    }

    private func flushFurthest() {
        saveTask?.cancel()
        saveTask = nil
        guard let point = state.furthest else { return }
        let store = store, id = record.id
        Task { try? await store.updateClubState(for: id, notify: false) { $0.reveal(upTo: point) } }
    }

    public var furthest: ReadPoint? { state.furthest }

    // MARK: - Слои

    public var layers: [FriendLayer] {
        state.layers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public var hasLayers: Bool { !state.layers.isEmpty }

    public func visibleNotes(_ layer: FriendLayer) -> [FriendNote] {
        SpoilerGate.split(layer.notes, furthest: state.furthest).visible
    }

    /// «Впереди ещё 12 пометок от Маши» — без содержания.
    public func aheadCount(_ layer: FriendLayer) -> Int {
        SpoilerGate.split(layer.notes, furthest: state.furthest).ahead
    }

    private var visibleCount: Int {
        state.layers.filter { !$0.isHidden }.reduce(0) { $0 + visibleNotes($1).count }
    }

    public func setHidden(_ layerID: String, hidden: Bool) {
        guard let index = state.layers.firstIndex(where: { $0.id == layerID }) else { return }
        state.layers[index].isHidden = hidden
        onChange?()
        let store = store, id = record.id
        Task {
            try? await store.updateClubState(for: id, notify: false) { state in
                if let index = state.layers.firstIndex(where: { $0.id == layerID }) { state.layers[index].isHidden = hidden }
            }
        }
    }

    /// Убрать слой из присланного файла (слой из клуба вернётся со следующим проходом).
    public func removeLayer(_ layerID: String) {
        state.layers.removeAll { $0.id == layerID }
        onChange?()
        let store = store, id = record.id
        Task { try? await store.updateClubState(for: id, notify: false) { $0.layers.removeAll { $0.id == layerID } } }
    }

    // MARK: - Ветки и значки

    private struct Visible {
        let note: FriendNote
        let layer: FriendLayer
    }

    private func visible() -> [Visible] {
        state.layers.filter { !$0.isHidden }.flatMap { layer in visibleNotes(layer).map { Visible(note: $0, layer: layer) } }
    }

    /// Значки главы: по одному на ветку, где корень виден (корень друга — по гейту,
    /// ваша цитата — всегда). Ответ без видимого корня не показывается: он не должен
    /// пересказать то, что ещё впереди.
    public func marks(inSpine spine: Int) -> [Mark] {
        let all = visible()
        let highlights = Dictionary(ownHighlights().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mine = state.liveMine
        var result: [Mark] = []
        for (threadID, group) in Dictionary(grouping: all, by: { $0.note.note.threadID }) {
            let myReplies = mine.filter { $0.threadID == threadID }.count
            if let root = group.first(where: { $0.note.id == threadID }) {
                guard root.note.spineIndex == spine else { continue }
                let note = root.note.note
                result.append(Mark(
                    threadID: threadID, spineIndex: spine, startOffset: root.note.startOffset, endOffset: root.note.endOffset,
                    underline: note.kind == .quote, label: note.kind == .reaction ? (note.reaction ?? "•") : root.layer.initials,
                    color: root.layer.color, replies: group.count - 1 + myReplies))
            } else if let highlight = highlights[threadID], highlight.spineIndex == spine, let first = group.first {
                // Друг ответил на вашу цитату.
                result.append(Mark(
                    threadID: threadID, spineIndex: spine, startOffset: highlight.startOffset, endOffset: highlight.endOffset,
                    underline: false, label: first.layer.initials, color: first.layer.color, replies: group.count + myReplies))
            }
        }
        return result.sorted { ($0.startOffset, $0.threadID.uuidString) < ($1.startOffset, $1.threadID.uuidString) }
    }

    public func thread(_ threadID: UUID) -> Thread? {
        let all = visible().filter { $0.note.note.threadID == threadID }
        let mine = state.liveMine.filter { $0.threadID == threadID }
        func item(_ visible: Visible) -> Item {
            Item(id: visible.note.id, author: visible.layer.name, initials: visible.layer.initials, color: visible.layer.color,
                 isMine: false, text: visible.note.note.text, reaction: visible.note.note.reaction, date: visible.note.note.createdAt)
        }
        func item(_ note: MarginNote) -> Item {
            Item(id: note.id, author: String(localized: "Вы"), initials: String(localized: "Вы"), color: nil, isMine: true,
                 text: note.text, reaction: note.reaction, date: note.createdAt)
        }
        let root: Item, quote: String?, spine: Int, offset: Int
        if let friend = all.first(where: { $0.note.id == threadID }) {
            root = item(friend)
            quote = friend.note.note.kind == .quote ? friend.note.note.anchor.text : nil
            (spine, offset) = (friend.note.spineIndex, friend.note.startOffset)
        } else if let highlight = ownHighlights().first(where: { $0.id == threadID }) {
            root = Item(id: highlight.id, author: String(localized: "Вы"), initials: String(localized: "Вы"), color: nil, isMine: true,
                        text: highlight.note, reaction: nil, date: highlight.createdAt)
            quote = highlight.text
            (spine, offset) = (highlight.spineIndex, highlight.startOffset)
        } else {
            return nil
        }
        let replies = (all.filter { $0.note.id != threadID }.map(item) + mine.map(item)).sorted { $0.date < $1.date }
        return Thread(id: threadID, spineIndex: spine, startOffset: offset, quote: quote, root: root, replies: replies)
    }

    /// Якорь своего ответа — там же, где корень: у друга ответ виден ровно с тем же гейтом.
    private func anchor(for threadID: UUID) async -> MarginAnchor? {
        if let friend = state.layers.flatMap(\.notes).first(where: { $0.id == threadID }) {
            return MarginAnchor(spineIndex: friend.spineIndex, startOffset: friend.startOffset, endOffset: friend.endOffset,
                                text: friend.note.anchor.text, before: friend.note.anchor.before, after: friend.note.anchor.after)
        }
        if let highlight = ownHighlights().first(where: { $0.id == threadID }) {
            let chapter = await chapterText(highlight.spineIndex) as NSString
            return MarginAnchor.make(in: chapter, spineIndex: highlight.spineIndex, start: highlight.startOffset,
                                     end: highlight.endOffset, text: highlight.text)
        }
        return state.mine.first { $0.id == threadID }?.anchor
    }

    /// Ответить в ветке текстом.
    public func reply(to threadID: UUID, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let anchor = await anchor(for: threadID) else { return }
        add(MarginNote(kind: .note, anchor: anchor, text: trimmed, replyTo: threadID))
    }

    /// Реакция: та же ещё раз — снимается.
    public func react(to threadID: UUID, with emoji: String) async {
        if let existing = state.liveMine.first(where: { $0.threadID == threadID && $0.kind == .reaction && $0.reaction == emoji }) {
            deleteMine(existing.id)
            return
        }
        guard let anchor = await anchor(for: threadID) else { return }
        add(MarginNote(kind: .reaction, anchor: anchor, reaction: emoji, replyTo: threadID))
    }

    /// Свои реакции в ветке — подсветить выбранные.
    public func myReactions(in threadID: UUID) -> Set<String> {
        Set(state.liveMine.filter { $0.threadID == threadID && $0.kind == .reaction }.compactMap(\.reaction))
    }

    /// Удалить свой ответ: метка удаления уходит и на другие свои устройства.
    public func deleteMine(_ id: UUID) {
        guard let index = state.mine.firstIndex(where: { $0.id == id }) else { return }
        var note = state.mine[index]
        note.deleted = true
        note.modifiedAt = Date()
        save(note)
    }

    private func add(_ note: MarginNote) {
        state.mine.append(note)
        save(note)
    }

    private func save(_ note: MarginNote) {
        state.mine = ClubMerge.merged([state.mine, [note]])
        onChange?()
        let store = store, id = record.id
        Task { try? await store.updateClubState(for: id, notify: false) { $0.mine = ClubMerge.merged([$0.mine, [note]]) } }
        publishSoon()
    }
}
