@preconcurrency import AVFoundation
import Foundation
import MBookAudio
import Observation
@preconcurrency import Speech

/// Ответ голосом (ADR-110): микрофон → распознавание на устройстве → текст в поле
/// ответа. Те же движки, что у сопоставления аудиокниги (ADR-049): `SpeechAnalyzer`
/// с `SpeechTranscriber` или `DictationTranscriber` на iOS/macOS 26, иначе
/// `SFSpeechRecognizer` строго на устройстве. Звук никуда не уходит и не пишется.
@MainActor
@Observable
public final class VoiceAnswerRecorder {
    public enum Phase: Equatable {
        case idle
        /// Разрешения и модель языка.
        case preparing
        case listening
        case failed(String)
    }

    public private(set) var phase = Phase.idle
    /// Распознанное на этот момент: окончательное и черновой хвост.
    public private(set) var text = ""

    private var session: (any VoiceSession)?

    public init() {}

    public var isListening: Bool { phase == .listening }

    /// Начать слушать. `language` — код языка ответа («ru», «en»).
    public func start(language: String?) async {
        guard session == nil else { return }
        text = ""
        phase = .preparing
        do {
            guard await Self.microphoneAllowed() else {
                throw RecognitionError.failed(String(localized: "Нет доступа к микрофону. Его можно дать в Настройках → Конфиденциальность → Микрофон."))
            }
            let support = await SpeechRecognizer.support(language: language)
            guard case .available(let engine, let identifier) = support else {
                throw RecognitionError.unsupported(String(localized: "Распознавание речи на этом устройстве не знает язык ответа."))
            }
            let locale = Locale(identifier: identifier)
            try await SpeechRecognizer(engine: engine, locale: locale).prepare { _ in }
            let update: @Sendable (String) -> Void = { [weak self] value in
                Task { @MainActor in self?.text = value }
            }
            let new: any VoiceSession
            if #available(iOS 26.0, macOS 26.0, *), engine != .legacy {
                new = try await AnalyzerVoiceSession.start(engine: engine, locale: locale, update: update)
            } else {
                new = try LegacyVoiceSession.start(locale: locale, update: update)
            }
            session = new
            phase = .listening
        } catch {
            Self.deactivateAudio()
            phase = .failed(error.localizedDescription)
        }
    }

    /// Перестать слушать; итог — в `text`.
    @discardableResult
    public func stop() async -> String {
        guard let session else {
            if phase != .idle, case .failed = phase {} else { phase = .idle }
            return text
        }
        self.session = nil
        if let final = await session.finish(), !final.isEmpty { text = final }
        Self.deactivateAudio()
        phase = .idle
        return text
    }

    public func cancel() {
        session?.cancel()
        session = nil
        Self.deactivateAudio()
        phase = .idle
    }

    // MARK: - Разрешения и звук

    static func microphoneAllowed() async -> Bool {
        #if os(iOS)
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return await AVAudioApplication.requestRecordPermission()
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
        #endif
    }

    nonisolated static func activateAudio() throws {
        #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        try audio.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
    }

    nonisolated static func deactivateAudio() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// Сеанс распознавания: звук идёт, текст обновляется, `finish` — итог.
protocol VoiceSession: AnyObject, Sendable {
    func finish() async -> String?
    func cancel()
}

/// Звук с микрофона. Обработчик ставится вне главного актора: его зовут на
/// звуковом потоке.
final class MicrophoneTap: @unchecked Sendable {
    let engine = AVAudioEngine()
    /// Как включить звук перед записью: у ответа голосом — своё, у заметки к моменту
    /// (ADR-117) — с микрофоном наушников.
    private let activate: @Sendable () throws -> Void
    /// Кто ещё слушает тот же звук: уровень для конца по тишине, запись в файл.
    private let monitor: (@Sendable (AVAudioPCMBuffer) -> Void)?

    init(activate: @escaping @Sendable () throws -> Void = { try VoiceAnswerRecorder.activateAudio() },
         monitor: (@Sendable (AVAudioPCMBuffer) -> Void)? = nil) {
        self.activate = activate
        self.monitor = monitor
    }

    var inputFormat: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }

    func start(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        try activate()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let monitor = monitor
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            handler(buffer)
            monitor?(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// Перевод буферов микрофона в формат распознавателя.
final class BufferConverter: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let output: AVAudioFormat
    private let lock = NSLock()

    init(from input: AVAudioFormat, to output: AVAudioFormat) {
        self.output = output
        converter = input == output ? nil : AVAudioConverter(from: input, to: output)
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        return lock.withLock {
            let ratio = output.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
            guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
            nonisolated(unsafe) var consumed = false
            var error: NSError?
            converter.convert(to: result, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            return error == nil && result.frameLength > 0 ? result : nil
        }
    }
}

// MARK: - SpeechAnalyzer

@available(iOS 26.0, macOS 26.0, *)
final class AnalyzerVoiceSession: VoiceSession, @unchecked Sendable {
    private let microphone: MicrophoneTap
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<String, Never>?

    private init(microphone: MicrophoneTap) {
        self.microphone = microphone
    }

    static func start(engine: SpeechEngine, locale: Locale, microphone: MicrophoneTap = MicrophoneTap(),
                      update: @escaping @Sendable (String) -> Void) async throws -> AnalyzerVoiceSession {
        let session = AnalyzerVoiceSession(microphone: microphone)
        try await session.begin(engine: engine, locale: locale, update: update)
        return session
    }

    private func begin(engine: SpeechEngine, locale: Locale, update: @escaping @Sendable (String) -> Void) async throws {
        let module: any SpeechModule
        let transcript = Transcript(update: update)
        switch engine {
        case .dictation:
            let dictation = DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [.punctuation],
                                                 reportingOptions: [.volatileResults], attributeOptions: [])
            module = dictation
            results = Task {
                do {
                    for try await result in dictation.results {
                        transcript.add(String(result.text.characters), isFinal: result.isFinal)
                    }
                } catch {}
                return transcript.value
            }
        default:
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults],
                                                attributeOptions: [])
            module = transcriber
            results = Task {
                do {
                    for try await result in transcriber.results {
                        transcript.add(String(result.text.characters), isFinal: result.isFinal)
                    }
                } catch {}
                return transcript.value
            }
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw RecognitionError.failed(String(localized: "Распознаватель не принял звук микрофона."))
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input = continuation
        try await analyzer.start(inputSequence: stream)
        let converter = BufferConverter(from: microphone.inputFormat, to: format)
        try microphone.start { buffer in
            if let converted = converter.convert(buffer) { continuation.yield(AnalyzerInput(buffer: converted)) }
        }
    }

    func finish() async -> String? {
        microphone.stop()
        input?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        return await results?.value
    }

    func cancel() {
        microphone.stop()
        input?.finish()
        results?.cancel()
        let analyzer = analyzer
        Task { await analyzer?.cancelAndFinishNow() }
    }
}

/// Окончательные куски и черновой хвост — в одну строку.
final class Transcript: @unchecked Sendable {
    private let lock = NSLock()
    private var finalized = ""
    private var volatile = ""
    private let update: @Sendable (String) -> Void

    init(update: @escaping @Sendable (String) -> Void) {
        self.update = update
    }

    func add(_ text: String, isFinal: Bool) {
        let value: String = lock.withLock {
            if isFinal {
                finalized += text
                volatile = ""
            } else {
                volatile = text
            }
            return (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        update(value)
    }

    var value: String {
        lock.withLock { (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

// MARK: - SFSpeechRecognizer

final class LegacyVoiceSession: VoiceSession, @unchecked Sendable {
    private let microphone: MicrophoneTap
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private let transcript: Transcript
    private let lock = NSLock()
    private var done: CheckedContinuation<Void, Never>?
    private var isDone = false

    private init(microphone: MicrophoneTap, update: @escaping @Sendable (String) -> Void) {
        self.microphone = microphone
        transcript = Transcript(update: update)
    }

    static func start(locale: Locale, microphone: MicrophoneTap = MicrophoneTap(),
                      update: @escaping @Sendable (String) -> Void) throws -> LegacyVoiceSession {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            throw RecognitionError.unsupported(String(localized: "Распознавание этого языка на устройстве недоступно"))
        }
        let session = LegacyVoiceSession(microphone: microphone, update: update)
        try session.begin(recognizer)
        return session
    }

    private func begin(_ recognizer: SFSpeechRecognizer) throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw RecognitionError.denied }
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result { self.transcript.add(result.bestTranscription.formattedString, isFinal: false) }
            if error != nil || result?.isFinal == true { self.complete() }
        }
        nonisolated(unsafe) let request = request
        try microphone.start { buffer in request.append(buffer) }
    }

    private func complete() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            isDone = true
            defer { done = nil }
            return done
        }
        continuation?.resume()
    }

    func finish() async -> String? {
        microphone.stop()
        request.endAudio()
        // Распознаватель иногда молчит после конца звука — не ждём его вечно.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.complete()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finished = lock.withLock {
                if isDone { return true }
                done = continuation
                return false
            }
            if finished { continuation.resume() }
        }
        return transcript.value
    }

    func cancel() {
        microphone.stop()
        task?.cancel()
        complete()
    }
}
