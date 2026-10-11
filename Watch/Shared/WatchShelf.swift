import Foundation
import MBookWatchLink

/// Общая папка приложения часов и их виджетов: последний снимок с iPhone и ответы
/// на слово дня. Виджеты часов читают её сами — приложение может быть не запущено.
enum WatchShelf {
    static let groupID = "group.com.maxchesnikov.mbook.watch"

    private static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    private static var snapshotURL: URL? { directory?.appendingPathComponent("watch-snapshot.json") }

    static func load() -> WatchSnapshot {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url) else { return .empty }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode(WatchSnapshot.self, from: data)) ?? .empty
    }

    static func save(_ snapshot: WatchSnapshot) {
        guard let directory, let url = snapshotURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? encoder.encode(snapshot).write(to: url, options: .atomic)
    }

    // MARK: - Ответы на слово дня

    private static var defaults: UserDefaults { UserDefaults(suiteName: groupID) ?? .standard }

    /// Ответ на слово этого дня: true — «помню», false — «не помню», nil — ещё не отвечали.
    static func answer(for wordID: UUID, day: String) -> Bool? {
        guard let stored = defaults.dictionary(forKey: "answers")?["\(day)/\(wordID.uuidString)"] as? Bool else { return nil }
        return stored
    }

    /// Хранятся ответы только последней недели: старше никто не спросит.
    static func setAnswer(_ remembered: Bool, for wordID: UUID, day: String) {
        var answers = defaults.dictionary(forKey: "answers") ?? [:]
        answers["\(day)/\(wordID.uuidString)"] = remembered
        let keys = answers.keys.sorted()
        for key in keys.dropLast(7) { answers[key] = nil }
        defaults.set(answers, forKey: "answers")
    }
}

/// Виды виджетов часов. Строки — `kind` в расширении, менять их нельзя: по ним
/// система узнаёт уже поставленные на циферблат.
enum WatchWidgetKind {
    static let goal = "watch-goal"
    static let book = "watch-book"
    static let word = "watch-word"
}
