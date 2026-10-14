import AVFoundation
import Foundation
@testable import MBookAudio
@testable import MBookReader
@testable import MBookSpeech
@testable import MBookTypeset
import Testing

/// Подделка модели: на каждую реплику куска отвечает «Пьер | male» и записывает запросы.
final class FakeRolesModel: RecapLanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RecapRequest] = []
    var refuse = false

    var requests: [RecapRequest] { lock.withLock { recorded } }

    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
        lock.withLock { recorded.append(request) }
        let count = request.prompt.components(separatedBy: "] ").count - 1
        let answer = (1...max(count, 1)).map { "\($0): Пьер | male" }.joined(separator: "\n")
        let refuse = refuse
        return AsyncThrowingStream { continuation in
            if refuse { continuation.finish(throwing: RecapModelError.refused); return }
            continuation.yield(answer)
            continuation.finish()
        }
    }
}

@Suite("Радиоспектакль: модель и кэш")
struct RoleAttributionEngineTests {
    let text = """
    Пьер вошёл в комнату.
    — Здравствуй.
    — Здравствуй, — ответила Соня.
    Долго молчали.
    — Как ты?
    """

    @Test func batchesNumberLinesAndSkipResolved() {
        let script = DialogueMarkup.script(for: text)
        let all = RoleAttributionEngine.batches(script: script, text: text, unresolved: [0, 2], size: 10_000)
        #expect(all.count == 1)
        #expect(all[0].lines == [0, 1, 2])
        #expect(all[0].text.contains("[1] — Здравствуй."))
        #expect(all[0].text.contains("[3] — Как ты?"))
        // Маленький размер — несколько кусков, нумерация в каждом с единицы.
        let small = RoleAttributionEngine.batches(script: script, text: text, unresolved: [0, 2], size: 40)
        #expect(small.count >= 2)
        #expect(small.allSatisfy { $0.text.contains("[1] ") })
        #expect(RoleAttributionEngine.batches(script: script, text: text, unresolved: [], size: 10_000).isEmpty)
    }

    @Test func parserGroundsNames() {
        let response = """
        1: Пьер | male
        [2] - Наполеон | male
        3: ? | female
        junk
        """
        let answers = RoleResponseParser.parse(response, count: 3, grounding: text)
        #expect(answers[1] == ModelLineAnswer(name: "Пьер", gender: .male))
        // Наполеона в куске нет — имя отброшено, пол остаётся.
        #expect(answers[2] == ModelLineAnswer(name: nil, gender: .male))
        #expect(answers[3] == ModelLineAnswer(name: nil, gender: .female))
    }

    @Test func engineAsksOnceAndCaches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("roles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RoleAttributionCache(book: "book", root: root)
        let model = FakeRolesModel()
        let engine = RoleAttributionEngine(model: model, cache: cache, language: "ru")
        let script = DialogueMarkup.script(for: text)
        let answers = try await engine.resolve(script: script, text: text, unresolved: [0, 2], names: ["Пьер", "Соня"])
        #expect(answers[script.lines[0].key]?.name == "Пьер")
        #expect(model.requests.count == 1)
        #expect(model.requests[0].kind == .roles)
        #expect(model.requests[0].instructions.contains("Пьер"))
        _ = try await engine.resolve(script: script, text: text, unresolved: [0, 2], names: [])
        #expect(model.requests.count == 1)
        // С диска — новым кэшем.
        let reloaded = RoleAttributionCache(book: "book", root: root)
        #expect(await reloaded.answers(for: script).count == 3)

        let names = NameMatcher([NameIndex.Entry(name: "Пьер", stem: "Пьер", count: 5, firstSpine: 0, firstOffset: 0),
                                 NameIndex.Entry(name: "Соня", stem: BookSearch.stem("Соня"), count: 5, firstSpine: 0, firstOffset: 0)])
        let attributions = SpeakerAttribution.attribute(script, in: text, names: names, model: answers)
        #expect(attributions[0].source == .model)
        #expect(attributions[1].source == .remark)
    }

    @Test func refusalIsCachedAsEmpty() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("roles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FakeRolesModel()
        model.refuse = true
        let engine = RoleAttributionEngine(model: model, cache: RoleAttributionCache(book: "b", root: root), language: "ru")
        let script = DialogueMarkup.script(for: text)
        let answers = try await engine.resolve(script: script, text: text, unresolved: [0], names: [])
        #expect(answers.values.allSatisfy { $0.name == nil })
        _ = try await engine.resolve(script: script, text: text, unresolved: [0], names: [])
        #expect(model.requests.count == 1)
    }
}

@Suite("Радиоспектакль: M4B с главами")
struct M4BWriterTests {
    @Test func writesChaptersReadableByAudiobookLoader() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("m4b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pcm = folder.appendingPathComponent("speech.caf")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 22_050, channels: 1, interleaved: false)!
        do {
            let file = try AVAudioFile(forWriting: pcm, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let frames = AVAudioFrameCount(22_050 * 6)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            for index in 0..<Int(frames) { buffer.floatChannelData![0][index] = 0.2 * sin(Float(index) * 0.05) }
            try file.write(from: buffer)
        }
        let output = folder.appendingPathComponent("book.m4b")
        try await M4BWriter.write(
            pcm: pcm,
            chapters: [.init(title: "Глава первая", start: 0), .init(title: "Chapter Two", start: 2.5), .init(title: "За концом", start: 99)],
            metadata: .init(title: "Книга", author: "Автор", language: "ru"),
            to: output
        )
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 6) < 0.3)
        let chapters = await AudiobookLoader.chapters(of: asset, duration: duration)
        #expect(chapters.map(\.title) == ["Глава первая", "Chapter Two"])
        #expect(abs((chapters.last?.start ?? 0) - 2.5) < 0.05)
        let metadata = try await asset.load(.commonMetadata)
        let title = try await AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
        #expect(title == "Книга")
    }

    @Test func timedDropsEmptyChapters() {
        let timed = M4BWriter.timed([.init(title: "A", start: 0), .init(title: "B", start: 0), .init(title: "C", start: 3)], duration: 5)
        #expect(timed.map(\.title) == ["B", "C"] || timed.map(\.title) == ["A", "C"])
        #expect(timed.last?.length == 2)
    }

    @Test func exportFileName() {
        #expect(RoleExportController.fileName("Война и мир: том 1/2") == "Война и мир  том 1 2")
        #expect(RoleExportController.fileName("  ") == "MBook")
    }
}
