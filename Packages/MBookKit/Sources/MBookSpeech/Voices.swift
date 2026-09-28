import AVFoundation
import Foundation

/// Голоса для чтения вслух: какие есть для языка книги, какой выбран, и
/// «Мой голос» — личный голос читателя (Personal Voice, iOS 17 / macOS 14).
/// Выбор хранится на язык: голос для английских книг не мешает русским.
public enum SpeechVoices {
    public enum Quality: Int, Comparable, Sendable {
        case standard, enhanced, premium

        public static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Option: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
        /// Язык голоса целиком: «ru-RU», «en-GB».
        public let language: String
        public let quality: Quality
        public let isPersonal: Bool
        /// Голоса-шутки («Пузыри», «Орган»): книги ими не читают.
        public let isNovelty: Bool

        public init(id: String, name: String, language: String, quality: Quality, isPersonal: Bool = false, isNovelty: Bool = false) {
            self.id = id
            self.name = name
            self.language = language
            self.quality = quality
            self.isPersonal = isPersonal
            self.isNovelty = isNovelty
        }
    }

    /// Доступ к личному голосу. Спрашивает система, один раз; дальше — только в Настройках.
    public enum PersonalVoiceAccess: Sendable, Equatable {
        case notDetermined, denied, unsupported, authorized
    }

    // MARK: - Язык

    /// Ключ языка — две буквы: «ru-RU», «ru_RU» и «ru» — один язык. Без языка книги —
    /// язык системы.
    public static func languageKey(_ language: String?) -> String {
        let code = language?.isEmpty == false ? language! : Locale.current.language.languageCode?.identifier ?? "ru"
        return String(code.replacingOccurrences(of: "_", with: "-").prefix(2)).lowercased()
    }

    static func speaks(_ option: Option, key: String) -> Bool {
        languageKey(option.language) == key
    }

    // MARK: - Выбор читателя

    private static func defaultsKey(_ key: String) -> String { "readAloud.voice.\(key)" }

    /// Голос, выбранный для языка; nil — «Автоматически».
    public static func preferredIdentifier(for language: String?) -> String? {
        UserDefaults.standard.string(forKey: defaultsKey(languageKey(language)))
    }

    public static func setPreferred(_ identifier: String?, for language: String?) {
        let key = defaultsKey(languageKey(language))
        if let identifier { UserDefaults.standard.set(identifier, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Каким голосом читать: выбранный, если он ещё есть и говорит на языке книги
    /// (личный голос — только на своём языке), иначе лучший из обычных. Голоса-шутки
    /// и личный голос сами не выбираются никогда.
    public static func pick(preferred: String?, from available: [Option], language: String?) -> Option? {
        let key = languageKey(language)
        let candidates = available.filter { speaks($0, key: key) }
        if let preferred, let chosen = candidates.first(where: { $0.id == preferred }) { return chosen }
        return automatic(from: candidates)
    }

    /// Лучший обычный голос языка: премиум, потом улучшенный. При равенстве — голос
    /// региона системы («ru-RU» для русского), потом по имени — чтобы выбор не прыгал.
    static func automatic(from candidates: [Option]) -> Option? {
        let region = Locale.current.region?.identifier.uppercased()
        return candidates
            .filter { !$0.isPersonal && !$0.isNovelty }
            .max { a, b in
                if a.quality != b.quality { return a.quality < b.quality }
                let aRegion = a.language.uppercased().hasSuffix(region ?? "-"), bRegion = b.language.uppercased().hasSuffix(region ?? "-")
                if aRegion != bRegion { return !aRegion }
                return a.name > b.name
            }
    }

    // MARK: - Система

    /// Установленные голоса всех языков; личные — только если доступ разрешён
    /// (иначе система их и не показывает).
    public static func installed() -> [Option] {
        AVSpeechSynthesisVoice.speechVoices().map(option)
    }

    public static func options(for language: String?) -> [Option] {
        let key = languageKey(language)
        return installed().filter { speaks($0, key: key) }
    }

    static func option(_ voice: AVSpeechSynthesisVoice) -> Option {
        let quality: Quality = switch voice.quality {
        case .premium: .premium
        case .enhanced: .enhanced
        default: .standard
        }
        return Option(
            id: voice.identifier, name: voice.name, language: voice.language, quality: quality,
            isPersonal: voice.voiceTraits.contains(.isPersonalVoice),
            isNovelty: voice.voiceTraits.contains(.isNoveltyVoice)
        )
    }

    public static var personalVoiceAccess: PersonalVoiceAccess {
        access(AVSpeechSynthesizer.personalVoiceAuthorizationStatus)
    }

    /// Спросить доступ к личному голосу. Системный вопрос появляется один раз и
    /// только если в Настройках разрешено приложениям просить голос; иначе сразу «нет».
    public static func requestPersonalVoiceAccess() async -> PersonalVoiceAccess {
        await withCheckedContinuation { continuation in
            AVSpeechSynthesizer.requestPersonalVoiceAuthorization { status in
                continuation.resume(returning: access(status))
            }
        }
    }

    private static func access(_ status: AVSpeechSynthesizer.PersonalVoiceAuthorizationStatus) -> PersonalVoiceAccess {
        switch status {
        case .authorized: .authorized
        case .denied: .denied
        case .unsupported: .unsupported
        default: .notDetermined
        }
    }

    /// Фраза, которой голос представляется в списке, — на языке голоса, а не
    /// интерфейса: поэтому и не через каталог строк.
    public static func sample(for language: String) -> String {
        switch languageKey(language) {
        case "ru": "Так звучит этот голос."
        case "uk": "Так звучить цей голос."
        case "de": "So klingt diese Stimme."
        case "fr": "Voici comment sonne cette voix."
        case "es": "Así suena esta voz."
        case "it": "Ecco come suona questa voce."
        default: "This is how this voice sounds."
        }
    }
}

/// Прослушать голос в списке: одна короткая фраза, новая обрывает прежнюю.
@MainActor
public final class VoicePreview {
    private let synthesizer = AVSpeechSynthesizer()

    public init() {}

    public func play(_ option: SpeechVoices.Option) {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        guard let voice = AVSpeechSynthesisVoice(identifier: option.id) else { return }
        let utterance = AVSpeechUtterance(string: SpeechVoices.sample(for: option.language))
        utterance.voice = voice
        synthesizer.speak(utterance)
    }

    public func stop() {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }
}
