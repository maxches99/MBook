import AVFoundation
import Foundation

/// Как произнести фразу: голос, высота, темп. nil-поля — как у обычного чтения.
public struct SpeechStyle: Sendable, Equatable {
    public var voiceID: String?
    public var pitch: Float
    /// Множитель к скорости чтения.
    public var rate: Float

    public init(voiceID: String? = nil, pitch: Float = 1, rate: Float = 1) {
        self.voiceID = voiceID
        self.pitch = pitch
        self.rate = rate
    }

    public static let narrator = SpeechStyle()

    /// Фраза для синтезатора — та же, что у живого чтения: для экспорта в M4B.
    public func utterance(_ text: String, fallback: AVSpeechSynthesisVoice?, speed: Double = 1) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voiceID.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? fallback
        utterance.pitchMultiplier = min(max(pitch, 0.5), 2)
        utterance.rate = Speaker.utteranceRate(speed * Double(rate))
        utterance.postUtteranceDelay = 0.05
        return utterance
    }
}

/// Кусок для чтения по ролям: предложение (или его часть) и чья это реплика.
public struct RolePiece: Sendable, Equatable {
    public let sentence: SpokenSentence
    /// Номер реплики в `DialogueScript.lines`; nil — слова автора, читает рассказчик.
    public let line: Int?

    public init(sentence: SpokenSentence, line: Int?) {
        self.sentence = sentence
        self.line = line
    }
}

public enum RolePlanner {
    /// Предложения, разрезанные по границам речи: «— Пойдём, — сказал он, — пора» —
    /// три куска, «Пойдём» и «пора» голосом персонажа, «сказал он» — рассказчика.
    /// Подсветка и листание идут по кускам — как по предложениям.
    public static func pieces(_ sentences: [SpokenSentence], in text: String, script: DialogueScript) -> [RolePiece] {
        let string = text as NSString
        var result: [RolePiece] = []
        for sentence in sentences {
            let start = sentence.range.location
            let end = start + sentence.range.length
            guard let first = script.lineIndex(containing: start) ?? script.lineIndex(containing: max(end - 1, start)) else {
                // Предложение целиком вне реплик — как есть.
                result.append(RolePiece(sentence: sentence, line: nil))
                continue
            }
            // Границы речи внутри предложения; предложение может зацепить и соседний абзац.
            var cuts: [(range: NSRange, line: Int?)] = []
            var cursor = start
            for lineIndex in max(first - 1, 0)..<min(first + 2, script.lines.count) {
                for speech in script.lines[lineIndex].speech {
                    let overlap = NSIntersectionRange(speech, NSRange(location: start, length: end - start))
                    guard overlap.length > 0, overlap.location >= cursor else { continue }
                    if overlap.location > cursor { cuts.append((NSRange(location: cursor, length: overlap.location - cursor), nil)) }
                    cuts.append((overlap, lineIndex))
                    cursor = overlap.location + overlap.length
                }
            }
            if end > cursor { cuts.append((NSRange(location: cursor, length: end - cursor), nil)) }
            for cut in cuts {
                let spoken = speakable(string.substring(with: cut.range))
                guard DialogueMarkup.hasLetters(spoken) else { continue }
                result.append(RolePiece(sentence: SpokenSentence(range: cut.range, text: spoken), line: cut.line))
            }
        }
        return result
    }

    /// Без тире и кавычек по краям: «— Пойдём,» → «Пойдём,».
    static func speakable(_ raw: String) -> String {
        SentenceSplitter.speakable(raw)
            .trimmingCharacters(in: CharacterSet(charactersIn: "—–―‒-«»“”„\"‘’ \u{00A0}"))
    }

    /// Предложения текста главы для экспорта — та же разбивка, что у чтения вслух.
    public static func sentences(in text: String) -> [SpokenSentence] {
        let string = text as NSString
        return SentenceSplitter.ranges(in: text).compactMap { range in
            let spoken = SentenceSplitter.speakable(string.substring(with: range))
            return spoken.isEmpty ? nil : SpokenSentence(range: range, text: spoken)
        }
    }
}

/// Голоса языка книги с полом — для раздачи ролей. Голоса-шутки — нет.
public enum RoleVoices {
    public static func available(for language: String?) -> [RoleVoice] {
        let key = SpeechVoices.languageKey(language)
        return AVSpeechSynthesisVoice.speechVoices().compactMap { voice -> RoleVoice? in
            guard SpeechVoices.languageKey(voice.language) == key, !voice.voiceTraits.contains(.isNoveltyVoice) else { return nil }
            let option = SpeechVoices.option(voice)
            let gender: VoiceGender? = switch voice.gender {
            case .male: .male
            case .female: .female
            default: nil
            }
            return RoleVoice(id: voice.identifier, name: voice.name, language: voice.language, gender: gender,
                             quality: option.quality, isPersonal: option.isPersonal)
        }
    }

    /// Голос рассказчика по умолчанию — тот же, что у обычного чтения вслух.
    public static func defaultNarrator(for language: String?) -> String? {
        Speaker.voice(for: language)?.identifier
    }
}
