@preconcurrency import AVFoundation
import Foundation
import MBookAudio
#if canImport(UIKit)
import UIKit
#endif

/// Диктовка заметки к отметке момента (ADR-117): микрофон (на iPhone — и микрофон
/// AirPods), распознавание на устройстве теми же сеансами, что у ответа голосом
/// (ADR-110), конец по тишине (`DictationEndpointer`) и, если разрешено, запись в файл.
@MainActor
final class VoiceMomentRecorder {
    struct Output {
        var text: String
        var seconds: Double
        var recording: URL?
    }

    private(set) var text = ""
    /// Уровень для индикатора, 0…1.
    private(set) var level = 0.0
    /// Решение конца по тишине или пределу; nil — ещё слушаем.
    private(set) var endReason: DictationEndpointer.Reason?
    private(set) var stopRequested = false
    var isFinished: Bool { endReason != nil || stopRequested }
    var onUpdate: (() -> Void)?

    private var endpointer = DictationEndpointer()
    private var startedAt = Date()
    private var session: (any VoiceSession)?
    private var writer: RecordingWriter?

    var elapsed: Double { Date().timeIntervalSince(startedAt) }

    /// Начать слушать. `recordTo` — куда писать звук (nil — не писать).
    func start(engine: SpeechEngine, locale: Locale, recordTo: URL?) async throws {
        let writer = recordTo.map(RecordingWriter.init)
        self.writer = writer
        let level: @Sendable (Double) -> Void = { [weak self] decibels in
            Task { @MainActor in self?.heard(decibels) }
        }
        let microphone = MicrophoneTap(activate: { try VoiceMomentRecorder.activateAudio() }, monitor: { buffer in
            writer?.write(buffer)
            guard let channel = buffer.floatChannelData?[0] else { return }
            level(DictationLevel.decibels(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))))
        })
        let update: @Sendable (String) -> Void = { [weak self] value in
            Task { @MainActor in self?.recognized(value) }
        }
        if #available(iOS 26.0, macOS 26.0, *), engine != .legacy {
            session = try await AnalyzerVoiceSession.start(engine: engine, locale: locale, microphone: microphone, update: update)
        } else {
            session = try LegacyVoiceSession.start(locale: locale, microphone: microphone, update: update)
        }
        startedAt = Date()
    }

    /// Проверка по часам: буферы микрофона могут встать (наушники отключились).
    func check() {
        guard endReason == nil, session != nil else { return }
        if case .finish(let reason) = endpointer.decide(at: elapsed) { endReason = reason }
    }

    /// Второе нажатие: кончить сейчас.
    func requestStop() { stopRequested = true }

    /// Остановить микрофон и получить итог.
    func finish() async -> Output {
        let seconds = elapsed
        let session = self.session
        self.session = nil
        if let final = await session?.finish(), !final.isEmpty { text = final }
        var recording = writer?.close()
        writer = nil
        // Так ничего и не сказали — запись тишины не нужна.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !endpointer.heardSpeech, let url = recording {
            try? FileManager.default.removeItem(at: url)
            recording = nil
        }
        return Output(text: text.trimmingCharacters(in: .whitespacesAndNewlines), seconds: seconds, recording: recording)
    }

    /// Отмена: ничего не сохраняем, запись стираем.
    func cancel() {
        session?.cancel()
        session = nil
        if let url = writer?.close() { try? FileManager.default.removeItem(at: url) }
        writer = nil
    }

    private func heard(_ decibels: Double) {
        guard session != nil else { return }
        level = DictationLevel.meter(decibels)
        if endReason == nil, case .finish(let reason) = endpointer.feed(level: decibels, at: elapsed) { endReason = reason }
        onUpdate?()
    }

    private func recognized(_ value: String) {
        guard session != nil, value != text else { return }
        text = value
        endpointer.noteText(at: elapsed)
        onUpdate?()
    }

    // MARK: - Звук и разрешения

    /// На iPhone — запись и игра вместе, микрофон гарнитуры (HFP) — у AirPods в ухе, а
    /// не у телефона в кармане. Без отключения сессии после: звук вернёт книга.
    nonisolated static func activateAudio() throws {
        #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try audio.setActive(true)
        #endif
    }

    enum MicrophoneAccess: Equatable {
        case granted
        case denied
        /// Ещё не спрашивали, а спросить нельзя: приложение не на экране (экран блокировки, часы, Siri).
        case needsApp
    }

    /// Доступ к микрофону. Спрашиваем, только когда приложение на экране: из фона
    /// системный вопрос не покажется.
    static func microphoneAccess(asking: Bool = true) async -> MicrophoneAccess {
        #if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return .granted
        case .denied: return .denied
        default:
            guard asking, UIApplication.shared.applicationState == .active else { return .needsApp }
            return await VoiceAnswerRecorder.microphoneAllowed() ? .granted : .denied
        }
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined:
            guard asking else { return .needsApp }
            return await VoiceAnswerRecorder.microphoneAllowed() ? .granted : .denied
        default: return .denied
        }
        #endif
    }

    /// Чем распознавать без сети: язык поддерживается и модель уже на устройстве (или
    /// старый движок умеет этот язык на устройстве). Ничего не скачиваем.
    static func recognizer(language: String?) async -> SpeechRecognizer? {
        guard case .available(let engine, let identifier) = await SpeechRecognizer.support(language: language) else { return nil }
        let locale = Locale(identifier: identifier)
        let preferred = SpeechRecognizer(engine: engine, locale: locale)
        if await preferred.isReady() { return preferred }
        let legacy = SpeechRecognizer(engine: .legacy, locale: locale)
        if engine != .legacy, await legacy.isReady() { return legacy }
        return nil
    }
}

/// Запись звука микрофона в AAC (.m4a). Файл открывается по первому буферу — формат
/// микрофона известен только тогда. Пишется на звуковом потоке.
final class RecordingWriter: @unchecked Sendable {
    let url: URL
    private var file: AVAudioFile?
    private var failed = false
    private let lock = NSLock()

    init(url: URL) {
        self.url = url
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !failed else { return }
            if file == nil {
                let format = buffer.format
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                    AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
                ]
                do {
                    file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: format.commonFormat,
                                           interleaved: format.isInterleaved)
                } catch {
                    failed = true
                    return
                }
            }
            do { try file?.write(from: buffer) } catch { failed = true }
        }
    }

    /// Закрыть файл. nil — ничего не записалось.
    func close() -> URL? {
        lock.withLock {
            let written = file != nil && !failed
            file = nil
            if !written { try? FileManager.default.removeItem(at: url) }
            return written ? url : nil
        }
    }
}
