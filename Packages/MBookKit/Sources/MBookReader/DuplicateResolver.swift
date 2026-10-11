import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// «Оставить эту» в «Дубликатах и старых версиях» (ADR-077): остальные книги группы
/// уходят с полки, а всё, что в них оставили, переезжает в оставленную.
/// Оставили новую версию (дописанные главы) — прежняя обновляется её файлом
/// (`BookVersionUpdater`, ADR-048): id, статистика и место остаются у прежней.
/// Остальные сливаются в неё (`BookMerger`). Удалённые файлы помечаются, чтобы
/// синхронизация файлов не вернула их из общей папки.
public struct DuplicateResolver: Sendable {
    /// Что будет, если оставить книгу, — до удаления.
    public struct Preview: Sendable, Equatable {
        public var removed = 0
        public var freedBytes: Int64 = 0
        /// Цитат и заметок переедет.
        public var notes = 0
        /// Цитаты, которых в тексте оставленной нет, — встанут по доле книги.
        public var lostHighlights = 0
        /// Место чтения переедет из удаляемой (там читали дальше)…
        public var placeMoves = false
        /// …но его фразы в оставленной нет — место будет приблизительным.
        public var placeApproximate = false

        public init() {}
    }

    public struct Report: Sendable, Equatable {
        public var removed = 0
        public var freedBytes: Int64 = 0
        public var movedHighlights = 0
        public var lostHighlights = 0
        public var placeApproximate = false
        public var failures: [String] = []

        public init() {}
    }

    private let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    public func preview(keep: UUID, in group: DuplicateGroup) async -> Preview {
        var preview = Preview()
        preview.freedBytes = group.freedBytes(keeping: keep)
        for entry in group.entries where entry.id != keep {
            preview.removed += 1
            guard let result = try? await BookMerger(store: store).merge(keep: keep, remove: entry.id, dryRun: true) else { continue }
            preview.notes += result.movedHighlights + result.movedBookmarks + result.movedWords + result.movedInks
            preview.lostHighlights += result.lostHighlights
            if result.placeMoved {
                preview.placeMoves = true
                if !result.placeExact { preview.placeApproximate = true }
            }
        }
        return preview
    }

    /// Оставить `keep`, остальные книги группы слить в неё и удалить.
    public func resolve(keep: UUID, in group: DuplicateGroup) async -> Report {
        var report = Report()
        report.freedBytes = group.freedBytes(keeping: keep)
        var survivor = keep
        if let older = group.versions[keep] {
            do {
                let result = try await BookVersionUpdater(store: store).update(older, with: keep)
                report.lostHighlights += result.lostHighlights
                report.movedHighlights += result.movedHighlights
                if !result.placeKept { report.placeApproximate = true }
                survivor = older
                report.removed += 1
            } catch {
                report.failures.append("«\(group.entries.first { $0.id == keep }?.record.title ?? "")»: \(error.localizedDescription)")
            }
        }
        for entry in group.entries where entry.id != keep && entry.id != survivor {
            do {
                let result = try await BookMerger(store: store).merge(keep: survivor, remove: entry.id)
                report.movedHighlights += result.movedHighlights
                report.lostHighlights += result.lostHighlights
                if result.placeMoved, !result.placeExact { report.placeApproximate = true }
                report.removed += 1
            } catch {
                report.failures.append("«\(entry.record.title)»: \(error.localizedDescription)")
            }
        }
        // Файлы ушедших — не возвращать из общей папки; файл оставленной — свой.
        let kept = await store.book(id: survivor)?.contentHash
        let alive = Set(await store.books().map(\.contentHash))
        let gone = group.entries.map(\.record.contentHash).filter { $0 != kept && !alive.contains($0) }
        try? await store.markRemoved(hashes: Array(Set(gone)))
        NotificationCenter.default.post(name: .libraryDuplicatesResolved, object: nil, userInfo: ["bookID": survivor])
        return report
    }
}
