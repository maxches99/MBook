import AVFoundation
import Foundation
import MBookDomain
import MBookSpeech
import Observation

/// Экспорт «радиоспектакля» в M4B с главами (ADR-104): в фоне, с ходом и отменой.
/// Те же голоса, что у чтения по ролям; модель новых вопросов не получает — только
/// то, что уже ответила по прочитанным главам.
@MainActor
@Observable
public final class RoleExportController {
    public enum Scope: String, CaseIterable, Identifiable, Sendable {
        case chapter, toEnd, book
        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .chapter: String(localized: "Эта глава")
            case .toEnd: String(localized: "Отсюда до конца")
            case .book: String(localized: "Вся книга")
            }
        }
    }

    public enum Phase: Equatable {
        case idle
        /// Доля готового и глава, которая озвучивается.
        case working(fraction: Double, chapter: String)
        case finishing
        case done(URL)
        case failed(String)
    }

    public private(set) var phase = Phase.idle
    public private(set) var addedToShelf = false

    public var isWorking: Bool {
        switch phase {
        case .working, .finishing: true
        default: false
        }
    }

    @ObservationIgnored private weak var reader: ReaderViewModel?
    @ObservationIgnored private let roles: RolePlayController
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(reader: ReaderViewModel, roles: RolePlayController) {
        self.reader = reader
        self.roles = roles
    }

    /// Главы для озвучки: номера в spine.
    func chapters(for scope: Scope) -> [Int] {
        guard let reader else { return [] }
        let count = reader.spineSizes.count
        switch scope {
        case .chapter: return [reader.position.spineIndex]
        case .toEnd: return Array(reader.position.spineIndex..<count)
        case .book: return Array(0..<count)
        }
    }

    public func start(_ scope: Scope) {
        guard !isWorking, let reader else { return }
        addedToShelf = false
        let spines = chapters(for: scope)
        let language = reader.bookLanguage
        let book = reader.recapBook(language: RecapLanguages.code(language ?? "en"))
        var metadata = M4BWriter.Metadata(
            title: reader.title, author: reader.record.authorLine,
            narrator: String(localized: "Чтение по ролям"), language: language.map(RecapLanguages.code)
        )
        let store = reader.store
        let record = reader.record
        phase = .working(fraction: 0, chapter: "")
        task = Task { [weak self] in
            guard let self else { return }
            metadata.cover = await store.coverData(for: record)
            do {
                await self.roles.prepare()
                let url = try await self.render(spines: spines, book: book, language: language, metadata: metadata)
                self.phase = .done(url)
            } catch is CancellationError {
                self.phase = .idle
            } catch {
                self.phase = .failed(error.localizedDescription)
            }
            self.task = nil
        }
    }

    public func cancel() {
        task?.cancel()
    }

    /// Снова к выбору, что озвучить.
    public func reset() {
        guard !isWorking else { return }
        phase = .idle
        addedToShelf = false
    }

    /// Готовый файл — на полку, как аудиокнига.
    public func addToShelf() async {
        guard case .done(let url) = phase, let reader, !addedToShelf else { return }
        do {
            _ = try await reader.store.importBook(from: url)
            addedToShelf = true
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    // MARK: - Работа

    private func render(spines: [Int], book: RecapBook, language: String?, metadata: M4BWriter.Metadata) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RolePlayExport", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pcm = folder.appendingPathComponent("speech.caf")
        let output = folder.appendingPathComponent(Self.fileName(metadata.title) + ".m4b")

        // Сначала тексты и разметка всех глав — чтобы ход считался по знакам, а не по главам.
        var plans: [(title: String, pieces: [RolePiece], spine: Int)] = []
        for spine in spines {
            try Task.checkCancellation()
            let text = await book.text(spine)
            guard DialogueMarkup.hasLetters(text) else { continue }
            let analysis = await roles.exportAnalysis(text: text, spine: spine)
            let pieces = RolePlanner.pieces(RolePlanner.sentences(in: text), in: text, script: analysis.script)
            if !pieces.isEmpty { plans.append((book.titles[spine], pieces, spine)) }
        }
        guard !plans.isEmpty else { throw M4BWriter.ExportError.empty }
        let total = max(plans.reduce(0) { $0 + $1.pieces.reduce(0) { $0 + $1.sentence.text.count } }, 1)
        let narrator = Speaker.voice(for: language)

        let renderer = try SpeechFileRenderer(url: pcm)
        var chapters: [M4BWriter.Chapter] = []
        var done = 0
        for plan in plans {
            chapters.append(M4BWriter.Chapter(title: plan.title, start: renderer.seconds))
            phase = .working(fraction: Double(done) / Double(total), chapter: plan.title)
            // Название главы — голосом рассказчика.
            if !plan.title.isEmpty {
                try await renderer.render(SpeechStyle.narrator.utterance(plan.title, fallback: narrator))
                try renderer.silence(0.8)
            }
            for (index, piece) in plan.pieces.enumerated() {
                try Task.checkCancellation()
                let style = roles.style(spine: plan.spine, line: piece.line) ?? .narrator
                try await renderer.render(style.utterance(piece.sentence.text, fallback: narrator))
                // Паузы: между репликами разных голосов — заметнее.
                let next = index + 1 < plan.pieces.count ? plan.pieces[index + 1].line : nil
                try renderer.silence(next != piece.line ? 0.35 : 0.15)
                done += piece.sentence.text.count
                if index % 8 == 0 { phase = .working(fraction: Double(done) / Double(total), chapter: plan.title) }
            }
            try renderer.silence(1.5)
        }
        phase = .finishing
        try await M4BWriter.write(pcm: pcm, chapters: chapters, metadata: metadata, to: output)
        try? FileManager.default.removeItem(at: pcm)
        return output
    }

    nonisolated static func fileName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "MBook" : cleaned).prefix(80))
    }
}
