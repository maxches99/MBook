import Foundation

// MARK: - Быстрое чтение по слову (ADR-079): кадры

/// Что пропускается коротким значком вместо текста.
public enum RapidSkip: String, Sendable, Hashable, CaseIterable {
    case footnote, image, table, formula
}

/// Почему кадр держится дольше обычного. Пауза кадра — по самому сильному признаку.
public struct RapidPause: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Запятая, точка с запятой, двоеточие после слова.
    public static let clause = RapidPause(rawValue: 1 << 0)
    /// Конец предложения: точка, «?», «!», многоточие.
    public static let sentence = RapidPause(rawValue: 1 << 1)
    /// Последнее слово абзаца.
    public static let paragraph = RapidPause(rawValue: 1 << 2)
    /// Длинное слово (от `RapidTiming.longWordLetters` букв).
    public static let long = RapidPause(rawValue: 1 << 3)
    /// В слове цифры: числа читаются медленнее слов.
    public static let number = RapidPause(rawValue: 1 << 4)
    /// Кусок длинного слова, не последний: глазу нужно склеить его со следующим.
    public static let chunk = RapidPause(rawValue: 1 << 5)
    /// Тире отдельным кадром.
    public static let dash = RapidPause(rawValue: 1 << 6)
}

/// Кадр: что показать в центре экрана и где это в книге.
public struct RapidFrame: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Слово (с прилипшей пунктуацией), кусок длинного слова или тире.
        case word
        /// Заголовок целиком — отдельным кадром.
        case heading
        /// Сноска, картинка, таблица, формула — значок-плашка вместо текста.
        case skipped(RapidSkip)
    }

    public var kind: Kind
    /// Текст кадра — без мягких переносов; у куска слова в конце дефис.
    public var text: String
    /// Опорная буква — номер символа (`Character`) в `text`. У заголовка и плашки — nil.
    public var focus: Int?
    public var pauses: RapidPause
    /// Букв и цифр в кадре — от них зависит время длинного слова.
    public var letters: Int
    /// Где кадр в тексте главы, в единицах читателя (как `ReadingLocator.characterOffset`).
    public var plainOffset: Int
    public var plainLength: Int
    /// Номер абзаца плана — для контекста по удержанию.
    public var paragraph: Int
    /// Диапазон кадра в тексте абзаца (`RapidPlan.paragraphs`), UTF-16.
    public var rangeInParagraph: NSRange
    /// С кадра начинается фраза — предложение или абзац: на них прыгает свайп.
    public var startsPhrase: Bool

    public init(
        kind: Kind, text: String, focus: Int?, pauses: RapidPause = [], letters: Int = 0,
        plainOffset: Int, plainLength: Int, paragraph: Int = 0,
        rangeInParagraph: NSRange = NSRange(location: 0, length: 0), startsPhrase: Bool = false
    ) {
        self.kind = kind
        self.text = text
        self.focus = focus
        self.pauses = pauses
        self.letters = letters
        self.plainOffset = plainOffset
        self.plainLength = plainLength
        self.paragraph = paragraph
        self.rangeInParagraph = rangeInParagraph
        self.startsPhrase = startsPhrase
    }

    /// Текст до опорной буквы, сама буква и после — так кадр рисуется: буква на
    /// одной и той же вертикали, слово вокруг неё.
    public var parts: (before: String, focus: String, after: String) {
        guard let focus, focus >= 0, focus < text.count else { return ("", "", text) }
        let start = text.index(text.startIndex, offsetBy: focus)
        let end = text.index(after: start)
        return (String(text[..<start]), String(text[start..<end]), String(text[end...]))
    }
}

/// Абзац главы, подготовленный к нарезке: чистый текст и как он ложится на смещения
/// читателя. Строит его `RapidSource` из сверстанной главы; тесты — руками.
public struct RapidParagraph: Sendable, Hashable {
    public enum Role: Sendable, Hashable {
        case text
        case heading
        /// Абзац целиком пропускается: картинка, таблица, выключная формула.
        case skipped(RapidSkip)
    }

    /// Вырезанный из строки кусок (ссылка на сноску, формула в строке): стоит перед
    /// символом `at` чистого текста и занимает `plainLength` знаков читателя.
    public struct Cut: Sendable, Hashable {
        public var at: Int
        public var kind: RapidSkip
        public var plainLength: Int

        public init(at: Int, kind: RapidSkip, plainLength: Int) {
            self.at = at
            self.kind = kind
            self.plainLength = plainLength
        }
    }

    public var role: Role
    /// Текст без мягких переносов и вырезанных кусков, UTF-16 как в книге.
    public var text: String
    /// Где стояли мягкие переносы: позиции чистого текста, перед которыми был перенос.
    public var softBreaks: [Int]
    /// Смещение читателя первого символа абзаца.
    public var start: Int
    /// Длина абзаца в знаках читателя — у пропущенного абзаца текста нет, а место есть.
    public var plainLength: Int
    public var cuts: [Cut]

    public init(role: Role, text: String, softBreaks: [Int] = [], start: Int, plainLength: Int? = nil, cuts: [Cut] = []) {
        self.role = role
        self.text = text
        self.softBreaks = softBreaks
        self.start = start
        self.cuts = cuts.sorted { $0.at < $1.at }
        self.plainLength = plainLength ?? ((text as NSString).length + cuts.reduce(0) { $0 + $1.plainLength })
    }

    /// Абзац из текста, в котором мягкие переносы стоят как есть (U+00AD).
    public static func hyphenated(_ raw: String, role: Role = .text, start: Int) -> RapidParagraph {
        var units: [UInt16] = []
        var breaks: [Int] = []
        for unit in raw.utf16 {
            if unit == 0x00AD { breaks.append(units.count) } else { units.append(unit) }
        }
        return RapidParagraph(role: role, text: String(decoding: units, as: UTF16.self), softBreaks: breaks, start: start)
    }

    /// Смещение читателя символа `index` чистого текста. Вырезанный перед ним кусок
    /// считается до него: слово сразу за сноской начинается после неё.
    func plainOffset(at index: Int) -> Int {
        start + index + cuts.reduce(0) { $0 + ($1.at <= index ? $1.plainLength : 0) }
    }

    /// Смещение читателя за последним символом кадра, который кончается на `index`:
    /// сноска сразу за словом слову не принадлежит.
    func plainEnd(at index: Int) -> Int {
        start + index + cuts.reduce(0) { $0 + ($1.at < index ? $1.plainLength : 0) }
    }
}

/// Кадры одной главы и то, что нужно для навигации и контекста.
public struct RapidPlan: Sendable {
    public let spineIndex: Int
    public let frames: [RapidFrame]
    /// Тексты абзацев — показать абзац с текущим словом по удержанию.
    public let paragraphs: [String]
    /// Знаков читателя на слово вместе с пробелом — перевод темпа из статистики
    /// (знаки в секунду) в слова в минуту. nil — слов в главе нет.
    public let charactersPerWord: Double?

    public init(spineIndex: Int, frames: [RapidFrame], paragraphs: [String], charactersPerWord: Double?) {
        self.spineIndex = spineIndex
        self.frames = frames
        self.paragraphs = paragraphs
        self.charactersPerWord = charactersPerWord
    }

    public var isEmpty: Bool { frames.isEmpty }

    /// Кадр, с которого читать от места `offset`: тот, что его содержит, или первый
    /// после. Место за концом главы — последний кадр.
    public func frameIndex(atPlainOffset offset: Int) -> Int {
        guard !frames.isEmpty else { return 0 }
        var low = 0
        var high = frames.count
        while low < high {
            let middle = (low + high) / 2
            let frame = frames[middle]
            if frame.plainOffset + max(frame.plainLength, 1) <= offset { low = middle + 1 } else { high = middle }
        }
        return min(low, frames.count - 1)
    }

    /// Начало фразы, в которой стоит кадр.
    public func phraseStart(containing index: Int) -> Int {
        guard !frames.isEmpty else { return 0 }
        var cursor = min(max(index, 0), frames.count - 1)
        while cursor > 0, !frames[cursor].startsPhrase { cursor -= 1 }
        return cursor
    }

    /// Куда прыгнуть свайпом назад: к началу текущей фразы, а если она только что
    /// началась (кадр первый или второй) — к началу предыдущей. nil — раньше в главе
    /// фраз нет.
    public func previousPhrase(from index: Int) -> Int? {
        guard !frames.isEmpty else { return nil }
        let start = phraseStart(containing: index)
        if index - start >= 2 { return start }
        guard start > 0 else { return nil }
        return phraseStart(containing: start - 1)
    }

    /// Начало следующей фразы; nil — дальше в главе фраз нет.
    public func nextPhrase(from index: Int) -> Int? {
        guard index + 1 < frames.count else { return nil }
        return frames[(index + 1)...].firstIndex { $0.startsPhrase }
    }

    /// Абзац кадра и место кадра в нём — для контекста.
    public func context(of index: Int) -> (text: String, range: NSRange)? {
        guard frames.indices.contains(index) else { return nil }
        let frame = frames[index]
        guard paragraphs.indices.contains(frame.paragraph), !paragraphs[frame.paragraph].isEmpty else { return nil }
        return (paragraphs[frame.paragraph], frame.rangeInParagraph)
    }

    /// Доля главы, пройденная к кадру, — для полоски.
    public func progress(at index: Int) -> Double {
        guard frames.count > 1 else { return frames.isEmpty ? 0 : 1 }
        return Double(min(max(index, 0), frames.count - 1)) / Double(frames.count - 1)
    }
}
