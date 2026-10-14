import Foundation
import MBookLibrary
import MBookTypeset
import Observation

/// «Что изменилось» в открытой книге (ADR-111): сводка последнего обновления,
/// полосы на полях у изменённых абзацев, переходы от изменения к изменению.
/// Один на читалку, как `BookClubReader`; сводку читает из папки книги.
@MainActor
@Observable
public final class VersionChangesReader {
    /// Место изменения в книге — для переходов и ленты.
    public struct Stop: Hashable, Sendable, Identifiable {
        public let spine: Int
        /// Номер абзаца в `VersionChapterChange.paragraphs`; -1 — глава новая целиком.
        public let index: Int
        public let offset: Int
        public var id: String { "\(spine):\(index)" }
    }

    public private(set) var diff: VersionDiff?
    /// Полосы текущей главы — в позициях строки вёрстки.
    public internal(set) var bars: [ChangeBar] = []
    /// Идёт чтение изменений: внизу страницы — «‹ изменение 3 из 12 ›».
    public var isNavigating = false
    /// Последнее изменение, к которому перешли, — для счётчика.
    public internal(set) var current: Stop?

    /// Полосы на полях у этой книги (по умолчанию да, пока есть сводка).
    public var showsMarks: Bool {
        didSet {
            guard showsMarks != oldValue else { return }
            UserDefaults.standard.set(!showsMarks, forKey: Self.hiddenKey(bookID))
            onChange?()
        }
    }

    /// Мелкие правки (пунктуация) — по умолчанию скрыты; выбор общий для всех книг.
    public var showsMinor: Bool {
        didSet {
            guard showsMinor != oldValue else { return }
            UserDefaults.standard.set(showsMinor, forKey: Self.minorKey)
            onChange?()
        }
    }

    /// Пометки поменялись — читалке пересчитать полосы.
    var onChange: (() -> Void)?

    private let store: LibraryStore
    private let bookID: UUID
    @ObservationIgnored private var observer: NSObjectProtocol?

    static func hiddenKey(_ id: UUID) -> String { "versionChanges.hidden.\(id.uuidString)" }
    static let minorKey = "versionChanges.showMinor"

    public init(store: LibraryStore, bookID: UUID, load: Bool = true) {
        self.store = store
        self.bookID = bookID
        showsMarks = !UserDefaults.standard.bool(forKey: Self.hiddenKey(bookID))
        showsMinor = UserDefaults.standard.bool(forKey: Self.minorKey)
        guard load else { return }
        observer = NotificationCenter.default.addObserver(forName: .bookVersionChangesUpdated, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["bookID"] as? UUID else { return }
            MainActor.assumeIsolated {
                guard let self, id == self.bookID else { return }
                Task { await self.reload() }
            }
        }
        Task { await reload() }
    }

    public func reload() async {
        set(await store.versionChanges(for: bookID)?.diff)
    }

    /// Для тестов и для читалки, открытой из только что обновлённой книги.
    func set(_ diff: VersionDiff?) {
        self.diff = diff
        if diff == nil { isNavigating = false }
        onChange?()
    }

    /// Есть что показать читателю.
    public var hasChanges: Bool { diff.map { !$0.isEmpty || (showsMinor && $0.stats.minorEdits > 0) } ?? false }

    /// Видимые изменения главы: мелкие — только если их включили.
    public func paragraphs(inSpine spine: Int) -> [(index: Int, change: VersionParagraphChange)] {
        guard let chapter = diff?.chapter(spine: spine) else { return [] }
        return chapter.paragraphs.enumerated()
            .filter { showsMinor || !$0.element.isMinor }
            .map { ($0.offset, $0.element) }
    }

    /// Все места изменений по порядку чтения.
    public var stops: [Stop] {
        guard let diff else { return [] }
        var result: [Stop] = []
        for chapter in diff.chapters.sorted(by: { $0.spine < $1.spine }) {
            if chapter.kind == .added {
                result.append(Stop(spine: chapter.spine, index: -1, offset: 0))
                continue
            }
            for (index, change) in paragraphs(inSpine: chapter.spine) {
                // Подряд идущие изменения одного места — одна остановка.
                if let last = result.last, last.spine == chapter.spine, last.offset == change.start { continue }
                result.append(Stop(spine: chapter.spine, index: index, offset: change.start))
            }
        }
        return result
    }

    /// Изменённый абзац по id полосы.
    public func change(spine: Int, id: Int) -> VersionParagraphChange? {
        guard let chapter = diff?.chapter(spine: spine), chapter.paragraphs.indices.contains(id) else { return nil }
        return chapter.paragraphs[id]
    }

    /// Полосы главы: `indices` переводит смещения без переносов в позиции вёрстки.
    func makeBars(spine: Int, indices: ([Int]) -> [Int]) -> [ChangeBar] {
        guard showsMarks, let chapter = diff?.chapter(spine: spine) else { return [] }
        if chapter.kind == .added {
            // Новая глава — одна полоса во всю главу.
            let range = indices([0, Int.max / 4])
            return [ChangeBar(id: -1, range: NSRange(location: range[0], length: max(range[1] - range[0], 1)), kind: .inserted)]
        }
        let list = paragraphs(inSpine: spine)
        let mapped = indices(list.flatMap { [$0.change.start, $0.change.end] })
        return list.enumerated().map { number, item in
            let start = mapped[number * 2], end = mapped[number * 2 + 1]
            let kind: ChangeBar.Kind = switch item.change.kind {
            case .modified, .rewritten: .changed
            case .inserted: .inserted
            case .deleted: .deleted
            case .minor: .minor
            }
            return ChangeBar(id: item.index, range: NSRange(location: start, length: max(end - start, 0)), kind: kind)
        }
    }

    /// Забыть сводку: пометки уходят и с этого устройства, и из карточки книги.
    public func forget() async {
        await store.setVersionChanges(nil, for: bookID)
        set(nil)
    }
}
