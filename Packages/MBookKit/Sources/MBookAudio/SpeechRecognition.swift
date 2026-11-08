@preconcurrency import AVFoundation
import Foundation
import Speech

/// Распознавание речи аудиокниги на устройстве — для выравнивания с текстом
/// (ADR-049). Звук никуда не уходит.
///
/// Движки по порядку:
/// - `SpeechTranscriber` (iOS/macOS 26) — длинная речь, время каждого слова;
/// - `DictationTranscriber` (iOS/macOS 26) — тот же `SpeechAnalyzer`, но языков
///   у него больше: русский есть только здесь;
/// - `SFSpeechRecognizer` с `requiresOnDeviceRecognition` — до iOS 26 и для
///   языков, которых нет у новых.
/// Если язык книги не знает ни один — честно говорим об этом.
public enum SpeechEngine: String, Codable, Sendable {
    case transcriber, dictation, legacy
}

public enum RecognitionSupport: Sendable, Equatable {
    case available(SpeechEngine, locale: String)
    /// Язык не распознаётся на этом устройстве; строка — для человека.
    case unsupported(String)
}

public enum RecognitionError: LocalizedError {
    case denied
    case unsupported(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .denied:
            String(localized: "Нет разрешения на распознавание речи. Его можно дать в Настройках → Конфиденциальность → Распознавание речи.")
        case .unsupported(let message), .failed(let message): message
        }
    }
}

public struct SpeechRecognizer: Sendable {
    public let engine: SpeechEngine
    public let locale: Locale

    public init(engine: SpeechEngine, locale: Locale) {
        self.engine = engine
        self.locale = locale
    }

    /// Кусок, который распознаётся за раз. На краях — перекрытие: слово, разрезанное
    /// границей, целиком попадает в один из кусков.
    public static let chunkSeconds: Double = 120
    static let overlap: Double = 2

    // MARK: - Какой язык распознаётся

    /// Чем распознавать речь на языке книги. `language` — код из метаданных книги
    /// («ru», «en-US»); нет его — язык системы.
    public static func support(language: String?) async -> RecognitionSupport {
        let wanted = Locale(identifier: language?.replacingOccurrences(of: "_", with: "-") ?? Locale.current.identifier)
        if #available(iOS 26.0, macOS 26.0, *) {
            // `supportedLocale(equivalentTo:)` отвечает «ru_RU» и там, где русского
            // нет, — поэтому ищем в самом списке.
            if SpeechTranscriber.isAvailable, let match = best(await SpeechTranscriber.supportedLocales, for: wanted) {
                return .available(.transcriber, locale: match.identifier)
            }
            if let match = best(await DictationTranscriber.supportedLocales, for: wanted) {
                return .available(.dictation, locale: match.identifier)
            }
        }
        if let match = best(Array(SFSpeechRecognizer.supportedLocales()), for: wanted),
           let recognizer = SFSpeechRecognizer(locale: match), recognizer.supportsOnDeviceRecognition {
            return .available(.legacy, locale: match.identifier)
        }
        let name = Locale.current.localizedString(forLanguageCode: wanted.language.languageCode?.identifier ?? "") ?? wanted.identifier
        return .unsupported(String(localized: "Распознавание речи на этом устройстве не знает язык книги (\(name)), поэтому сопоставить текст с аудиокнигой не получится. Место по-прежнему переносится примерно — по доле главы."))
    }

    /// Та же страна, иначе «главная» страна языка (ru → ru_RU, а не ru_UA), иначе
    /// любая с тем же языком.
    static func best(_ locales: [Locale], for wanted: Locale) -> Locale? {
        guard let language = wanted.language.languageCode?.identifier else { return nil }
        let same = locales.filter { $0.language.languageCode?.identifier == language }
        let home = Locale.Language(identifier: Locale.Language(identifier: language).maximalIdentifier).region?.identifier
        let region = wanted.region?.identifier ?? home
        return same.first { $0.region?.identifier == region }
            ?? same.first { $0.region?.identifier == home }
            ?? same.first
    }

    // MARK: - Подготовка

    /// Разрешение (нужно только старому движку) и модель языка. Модель новых
    /// движков скачивает система; `progress` — доля загрузки.
    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        switch engine {
        case .legacy:
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard status == .authorized else { throw RecognitionError.denied }
        case .transcriber, .dictation:
            guard #available(iOS 26.0, macOS 26.0, *) else { throw RecognitionError.unsupported(String(localized: "Нужна iOS 26 или macOS 26")) }
            let module = makeModule()
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
            let observation = request.progress.observe(\.fractionCompleted) { value, _ in progress(value.fractionCompleted) }
            defer { observation.invalidate() }
            try await request.downloadAndInstall()
        }
    }

    /// Готово ли распознавание без сети прямо сейчас: у новых движков модель языка уже
    /// на устройстве, у старого — разрешение дано и язык распознаётся на устройстве.
    /// Ничего не скачивает и разрешения не спрашивает — для диктовки «Отметить момент»
    /// (ADR-117), которая может начаться с экрана блокировки.
    public func isReady() async -> Bool {
        switch engine {
        case .legacy:
            guard SFSpeechRecognizer.authorizationStatus() == .authorized,
                  let recognizer = SFSpeechRecognizer(locale: locale) else { return false }
            return recognizer.supportsOnDeviceRecognition
        case .transcriber, .dictation:
            guard #available(iOS 26.0, macOS 26.0, *) else { return false }
            return await AssetInventory.status(forModules: [makeModule()]) == .installed
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private func makeModule() -> any SpeechModule {
        switch engine {
        case .dictation:
            DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        default:
            SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        }
    }

    // MARK: - Кусок звука

    /// Слова куска `chunk` файла `url`; время — секунды внутри файла.
    public func transcribe(_ url: URL, chunk: AudioChunk) async throws -> [RecognizedWord] {
        let from = max(chunk.from - Self.overlap, 0)
        let to = chunk.to + Self.overlap
        let words: [RecognizedWord]
        switch engine {
        case .legacy:
            words = try await transcribeLegacy(url, from: from, to: to)
        case .transcriber, .dictation:
            guard #available(iOS 26.0, macOS 26.0, *) else { throw RecognitionError.unsupported(String(localized: "Нужна iOS 26 или macOS 26")) }
            words = try await transcribeAnalyzer(url, from: from, to: to)
        }
        // Из перекрытия берём только слова, начавшиеся внутри своего куска.
        return words
            .map { RecognizedWord(text: $0.text, start: $0.start + from, end: $0.end + from) }
            .filter { $0.start >= chunk.from - 0.01 && $0.start < chunk.to }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private func transcribeAnalyzer(_ url: URL, from: Double, to: Double) async throws -> [RecognizedWord] {
        let module = makeModule()
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            ?? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffers = try AudioSlice.read(url, from: from, to: to, format: format)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        for buffer in buffers { continuation.yield(AnalyzerInput(buffer: buffer)) }
        continuation.finish()

        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .utility, modelRetention: .lingering))
        let collecting: Task<[RecognizedWord], Error>
        if let module = module as? SpeechTranscriber {
            collecting = Task {
                var words: [RecognizedWord] = []
                for try await result in module.results { words += Self.words(in: result.text) }
                return words
            }
        } else if let module = module as? DictationTranscriber {
            collecting = Task {
                var words: [RecognizedWord] = []
                for try await result in module.results { words += Self.words(in: result.text) }
                return words
            }
        } else {
            return []
        }
        do {
            if let last = try await analyzer.analyzeSequence(stream) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collecting.cancel()
            throw error
        }
        return try await collecting.value
    }

    /// Слова из результата: распознаватель отдаёт куски с временем, иногда мельче
    /// слова («1», «8», «12-м »). Кусок без пробела в конце — продолжение слова.
    @available(iOS 26.0, macOS 26.0, *)
    static func words(in text: AttributedString) -> [RecognizedWord] {
        var words: [RecognizedWord] = []
        var current = ""
        var start: Double?
        var end = 0.0
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let start { words.append(RecognizedWord(text: trimmed, start: start, end: max(end, start))) }
            current = ""
            start = nil
        }
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let range = run.audioTimeRange {
                if start == nil { start = range.start.seconds }
                end = range.end.seconds
            }
            current += piece
            if piece.last?.isWhitespace == true { flush() }
        }
        flush()
        return words
    }

    private func transcribeLegacy(_ url: URL, from: Double, to: Double) async throws -> [RecognizedWord] {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            throw RecognitionError.unsupported(String(localized: "Распознавание этого языка на устройстве недоступно"))
        }
        recognizer.queue = OperationQueue()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffers = try AudioSlice.read(url, from: from, to: to, format: format)
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        for buffer in buffers { request.append(buffer) }
        request.endAudio()

        let once = Once()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[RecognizedWord], Error>) in
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result, result.isFinal {
                        let words = result.bestTranscription.segments.map {
                            RecognizedWord(text: $0.substring, start: $0.timestamp, end: $0.timestamp + $0.duration)
                        }
                        if once.claim() { continuation.resume(returning: words) }
                    } else if let error {
                        // «Речь не найдена» — тишина или музыка: слов нет, это не ошибка.
                        let nsError = error as NSError
                        if nsError.domain == "kAFAssistantErrorDomain", [203, 1110].contains(nsError.code) {
                            if once.claim() { continuation.resume(returning: []) }
                        } else if once.claim() {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                once.task = task
            }
        } onCancel: {
            once.cancel()
        }
    }
}

/// Ответ распознавателя приходит один раз, даже если он зовёт обработчик дважды.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    var task: SFSpeechRecognitionTask? {
        get { lock.withLock { storedTask } }
        set { lock.withLock { storedTask = newValue } }
    }
    private var storedTask: SFSpeechRecognitionTask?

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }

    func cancel() { task?.cancel() }
}

/// Отрезок звукового файла в нужном распознавателю формате: M4B, M4A, MP3 —
/// всё, что читает `AVAudioFile`. Читается только отрезок, не весь файл.
enum AudioSlice {
    static func read(_ url: URL, from: Double, to: Double, format: AVAudioFormat) throws -> [AVAudioPCMBuffer] {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        let rate = source.sampleRate
        let first = AVAudioFramePosition(from * rate)
        guard first < file.length else { return [] }
        let count = AVAudioFrameCount(min(AVAudioFramePosition((to - from) * rate), file.length - first))
        guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count) else { return [] }
        file.framePosition = first
        try file.read(into: input, frameCount: count)
        guard let converter = AVAudioConverter(from: source, to: format) else {
            throw RecognitionError.failed(String(localized: "Не удалось перевести звук в формат распознавателя"))
        }
        // Отдаём кусками по 10 секунд: распознавателю так привычнее, чем одним буфером.
        let step = AVAudioFrameCount(format.sampleRate * 10)
        let capacity = AVAudioFrameCount(Double(input.frameLength) * format.sampleRate / rate) + 4096
        var buffers: [AVAudioPCMBuffer] = []
        nonisolated(unsafe) var consumed = false
        var produced: AVAudioFrameCount = 0
        while produced < capacity {
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: step) else { break }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return input
            }
            if let error { throw error }
            if output.frameLength > 0 { buffers.append(output) }
            produced += output.frameLength
            if status == .endOfStream || status == .error || output.frameLength == 0 { break }
        }
        return buffers
    }
}
