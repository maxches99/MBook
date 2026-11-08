import Foundation
import MBookDomain
import MBookLibrary

/// Хранилище новинок (ADR-116). Общее с другими устройствами (профиль, ADR-074):
/// явный выбор об авторах с метками удаления и отметки находок — что скрыли и о чём
/// уже уведомили. Своё у устройства: состояние проверки и сам список находок.
public actor ReleaseWatchStore {
    private let authorsURL: URL
    private let authorsDeletedURL: URL
    private let marksURL: URL
    private let stateURL: URL
    private let findingsURL: URL
    private var authorsCache: [FollowedAuthor]?
    private var marksCache: ReleaseMarks?

    public init(root: URL) {
        authorsURL = root.appendingPathComponent("release-authors.json")
        authorsDeletedURL = root.appendingPathComponent("release-authors-deleted.json")
        marksURL = root.appendingPathComponent("release-marks.json")
        stateURL = root.appendingPathComponent("release-state.json")
        findingsURL = root.appendingPathComponent("release-findings.json")
    }

    /// Файлы подменили в обход хранилища (восстановление резервной копии, ADR-095).
    public func dropCache() {
        authorsCache = nil
        marksCache = nil
    }

    // MARK: - Авторы (синхронизируются)

    public func authors() -> [FollowedAuthor] {
        if let authorsCache { return authorsCache }
        let loaded = ProfileFiles.read([FollowedAuthor].self, from: authorsURL) ?? []
        authorsCache = loaded
        return loaded
    }

    public func deletedAuthors() -> [String: Date] {
        ProfileFiles.read([String: Date].self, from: authorsDeletedURL) ?? [:]
    }

    /// «Следить за автором» / «Не следить».
    public func setFollowed(_ name: String, _ followed: Bool, at date: Date = Date()) throws {
        let choice = FollowedAuthor(name: name, isFollowed: followed, at: date)
        guard !choice.id.isEmpty else { return }
        var list = authors().filter { $0.id != choice.id }
        list.append(choice)
        try writeAuthors(list)
        ProfileFiles.announce()
    }

    /// Снять явный выбор — пусть решает полка. Метка удаления — чтобы выбор не вернулся
    /// с другого устройства.
    public func clearChoice(_ name: String, at date: Date = Date()) throws {
        let id = AuthorName(name).key
        guard authors().contains(where: { $0.id == id }) else { return }
        try writeAuthors(authors().filter { $0.id != id })
        var deleted = deletedAuthors()
        deleted[id] = max(date, deleted[id] ?? date)
        try ProfileFiles.write(deleted, to: authorsDeletedURL)
        ProfileFiles.announce()
    }

    /// Итог слияния с другими устройствами.
    public func replaceAuthors(_ list: [FollowedAuthor], deleted: [String: Date]) throws {
        try writeAuthors(list)
        try ProfileFiles.write(deleted, to: authorsDeletedURL)
    }

    private func writeAuthors(_ list: [FollowedAuthor]) throws {
        let sorted = list.sorted { $0.id < $1.id }
        authorsCache = sorted
        try ProfileFiles.write(sorted, to: authorsURL)
    }

    // MARK: - Отметки (синхронизируются)

    public func marks() -> ReleaseMarks {
        if let marksCache { return marksCache }
        let loaded = ProfileFiles.read(ReleaseMarks.self, from: marksURL) ?? ReleaseMarks()
        marksCache = loaded
        return loaded
    }

    public func hide(_ keys: [String], at date: Date = Date()) throws {
        var marks = marks()
        marks.hide(keys, at: date)
        try writeMarks(marks)
        ProfileFiles.announce()
    }

    /// Из находок — те, о которых ещё никто не уведомлял; они же запоминаются.
    public func unannounced(_ findings: [ReleaseFinding], isDownloading: @Sendable (URL) -> Bool = { _ in false },
                            at date: Date = Date()) throws -> [ReleaseFinding] {
        var marks = marks()
        let fresh = ReleaseMatching.notices(findings, marks: marks, isDownloading: isDownloading)
        guard !fresh.isEmpty else { return [] }
        marks.announce(fresh.map(\.id), at: date)
        try writeMarks(marks)
        ProfileFiles.announce()
        return fresh
    }

    public func replaceMarks(_ marks: ReleaseMarks) throws {
        try writeMarks(marks)
    }

    private func writeMarks(_ marks: ReleaseMarks) throws {
        marksCache = marks
        try ProfileFiles.write(marks, to: marksURL)
    }

    // MARK: - Своё у устройства

    public func state() -> ReleaseCheckState {
        ProfileFiles.read(ReleaseCheckState.self, from: stateURL) ?? ReleaseCheckState()
    }

    public func save(_ state: ReleaseCheckState) throws {
        try ProfileFiles.write(state, to: stateURL)
    }

    public func findings() -> [ReleaseFinding] {
        ProfileFiles.read([ReleaseFinding].self, from: findingsURL) ?? []
    }

    public func save(_ findings: [ReleaseFinding]) throws {
        try ProfileFiles.write(findings, to: findingsURL)
    }
}
