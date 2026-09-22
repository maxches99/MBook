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

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, settings: ReaderSettings) {
        self.record = record
        self.document = document
        self.store = store
        self.settings = settings
        let initialColumn = CGSize(width: 320, height: 520)
        columnSize = initialColumn
        service = TypesetService(document: document, settings: settings, columnSize: initialColumn)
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

    public var chapterTitle: String {
        toc.last { $0.spineIndex <= position.spineIndex }?.title ?? record.title
    }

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
            updateProgress()
            return true
        }
        guard position.spineIndex > 0 else { return false }
        await load(spineIndex: position.spineIndex - 1, restoring: nil, pageFromEnd: true)
        return true
    }

    public func go(to entry: TOCEntry) async {
        let locator = entry.anchor.map { anchor -> ReadingLocator in
            ReadingLocator(spineIndex: entry.spineIndex, characterOffset: 0, elementID: anchor)
        }
        await load(spineIndex: entry.spineIndex, restoring: nil)
        if let anchor = locator?.elementID, let chapter, let offset = chapter.typeset.anchors[anchor] {
            position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
            updateProgress()
        }
    }

    /// Перемотка слайдером: ищем главу по накопленным символам.
    public func go(toProgression value: Double) async {
        let target = Int(Double(totalCharacters) * min(max(value, 0), 1))
        var spineIndex = 0
        for (index, start) in characterTotals.enumerated() where start <= target { spineIndex = index }
        let withinChapter = target - characterTotals[spineIndex]
        await load(spineIndex: spineIndex, restoring: ReadingLocator(
            spineIndex: spineIndex, characterOffset: max(0, withinChapter)
        ))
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
        guard let chapter, let page = currentPage else { return }
        let locator = ReadingLocator(
            spineIndex: position.spineIndex,
            characterOffset: chapter.typeset.plainOffset(for: page.range.location),
            elementID: chapter.typeset.anchor(before: page.range.location),
            progression: progression
        )
        await store.updateProgress(bookID: record.id, locator: locator)
    }
}
#endif
