import AVFoundation
import Foundation

/// Синтез речи по предложениям. Знает только текст и диапазоны: какую страницу
/// показать и где взять следующую главу, решает тот, кто им управляет.
@MainActor
public final class Speaker: NSObject {
    public enum State: Sendable, Equatable { case idle, speaking, paused }

    public private(set) var state: State = .idle
    /// Предложение, которое звучит сейчас.
    public private(set) var current: SpokenSentence?

    /// Началось предложение — подсветить и, если надо, перелистнуть.
    public var onSentence: ((SpokenSentence) -> Void)?
    /// Предложения кончились — пора дать следующую главу.
    public var onFinished: (() -> Void)?
    public var onStateChange: ((State) -> Void)?

    /// Скорость относительно обычной: 0,75–2.
    public var rate: Double = 1 {
        didSet { rate = min(max(rate, 0.5), 2.5) }
    }

    /// Громкость новых фраз, 0…1: «Где я уснул» убавляет голос перед паузой (ADR-096).
    public var volume: Float = 1 {
        didSet { volume = min(max(volume, 0), 1) }
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var queue: [SpokenSentence] = []
    private var index = 0
    private var voice: AVSpeechSynthesisVoice?
    /// Чтение по ролям (ADR-104): голос, высота и темп фразы по её номеру. Спрашивается
    /// перед отдачей фразы синтезатору — правка голоса персонажа слышна со следующей фразы.
    private var style: ((Int) -> SpeechStyle?)?
    private var styleVoices: [String: AVSpeechSynthesisVoice] = [:]
    /// Сколько предложений отдаём синтезатору вперёд: всю главу сразу — лишняя
    /// память и долгий `stop`, по одному — паузы между предложениями.
    private let lookahead = 3
    private var enqueued: [ObjectIdentifier: Int] = [:]
    private var nextToEnqueue = 0
    /// Увеличивается при каждом перезапуске: колбэки старых фраз игнорируются.
    private var generation = 0

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Голос по языку книги: выбранный читателем для этого языка (и «Мой голос»),
    /// иначе лучший из установленных (расширенный, если скачан).
    nonisolated public static func voice(for language: String?) -> AVSpeechSynthesisVoice? {
        let code = (language?.isEmpty == false ? language! : Locale.current.language.languageCode?.identifier ?? "ru")
            .replacingOccurrences(of: "_", with: "-")
        let chosen = SpeechVoices.pick(
            preferred: SpeechVoices.preferredIdentifier(for: language),
            from: SpeechVoices.installed(), language: language
        )
        return chosen.flatMap { AVSpeechSynthesisVoice(identifier: $0.id) } ?? AVSpeechSynthesisVoice(language: code)
    }

    public func speak(_ sentences: [SpokenSentence], language: String?, style: ((Int) -> SpeechStyle?)? = nil) {
        self.style = style
        stopSynthesizer()
        generation += 1
        queue = sentences
        index = 0
        nextToEnqueue = 0
        voice = Self.voice(for: language)
        guard !sentences.isEmpty else {
            setState(.idle)
            onFinished?()
            return
        }
        setState(.speaking)
        fill()
    }

    public func pause() {
        guard state == .speaking else { return }
        synthesizer.pauseSpeaking(at: .word)
        setState(.paused)
    }

    public func resume() {
        guard state == .paused else { return }
        if !synthesizer.continueSpeaking() { restart(at: index) }
        setState(.speaking)
    }

    public func stop() {
        generation += 1
        stopSynthesizer()
        queue = []
        current = nil
        setState(.idle)
    }

    /// Предложение вперёд или назад. `false` — дальше в эту сторону в главе ничего нет.
    @discardableResult
    public func skip(by offset: Int) -> Bool {
        let target = index + offset
        guard queue.indices.contains(target) else { return false }
        restart(at: target)
        return true
    }

    /// Выбрали другой голос: текущее предложение переговаривается уже им.
    public func reloadVoice(language: String?) {
        voice = Self.voice(for: language)
        applyRate()
    }

    /// Скорость меняется со следующего предложения — текущее переговаривается.
    public func applyRate() {
        guard state != .idle else { return }
        restart(at: index)
        if state == .paused { synthesizer.pauseSpeaking(at: .immediate) }
    }

    // MARK: - Очередь

    private func restart(at target: Int) {
        generation += 1
        stopSynthesizer()
        index = target
        nextToEnqueue = target
        if state == .idle { setState(.speaking) }
        fill()
    }

    private func fill() {
        while nextToEnqueue < queue.count, nextToEnqueue < index + lookahead {
            let utterance = AVSpeechUtterance(string: queue[nextToEnqueue].text)
            utterance.voice = voice
            utterance.rate = Self.utteranceRate(rate)
            if let style = style?(nextToEnqueue) {
                if let id = style.voiceID, let styled = styleVoice(id) { utterance.voice = styled }
                utterance.pitchMultiplier = min(max(style.pitch, 0.5), 2)
                utterance.rate = Self.utteranceRate(rate * Double(style.rate))
            }
            utterance.postUtteranceDelay = 0.05
            utterance.volume = volume
            enqueued[ObjectIdentifier(utterance)] = generation << 32 | nextToEnqueue
            synthesizer.speak(utterance)
            nextToEnqueue += 1
        }
    }

    private func styleVoice(_ id: String) -> AVSpeechSynthesisVoice? {
        if let cached = styleVoices[id] { return cached }
        let voice = AVSpeechSynthesisVoice(identifier: id)
        styleVoices[id] = voice
        return voice
    }

    /// Шкала синтезатора нелинейна: обычная скорость — 0,5 из 0…1.
    nonisolated static func utteranceRate(_ multiplier: Double) -> Float {
        let base = Double(AVSpeechUtteranceDefaultSpeechRate)
        let value = multiplier <= 1
            ? base * multiplier
            : base + (Double(AVSpeechUtteranceMaximumSpeechRate) - base) * (multiplier - 1) / 1.5
        return Float(min(max(value, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
    }

    private func stopSynthesizer() {
        enqueued.removeAll()
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    private func setState(_ new: State) {
        guard state != new else { return }
        state = new
        onStateChange?(new)
    }

    private func started(_ key: Int) {
        guard key >> 32 == generation else { return }
        index = key & 0xFFFF_FFFF
        let sentence = queue[index]
        current = sentence
        onSentence?(sentence)
    }

    private func finished(_ key: Int) {
        guard key >> 32 == generation else { return }
        let done = key & 0xFFFF_FFFF
        if done + 1 >= queue.count {
            current = nil
            setState(.idle)
            onFinished?()
        } else {
            index = done + 1
            fill()
        }
    }
}

extension Speaker: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            if let key = self.enqueued[id] { self.started(key) }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            if let key = self.enqueued.removeValue(forKey: id) { self.finished(key) }
        }
    }
}
