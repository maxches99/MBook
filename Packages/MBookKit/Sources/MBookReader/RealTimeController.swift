import Foundation
import MBookDomain
import MBookLibrary
import Observation

/// «Книга в реальном времени» в читалке (ADR-102): разбор дат по тексту книги,
/// включение режима и закрытое будущее — страница дальше открытого закрыта до своего дня.
@MainActor
@Observable
public final class RealTimeController {
    public private(set) var edition: RealTimeEdition?
    public private(set) var analysis: RealTimeAnalysis?
    public private(set) var isAnalyzing = false
    /// Сегодняшний день: обновляется, когда читалка возвращается на экран (`refreshDay`).
    public private(set) var today = DayStamp(Date())

    let reader: ReaderViewModel

    public init(reader: ReaderViewModel) {
        self.reader = reader
    }

    /// Закрытое место: на каком фрагменте стоим, когда он откроется, что в нём.
    public struct Lock: Equatable, Sendable {
        public var index: Int
        public var day: DayStamp
        public var label: String
        /// Начало первого закрытого фрагмента: «вернуться» — на страницу перед ним.
        public var boundary: ReadingLocator
    }

    /// Страница на экране дальше открытого — закрыта.
    public var lock: Lock? {
        guard let edition, let here = reader.handoffLocator,
              let found = edition.lock(spineIndex: here.spineIndex, offset: here.characterOffset, today: today),
              let first = edition.firstLocked(today: today) else { return nil }
        return Lock(index: found.index, day: found.day, label: edition.fragments[found.index].label,
                    boundary: edition.fragments[first].locator)
    }

    public var isOn: Bool { edition != nil }

    /// Есть открытая часть перед закрытой: граница не в самом начале книги.
    public var canGoBack: Bool {
        guard let lock else { return false }
        return lock.boundary.spineIndex > 0 || lock.boundary.characterOffset > 0
    }

    public func refreshDay(now: Date = Date()) {
        let day = DayStamp(now)
        if day != today { today = day }
    }

    /// Режим книги с диска. Книгу заменили (другие главы) — фрагменты собираются заново,
    /// режим и день старта остаются.
    public func load() async {
        refreshDay()
        guard var saved = await reader.store.realTimeEdition(for: reader.record.id) else {
            edition = nil
            return
        }
        if saved.spineCharacters != reader.spineSizes {
            let fresh = await analyze()
            let fragments = saved.mode.usesDates ? fresh.dated : fresh.chapters
            if fragments.count >= 2 {
                saved.fragments = fragments
                saved.spineCharacters = reader.spineSizes
                saved.openedThrough = min(saved.openedThrough, fragments.count - 1)
                await reader.store.saveRealTimeEdition(saved, for: reader.record.id)
            }
        }
        edition = saved
    }

    /// Найти даты в тексте. Тексты глав — те же, что у поиска: смещения — места чтения.
    @discardableResult
    public func analyze() async -> RealTimeAnalysis {
        if let analysis { return analysis }
        isAnalyzing = true
        defer { isAnalyzing = false }
        var texts: [String] = []
        for index in reader.spineSizes.indices {
            if Task.isCancelled { break }
            texts.append(await reader.search.chapterText(at: index))
        }
        let titles = tocTitles()
        let result = await Task.detached(priority: .userInitiated) {
            RealTimeSegmenter.analyze(texts, titles: titles)
        }.value
        analysis = result
        return result
    }

    /// Первый пункт оглавления каждого файла книги.
    func tocTitles() -> [Int: String] {
        var titles: [Int: String] = [:]
        func walk(_ entries: [TOCEntry]) {
            for entry in entries {
                if entry.spineIndex >= 0, titles[entry.spineIndex] == nil {
                    titles[entry.spineIndex] = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                walk(entry.children)
            }
        }
        walk(reader.toc)
        return titles
    }

    /// Предпросмотр режима, ещё не включённого.
    public func preview(_ mode: RealTimeMode) -> RealTimePreview? {
        guard let fragments = fragments(for: mode) else { return nil }
        let days = RealTimeSchedule.deliveries(fragments, mode: mode, start: today)
        return RealTimeEdition.preview(days, today: today)
    }

    public func fragments(for mode: RealTimeMode) -> [RealTimeFragment]? {
        guard let analysis else { return nil }
        let fragments = mode.usesDates ? analysis.dated : analysis.chapters
        return fragments.count >= 2 ? fragments : nil
    }

    public func canCatchUp() -> Bool {
        guard let fragments = fragments(for: .catchUp) else { return false }
        return RealTimeSchedule.canCatchUp(fragments, start: today)
    }

    /// Включить или поменять режим. Что уже открыто досрочно — остаётся открытым, если
    /// фрагменты те же.
    public func start(_ mode: RealTimeMode) async {
        guard let fragments = fragments(for: mode) else { return }
        var next = RealTimeEdition(mode: mode, start: today, fragments: fragments, spineCharacters: reader.spineSizes)
        if let edition, edition.fragments == fragments { next.openedThrough = edition.openedThrough }
        await reader.store.saveRealTimeEdition(next, for: reader.record.id)
        edition = next
    }

    public func stop() async {
        await reader.store.saveRealTimeEdition(nil, for: reader.record.id)
        edition = nil
    }

    /// «Не ждать»: открыть фрагмент, на котором стоим (и всё до него).
    public func openEarly() async {
        guard var edition, let lock else { return }
        edition.openEarly(through: lock.index)
        await reader.store.saveRealTimeEdition(edition, for: reader.record.id)
        self.edition = edition
    }

    /// Вернуться к открытому: на страницу перед первым закрытым фрагментом.
    public func backToOpen() async {
        guard let lock else { return }
        var target = lock.boundary
        if target.characterOffset > 0 {
            target.characterOffset -= 1
        } else if target.spineIndex > 0 {
            // Граница — начало файла: последняя страница предыдущего.
            let previous = target.spineIndex - 1
            target = ReadingLocator(spineIndex: previous,
                                    characterOffset: max((await reader.search.chapterText(at: previous)).utf16.count - 1, 0))
        }
        await reader.go(to: target)
    }
}
