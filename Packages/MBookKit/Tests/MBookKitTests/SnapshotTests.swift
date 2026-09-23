import Foundation
import MBookCheck
import Testing

/// Снапшоты дерева разбора на корпусе (ROADMAP M1): метаданные, оглавление, дерево
/// каждой главы и тела сносок в JSON. Любое изменение парсеров видно в диффе
/// снапшота — ревью решает, это починка или поломка.
///
/// Перезаписать после намеренного изменения:
///
///     SNAPSHOT_RECORD=1 swift test --filter SnapshotTests
@Suite("Снапшоты дерева")
struct SnapshotTests {
    /// Эталоны читаем из исходников, а не из копии в бандле: после перезаписи
    /// бандл до пересборки держал бы старые.
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Snapshots", isDirectory: true)

    static var recording: Bool { ProcessInfo.processInfo.environment["SNAPSHOT_RECORD"] == "1" }

    @Test("Дерево разбора совпадает со снапшотом", arguments: CorpusTests.books)
    func snapshot(_ name: String) async throws {
        let actual = await DocumentSnapshot.json(for: CorpusTests.directory.appendingPathComponent(name))
        let file = Self.directory.appendingPathComponent(name + ".json")

        if Self.recording {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try actual.write(to: file, atomically: true, encoding: .utf8)
            return
        }
        guard let expected = try? String(contentsOf: file, encoding: .utf8) else {
            Issue.record("нет снапшота \(file.lastPathComponent): SNAPSHOT_RECORD=1 swift test --filter SnapshotTests")
            return
        }
        guard actual != expected else { return }

        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-snapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let actualFile = output.appendingPathComponent(name + ".json")
        try? actual.write(to: actualFile, atomically: true, encoding: .utf8)

        let expectedLines = expected.components(separatedBy: "\n")
        let actualLines = actual.components(separatedBy: "\n")
        let line = zip(expectedLines, actualLines).enumerated().first { $1.0 != $1.1 }?.offset
            ?? min(expectedLines.count, actualLines.count)
        let was = line < expectedLines.count ? expectedLines[line].trimmingCharacters(in: .whitespaces) : "—"
        let now = line < actualLines.count ? actualLines[line].trimmingCharacters(in: .whitespaces) : "—"
        Issue.record("""
        \(name): дерево разошлось со снапшотом, строка \(line + 1)
          было:  \(was)
          стало: \(now)
          diff \(file.path) \(actualFile.path)
        """)
    }
}
