import Foundation

// MARK: - Быстрое чтение по слову (ADR-079): сколько держать кадр

/// Время кадра: такт темпа (60 / слов в минуту) с поправками — на конце предложения
/// и абзаца, на запятой, на длинном слове и числе дольше, тире короче. Чистая
/// функция — проверяется тестами без часов.
public enum RapidTiming {
    public static let wordsPerMinuteRange = 100...1000
    /// Темп, пока своего нет: неторопливое чтение про себя.
    public static let defaultWordsPerMinute = 250
    /// Шаг «быстрее/медленнее» — кнопками, +/− и стрелками.
    public static let step = 25
    /// Слово от стольких букв держится дольше.
    public static let longWordLetters = 9

    /// Прибавки к такту, в тактах. Пауза берётся по самому сильному признаку.
    static let paragraphPause = 1.8
    static let sentencePause = 1.2
    static let clausePause = 0.6
    static let numberExtra = 0.6
    static let chunkExtra = 0.2
    /// За каждую букву сверх `longWordLetters − 1` и не больше `longExtraLimit`.
    static let longExtraPerLetter = 0.06
    static let longExtraLimit = 0.5
    static let dashFactor = 0.8
    /// Плашка пропущенного: значок разглядеть, а не прочитать.
    public static let skippedSeconds = 0.7
    /// Заголовок: такты на слово и пределы, секунды.
    static let headingBeatsPerWord = 0.6
    static let headingBaseBeats = 2.5
    static let headingSeconds: ClosedRange<Double> = 1...4

    public static func clamp(_ wordsPerMinute: Int) -> Int {
        min(max(wordsPerMinute, wordsPerMinuteRange.lowerBound), wordsPerMinuteRange.upperBound)
    }

    /// Такт — время обычного слова, секунды.
    public static func beat(_ wordsPerMinute: Int) -> Double {
        60 / Double(clamp(wordsPerMinute))
    }

    /// Сколько держать кадр, секунды.
    public static func seconds(for frame: RapidFrame, wordsPerMinute: Int) -> Double {
        let beat = beat(wordsPerMinute)
        switch frame.kind {
        case .skipped:
            return max(beat * 2, skippedSeconds)
        case .heading:
            let words = Double(frame.text.split(whereSeparator: \.isWhitespace).count)
            let seconds = beat * (headingBaseBeats + headingBeatsPerWord * words)
            return min(max(seconds, headingSeconds.lowerBound), headingSeconds.upperBound)
        case .word:
            if frame.pauses.contains(.dash) {
                return beat * (frame.pauses.contains(.paragraph) ? 1 + paragraphPause : dashFactor)
            }
            var factor = 1.0
            if frame.letters >= longWordLetters {
                factor += min(Double(frame.letters - longWordLetters + 1) * longExtraPerLetter, longExtraLimit)
            }
            if frame.pauses.contains(.number) { factor += numberExtra }
            if frame.pauses.contains(.chunk) { factor += chunkExtra }
            if frame.pauses.contains(.paragraph) {
                factor += paragraphPause
            } else if frame.pauses.contains(.sentence) {
                factor += sentencePause
            } else if frame.pauses.contains(.clause) {
                factor += clausePause
            }
            return beat * factor
        }
    }

    /// Разгон после старта, паузы и прыжка: первые кадры чуть дольше, чтобы глаз
    /// успел встать на опорную букву. `step` — номер кадра от продолжения.
    public static func warmup(_ step: Int) -> Double {
        switch step {
        case 0: 1.6
        case 1: 1.3
        case 2: 1.1
        default: 1
        }
    }

    /// Темп из статистики (знаки в секунду, ADR-019) в слова в минуту — по длине
    /// слова этой книги вместе с пробелом. Округляется до шага 10. nil — данных нет.
    public static func wordsPerMinute(charactersPerSecond: Double?, charactersPerWord: Double?) -> Int? {
        guard let pace = charactersPerSecond, pace > 0, pace.isFinite,
              let perWord = charactersPerWord, perWord > 0, perWord.isFinite else { return nil }
        let words = pace * 60 / perWord
        return clamp(Int((words / 10).rounded()) * 10)
    }
}
