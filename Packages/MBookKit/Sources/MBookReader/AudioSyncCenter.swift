import Foundation
import MBookAudio
import MBookDomain
import MBookLibrary
import MBookSpeech
import MBookTypeset
import Observation

/// Сопоставление аудиокниги с текстом (ADR-049): распознать речь на устройстве
/// кусками, выровнять с текстом, сохранить карту рядом с аудиокнигой.
///
/// Одно на приложение: распознавание идёт, пока открыт любой экран, и его видно
/// и в проигрывателе, и в читалке. Прервали (пауза, закрыли приложение, ошибка) —
/// продолжается с первого нераспознанного куска: распознанное лежит на диске.
@MainActor
@Observable
public final class AudioSyncCenter {
    public static let shared = AudioSyncCenter()

    public enum Phase: Equatable, Sendable {
        /// Карты нет, распознавание не начинали.
        case idle
        case preparing
        /// Система скачивает модель языка.
        case downloading(Double)
        /// Доля распознанного звука.
        case recognizing(Double)
        case aligning
        /// Остановили на полпути — можно продолжить.
        case paused(Double)
        /// Карта готова; доля слов текста, найденных в звуке.
        case ready(coverage: Double)
        case unsupported(String)
        case failed(String, progress: Double)

        public var isRunning: Bool {
            switch self {
            case .preparing, .downloading, .recognizing, .aligning: true
            default: false
            }
        }
    }

    /// Состояние по аудиокнигам.
    public private(set) var phases: [UUID: Phase] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Прочитанные карты: аудиокнига → (хеш текста, карта).
    @ObservationIgnored private var maps: [UUID: (textHash: String, map: AudioSyncMap)] = [:]

    public init() {}

    public func phase(for audiobookID: UUID) -> Phase {
        phases[audiobookID] ?? .idle
    }

    static let transcriptName = "transcript.json"

    static func mapName(textHash: String) -> String {
        "sync-\(textHash.prefix(16)).json"
    }

    // MARK: - Карта

    /// Готовая карта для аудиокниги и связанного с ней текста — или nil.
    public func map(audiobookID: UUID, store: LibraryStore) async -> AudioSyncMap? {
        guard let text = await store.textBook(forAudiobook: audiobookID) else { return nil }
        if let cached = maps[audiobookID], cached.textHash == text.contentHash, cached.map.textSpine == text.spineVersion {
            return cached.map
        }
        let url = await store.audiobookFolder(audiobookID).appendingPathComponent(Self.mapName(textHash: text.contentHash))
        let map = await Task.detached(priority: .utility) { () -> AudioSyncMap? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(AudioSyncMap.self, from: data)
        }.value
        guard let map, map.version == AudioSyncMap.currentVersion, map.textHash == text.contentHash,
              map.textSpine == text.spineVersion else { return nil }
        maps[audiobookID] = (text.contentHash, map)
        return map
    }

    /// Состояние с диска: карта есть — готово; распознано не всё — пауза.
    public func refresh(audiobookID: UUID, store: LibraryStore) async {
        guard !phase(for: audiobookID).isRunning else { return }
        if let map = await map(audiobookID: audiobookID, store: store) {
            phases[audiobookID] = .ready(coverage: map.coverage)
            return
        }
        if case .unsupported = phase(for: audiobookID) { return }
        guard let audio = await store.book(id: audiobookID),
              let document = try? await store.open(audio) as? AudiobookDocument else { return }
        let url = await store.audiobookFolder(audiobookID).appendingPathComponent(Self.transcriptName)
        let transcript = await Self.loadTranscript(url)
        let chunks = AudioChunk.plan(document.manifest, seconds: SpeechRecognizer.chunkSeconds).count
        if let transcript, transcript.nextChunk > 0, chunks > 0 {
            phases[audiobookID] = .paused(Double(min(transcript.nextChunk, chunks)) / Double(chunks))
        } else if case .failed = phase(for: audiobookID) {
            // Ошибку показываем, пока не нажали «Попробовать снова».
        } else {
            phases[audiobookID] = .idle
        }
    }

    // MARK: - Запуск и пауза

    public func start(audiobookID: UUID, store: LibraryStore) {
        guard tasks[audiobookID] == nil else { return }
        phases[audiobookID] = .preparing
        tasks[audiobookID] = Task { [weak self] in
            await self?.run(audiobookID: audiobookID, store: store)
            self?.tasks[audiobookID] = nil
        }
    }

    /// Остановить: распознанное остаётся, продолжим с того же куска.
    public func pause(audiobookID: UUID) {
        tasks[audiobookID]?.cancel()
    }

    /// Выбросить карту и распознанное и начать заново.
    public func reset(audiobookID: UUID, store: LibraryStore) async {
        tasks[audiobookID]?.cancel()
        tasks[audiobookID] = nil
        maps[audiobookID] = nil
        let folder = await store.audiobookFolder(audiobookID)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent == Self.transcriptName
            || (file.lastPathComponent.hasPrefix("sync-") && file.pathExtension == "json") {
            try? FileManager.default.removeItem(at: file)
        }
        phases[audiobookID] = .idle
    }

    private func run(audiobookID: UUID, store: LibraryStore) async {
        var progress = 0.0
        do {
            guard let audio = await store.book(id: audiobookID),
                  let audioDocument = try await store.open(audio) as? AudiobookDocument else {
                throw RecognitionError.failed(String(localized: "Аудиокнига не открывается"))
            }
            guard let text = await store.textBook(forAudiobook: audiobookID) else {
                throw RecognitionError.failed(String(localized: "У аудиокниги нет текстовой книги"))
            }
            let textDocument = try await store.open(text)

            // Язык — по тексту: у аудиофайлов его обычно не пишут.
            let support = await SpeechRecognizer.support(language: textDocument.metadata.language)
            guard case .available(let engine, let localeID) = support else {
                if case .unsupported(let message) = support { phases[audiobookID] = .unsupported(message) }
                return
            }
            let recognizer = SpeechRecognizer(engine: engine, locale: Locale(identifier: localeID))
            try await recognizer.prepare { [weak self] value in
                Task { @MainActor in
                    guard let self else { return }
                    switch self.phases[audiobookID] {
                    case .preparing?, .downloading?: self.phases[audiobookID] = .downloading(value)
                    default: break
                    }
                }
            }
            try Task.checkCancellation()

            let folder = await store.audiobookFolder(audiobookID)
            let transcriptURL = folder.appendingPathComponent(Self.transcriptName)
            let manifest = audioDocument.manifest
            let chunks = AudioChunk.plan(manifest, seconds: SpeechRecognizer.chunkSeconds)
            var transcript = await Self.loadTranscript(transcriptURL)
                .flatMap { $0.audioHash == audio.contentHash && $0.locale == localeID && $0.chunkSeconds == SpeechRecognizer.chunkSeconds ? $0 : nil }
                ?? AudioTranscript(audioHash: audio.contentHash, locale: localeID, engine: engine.rawValue, chunkSeconds: SpeechRecognizer.chunkSeconds)

            let starts = manifest.trackStarts
            let total = max(chunks.count, 1)
            progress = Double(min(transcript.nextChunk, total)) / Double(total)
            phases[audiobookID] = .recognizing(progress)
            while transcript.nextChunk < chunks.count {
                try Task.checkCancellation()
                let chunk = chunks[transcript.nextChunk]
                let file = audioDocument.files[chunk.track]
                let offset = starts[chunk.track]
                let words = try await recognizer.transcribe(file, chunk: chunk)
                try Task.checkCancellation()
                transcript.words += words.map { RecognizedWord(text: $0.text, start: $0.start + offset, end: $0.end + offset) }
                transcript.nextChunk += 1
                try await Self.save(transcript, to: transcriptURL)
                progress = Double(transcript.nextChunk) / Double(total)
                phases[audiobookID] = .recognizing(progress)
            }

            phases[audiobookID] = .aligning
            let chapters = await Self.chapters(of: textDocument)
            try Task.checkCancellation()
            let words = transcript.words
            let locale = Locale(identifier: localeID)
            let result = await Task.detached(priority: .utility) {
                AudioAligner.align(chapters: chapters, words: words, locale: locale)
            }.value
            let map = AudioSyncMap(
                textHash: text.contentHash, audioHash: audio.contentHash, locale: localeID,
                coverage: result.coverage, sentences: result.sentences,
                textSpine: textDocument.spineVersion == 1 ? nil : textDocument.spineVersion
            )
            let mapURL = folder.appendingPathComponent(Self.mapName(textHash: text.contentHash))
            try await Self.save(map, to: mapURL)
            maps[audiobookID] = (text.contentHash, map)
            phases[audiobookID] = .ready(coverage: map.coverage)
        } catch is CancellationError {
            phases[audiobookID] = .paused(progress)
        } catch {
            if Task.isCancelled {
                phases[audiobookID] = .paused(progress)
            } else {
                phases[audiobookID] = .failed(error.localizedDescription, progress: progress)
            }
        }
    }

    /// Главы текста так, как их видит читалка: текст без переносов и предложения
    /// чтения вслух.
    static func chapters(of document: any BookDocument) async -> [AudioAligner.Chapter] {
        let search = BookSearchService(document: document, settings: ReaderSettings())
        var chapters: [AudioAligner.Chapter] = []
        for item in document.spine {
            if Task.isCancelled { return [] }
            let text = await search.chapterText(at: item.index)
            chapters.append(AudioAligner.Chapter(spine: item.index, text: text, sentences: SentenceSplitter.ranges(in: text)))
        }
        return chapters
    }

    static func loadTranscript(_ url: URL) async -> AudioTranscript? {
        await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(AudioTranscript.self, from: data)
        }.value
    }

    static func save<Value: Encodable & Sendable>(_ value: Value, to url: URL) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
        }.value
    }
}
