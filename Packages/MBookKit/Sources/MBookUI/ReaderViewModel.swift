#if canImport(UIKit)
import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset
import Observation
import UIKit

/// Состояние открытой книги. Один экземпляр на сцену читалки.
@MainActor
@Observable
public final class ReaderViewModel {
    public struct Position: Equatable {
        public var spineIndex: Int
        public var pageIndex: Int
    }

    public let record: BookRecord
    public private(set) var chapter: TypesetService.Chapter?
    public private(set) var position = Position(spineIndex: 0, pageIndex: 0)
    public private(set) var isLoading = true
    public private(set) var errorMessage: String?
    public private(set) var toc: [TOCEntry] = []
    public private(set) var progression: Double = 0

    /// Подсвеченный кусок текущей главы (совпадение из поиска), в координатах
    /// строки вёрстки — вместе с мягкими переносами.
    public private(set) var highlight: NSRange?
    public private(set) var searchHits: [SearchHit] = []
    public private(set) var isSearching = false
    public private(set) var searchProgress: Double = 0
    public private(set) var searchIsTruncated = false
    public private(set) var searchQuery = ""
    /// Номер результата, к которому перешли, — для кнопок «предыдущий/следующий».
    public private(set) var currentHitIndex: Int?

    /// Откуда уходили по внутренним ссылкам — для кнопки «Назад».
    public struct BackEntry: Equatable {
        public let locator: ReadingLocator
        public let chapterTitle: String
        public let page: Int
    }

    public private(set) var backStack: [BackEntry] = []
    private let backStackLimit = 20

    public var settings: ReaderSettings {
        didSet {
            guard settings != oldValue else { return }
            Task { await applySettings() }
        }
    }

    private let document: any BookDocument
    private let store: LibraryStore
    private let service: TypesetService
    private var columnSize: CGSize
    private var characterTotals: [Int] = []
    private var totalCharacters: Int = 1
    private var saveTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private let search: BookSearchService

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, settings: ReaderSettings) {
        self.record = record
        self.document = document
        self.store = store
        self.settings = settings
        let initialColumn = CGSize(width: 320, height: 520)
        columnSize = initialColumn
        service = TypesetService(document: document, settings: settings, columnSize: initialColumn)
        search = BookSearchService(document: document, settings: settings)
        toc = document.toc

        var running = 0
        characterTotals = document.spine.map { item in
            defer { running += max(item.characterCount, 1) }
            return running
        }
        totalCharacters = max(running, 1)
    }

    public var title: String { record.title }

    public var pages: [PageBox] { chapter?.pages ?? [] }

    public var currentPage: PageBox? {
        guard let chapter, chapter.pages.indices.contains(position.pageIndex) else { return nil }
        return chapter.pages[position.pageIndex]
    }

    public var pageLabel: String {
        guard let chapter, !chapter.pages.isEmpty else { return "" }
        return "\(position.pageIndex + 1) / \(chapter.pages.count)"
    }

    public var chapterTitle: String { title(forSpineIndex: position.spineIndex) }

    // MARK: - Жизненный цикл

    public func prepare(columnSize: CGSize) async {
        guard columnSize.width > 1, columnSize.height > 1 else { return }
        let changed = columnSize != self.columnSize
        self.columnSize = columnSize
        await service.update(settings: settings, columnSize: columnSize)

        if chapter == nil {
            let locator = record.locator ?? .start
            await load(spineIndex: locator.spineIndex, restoring: locator)
        } else if changed {
            await reload(keepingPlace: true)
        }
    }

    private func applySettings() async {
        await service.update(settings: settings, columnSize: columnSize)
        await reload(keepingPlace: true)
    }

    /// Пересборка с сохранением места: держимся за смещение, а не за номер страницы.
    private func reload(keepingPlace: Bool) async {
        guard let current = chapter, let page = currentPage else { return }
        let offset = keepingPlace ? current.typeset.plainOffset(for: page.range.location) : 0
        await load(spineIndex: position.spineIndex, restoring: ReadingLocator(
            spineIndex: position.spineIndex, characterOffset: offset
        ))
    }

    private func load(spineIndex: Int, restoring locator: ReadingLocator?, pageFromEnd: Bool = false) async {
        isLoading = true
        errorMessage = nil
        highlight = nil
        do {
            let loaded = try await service.chapter(at: spineIndex)
            chapter = loaded
            position.spineIndex = spineIndex

            if let locator, locator.characterOffset > 0 {
                let index = loaded.typeset.index(forPlainOffset: locator.characterOffset)
                position.pageIndex = max(0, Paginator.pageIndex(for: index, in: loaded.pages))
            } else {
                position.pageIndex = pageFromEnd ? max(0, loaded.pages.count - 1) : 0
            }
            updateProgress()
        } catch BookError.drmProtected {
            errorMessage = "Книга защищена DRM — открыть её нельзя"
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
        Task.detached(priority: .utility) { [service, spineIndex] in
            await service.prefetch(around: spineIndex)
        }
    }

    // MARK: - Навигация

    @discardableResult
    public func goToNextPage() async -> Bool {
        guard let chapter else { return false }
        if position.pageIndex + 1 < chapter.pages.count {
            position.pageIndex += 1
            highlight = nil
            updateProgress()
            return true
        }
        guard position.spineIndex + 1 < document.spine.count else { return false }
        await load(spineIndex: position.spineIndex + 1, restoring: nil)
        return true
    }

    @discardableResult
    public func goToPreviousPage() async -> Bool {
        if position.pageIndex > 0 {
            position.pageIndex -= 1
            highlight = nil
            updateProgress()
            return true
        }
        guard position.spineIndex > 0 else { return false }
        await load(spineIndex: position.spineIndex - 1, restoring: nil, pageFromEnd: true)
        return true
    }

    public func go(to entry: TOCEntry) async {
        rememberPosition()
        let locator = entry.anchor.map { anchor -> ReadingLocator in
            ReadingLocator(spineIndex: entry.spineIndex, characterOffset: 0, elementID: anchor)
        }
        await load(spineIndex: entry.spineIndex, restoring: nil)
        if let anchor = locator?.elementID, let chapter, let offset = chapter.typeset.anchors[anchor] {
            position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
            updateProgress()
        }
    }

    /// Перемотка слайдером: ищем главу по накопленным весам, а внутри главы
    /// переходим по доле. Вес — не всегда символы (у EPUB до индексации это размер
    /// файла), поэтому остаток в символы напрямую переводить нельзя.
    public func go(toProgression value: Double) async {
        rememberPosition()
        let target = Double(totalCharacters) * min(max(value, 0), 1)
        var spineIndex = 0
        for (index, start) in characterTotals.enumerated() where Double(start) <= target { spineIndex = index }
        let weight = Double(max(document.spine[spineIndex].characterCount, 1))
        let fraction = min(max((target - Double(characterTotals[spineIndex])) / weight, 0), 1)

        await load(spineIndex: spineIndex, restoring: nil)
        guard let chapter, !chapter.pages.isEmpty else { return }
        let offset = Int(Double(chapter.typeset.length) * fraction)
        position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
        updateProgress()
    }

    // MARK: - Поиск

    /// Запуск поиска. Предыдущий отменяется: пока человек допечатывает запрос,
    /// старый проход по книге уже не нужен.
    public func runSearch(_ query: String) {
        searchTask?.cancel()
        searchQuery = query
        let trimmed = query.trimmed
        guard trimmed.count >= 2 else {
            searchHits = []
            isSearching = false
            searchProgress = 0
            return
        }

        isSearching = true
        searchProgress = 0
        searchHits = []
        currentHitIndex = nil
        searchTask = Task { [search] in
            for await progress in await search.search(trimmed) {
                guard !Task.isCancelled else { return }
                searchHits = progress.hits
                searchIsTruncated = progress.isTruncated
                searchProgress = progress.totalChapters == 0
                    ? 1
                    : Double(progress.scannedChapters) / Double(progress.totalChapters)
                if progress.isFinished { break }
            }
            isSearching = false
        }
    }

    public func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    public func clearSearch() {
        cancelSearch()
        searchQuery = ""
        searchHits = []
        searchProgress = 0
        currentHitIndex = nil
        highlight = nil
    }

    /// Переход к найденному: страница выбирается по смещению, совпадение подсвечивается.
    public func go(to hit: SearchHit) async {
        // «‹ ›» по совпадениям — одна серия: место запоминаем только перед первым прыжком.
        if currentHitIndex == nil { rememberPosition() }
        currentHitIndex = searchHits.firstIndex(of: hit)
        await load(spineIndex: hit.spineIndex, restoring: hit.locator)
        guard let chapter else { return }
        let start = chapter.typeset.index(forPlainOffset: hit.characterOffset)
        let end = chapter.typeset.index(forPlainOffset: hit.characterOffset + hit.length)
        position.pageIndex = max(0, Paginator.pageIndex(for: start, in: chapter.pages))
        highlight = NSRange(location: start, length: max(end - start, 1))
        updateProgress()
    }

    public func goToAdjacentHit(forward: Bool) async {
        guard let current = currentHitIndex, !searchHits.isEmpty else { return }
        let next = forward ? current + 1 : current - 1
        guard searchHits.indices.contains(next) else { return }
        await go(to: searchHits[next])
    }

    /// Содержимое сноски: у FB2 оно уже в памяти, у EPUB файл сносок разбирается по требованию.
    public func footnote(_ id: String) async -> DocumentNode? {
        await document.footnote(id)
    }

    public func title(forSpineIndex index: Int) -> String {
        toc.last { $0.spineIndex <= index }?.title ?? record.title
    }

    // MARK: - Прогресс

    private func updateProgress() {
        guard let chapter, let page = currentPage else { return }
        let inChapter = chapter.typeset.plainOffset(for: page.range.location)
        let chapterLength = max(chapter.typeset.plainLength, 1)
        let chapterChars = max(document.spine[position.spineIndex].characterCount, 1)
        let consumed = Double(characterTotals[position.spineIndex])
            + Double(chapterChars) * Double(inChapter) / Double(chapterLength)
        progression = min(max(consumed / Double(totalCharacters), 0), 1)

        let locator = ReadingLocator(
            spineIndex: position.spineIndex,
            characterOffset: inChapter,
            elementID: chapter.typeset.anchor(before: page.range.location),
            progression: progression
        )
        scheduleSave(locator)
    }

    /// Позицию пишем не на каждое листание: страницы мелькают быстрее, чем нужно диску.
    private func scheduleSave(_ locator: ReadingLocator) {
        saveTask?.cancel()
        let store = store
        let id = record.id
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await store.updateProgress(bookID: id, locator: locator)
        }
    }

    public func saveNow() async {
        saveTask?.cancel()
        guard let locator = currentLocator() else { return }
        await store.updateProgress(bookID: record.id, locator: locator)
    }

    private func currentLocator() -> ReadingLocator? {
        guard let chapter, let page = currentPage else { return nil }
        return ReadingLocator(
            spineIndex: position.spineIndex,
            characterOffset: chapter.typeset.plainOffset(for: page.range.location),
            elementID: chapter.typeset.anchor(before: page.range.location),
            progression: progression
        )
    }

    // MARK: - Внутренние ссылки

    /// Переход по внутренней ссылке. Место, откуда ушли, запоминается — вернуться
    /// из примечаний или приложения к тексту должно быть так же просто, как уйти.
    /// Возвращает false, если цель вне книги (например, файл, которого нет в spine).
    @discardableResult
    public func follow(link target: String) async -> Bool {
        guard let location = document.resolveLink(target),
              document.spine.indices.contains(location.spineIndex) else { return false }
        rememberPosition()

        await load(spineIndex: location.spineIndex, restoring: nil)
        if let anchor = location.anchor, let chapter, let offset = chapter.typeset.anchors[anchor] {
            position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
            updateProgress()
        }
        return true
    }

    /// Запомнить текущее место перед прыжком: ссылка, оглавление, поиск, ползунок.
    private func rememberPosition() {
        guard let origin = currentLocator() else { return }
        let entry = BackEntry(locator: origin, chapterTitle: chapterTitle, page: position.pageIndex + 1)
        // Два прыжка подряд с одного места — одна запись.
        if backStack.last?.locator == entry.locator { return }
        backStack.append(entry)
        if backStack.count > backStackLimit { backStack.removeFirst() }
    }

    public func goBack() async {
        guard let entry = backStack.popLast() else { return }
        await load(spineIndex: entry.locator.spineIndex, restoring: entry.locator)
    }

    public func dismissBack() {
        backStack.removeAll()
    }
}
#endif
