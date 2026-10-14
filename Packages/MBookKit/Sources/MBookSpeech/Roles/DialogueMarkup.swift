import Foundation

/// Реплика — абзац с прямой речью. По типографской традиции у одного абзаца один
/// говорящий: «— Пойдём, — сказал он, — пора» — одна реплика из двух кусков речи
/// и ремарки между ними. Всё, что не речь, читает рассказчик.
public struct DialogueLine: Sendable, Equatable {
    /// Номер абзаца в главе.
    public let paragraphIndex: Int
    public let paragraph: NSRange
    /// Куски прямой речи — в строке главы, по порядку.
    public let speech: [NSRange]
    /// Слова автора внутри и вокруг реплики: «сказал он», «Пьер обернулся».
    public let remarks: [NSRange]
    /// Абзац слов автора прямо перед репликой; nil — перед ней тоже реплика
    /// (или начало главы). По нему видно, где кончается обмен репликами.
    public let precedingNarration: NSRange?
    /// Отпечаток реплики и абзаца перед ней — без позиций: одинаковый в строке
    /// вёрстки и в тексте главы для экспорта, по нему лежат ответы модели.
    public let key: String

    public init(paragraphIndex: Int, paragraph: NSRange, speech: [NSRange], remarks: [NSRange],
                precedingNarration: NSRange?, key: String) {
        self.paragraphIndex = paragraphIndex
        self.paragraph = paragraph
        self.speech = speech
        self.remarks = remarks
        self.precedingNarration = precedingNarration
        self.key = key
    }
}

/// Разметка главы: абзацы и реплики. Чистая функция текста — тестируется без
/// синтезатора и без модели.
public struct DialogueScript: Sendable, Equatable {
    public let paragraphs: [NSRange]
    public let lines: [DialogueLine]

    public static let empty = DialogueScript(paragraphs: [], lines: [])

    public init(paragraphs: [NSRange], lines: [DialogueLine]) {
        self.paragraphs = paragraphs
        self.lines = lines
    }

    /// Реплика, в абзаце которой лежит позиция.
    public func lineIndex(containing location: Int) -> Int? {
        var low = 0
        var high = lines.count
        while low < high {
            let middle = (low + high) / 2
            let paragraph = lines[middle].paragraph
            if paragraph.location + paragraph.length <= location { low = middle + 1 } else { high = middle }
        }
        guard low < lines.count, NSLocationInRange(location, lines[low].paragraph) else { return nil }
        return low
    }

    /// Реплика за репликой без слов автора между ними — одна сцена разговора.
    public func continuesExchange(_ index: Int) -> Bool {
        guard index > 0, lines.indices.contains(index) else { return false }
        return lines[index].precedingNarration == nil
            && lines[index].paragraphIndex == lines[index - 1].paragraphIndex + 1
    }
}

public enum DialogueMarkup {
    /// Разметить главу.
    public static func script(for text: String) -> DialogueScript {
        let string = text as NSString
        let paragraphs = paragraphRanges(in: string)
        var lines: [DialogueLine] = []
        var previous: (range: NSRange, isSpeech: Bool)?
        for (index, paragraph) in paragraphs.enumerated() {
            let speech = speechRanges(inParagraph: paragraph, of: string)
            if speech.isEmpty {
                previous = (paragraph, false)
                continue
            }
            let remarks = complement(of: speech, in: paragraph, string: string)
            let narration = previous.flatMap { $0.isSpeech ? nil : $0.range }
            let context = previous.map { normalized(string.substring(with: $0.range)) } ?? ""
            let key = fingerprint(context + "\n" + normalized(string.substring(with: paragraph)))
            lines.append(DialogueLine(paragraphIndex: index, paragraph: paragraph, speech: speech, remarks: remarks,
                                      precedingNarration: narration, key: key))
            previous = (paragraph, true)
        }
        return DialogueScript(paragraphs: paragraphs, lines: lines)
    }

    // MARK: - Абзацы

    /// Непустые абзацы: между ними перевод строки. Ручной перенос (U+2028) абзац не рвёт — стихи.
    static func paragraphRanges(in string: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var start = 0
        let length = string.length
        func close(_ end: Int) {
            var from = start
            var to = end
            while from < to, isSpace(string.character(at: from)) { from += 1 }
            while to > from, isSpace(string.character(at: to - 1)) { to -= 1 }
            if to > from { result.append(NSRange(location: from, length: to - from)) }
        }
        for index in 0..<length {
            let unit = string.character(at: index)
            if unit == 0x0A || unit == 0x0D || unit == 0x2029 {
                close(index)
                start = index + 1
            }
        }
        close(length)
        return result
    }

    static func isSpace(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0xA0 || unit == 0x2028 || unit == 0x202F || unit == 0x2009
            || unit == 0xFFFC || unit == 0xAD
    }

    // MARK: - Речь в абзаце

    static let dashes: Set<unichar> = [0x2014, 0x2013, 0x2015, 0x2012] // — – ― ‒

    /// Куски прямой речи в абзаце.
    static func speechRanges(inParagraph paragraph: NSRange, of string: NSString) -> [NSRange] {
        let first = string.character(at: paragraph.location)
        let end = paragraph.location + paragraph.length
        // Русская реплика: абзац начинается с тире.
        if dashes.contains(first) || (first == 0x2D && paragraph.length > 1 && isSpace(string.character(at: paragraph.location + 1))) {
            var start = paragraph.location + 1
            while start < end, isSpace(string.character(at: start)) { start += 1 }
            guard start < end else { return [] }
            return trimmed(toggled(NSRange(location: start, length: end - start), in: string), string: string)
        }
        return trimmed(quoted(paragraph, in: string), string: string)
    }

    /// Речь и ремарки, разделённые тире: «Пойдём, — сказал он, — пора». Тире
    /// переключает речь и слова автора, только если перед ним знак препинания —
    /// «Я — человек» внутри реплики остаётся речью.
    private static let toggle = try! NSRegularExpression(pattern: #"[,.!?…:;][»”"]?[  ]+[—–―‒-][  ]+"#)

    static func toggled(_ range: NSRange, in string: NSString, startsWithSpeech: Bool = true) -> [NSRange] {
        var result: [NSRange] = []
        var cursor = range.location
        var inSpeech = startsWithSpeech
        for match in toggle.matches(in: string as String, range: range) {
            // Знак препинания остаётся с куском перед тире.
            let cut = match.range.location + 1
            if inSpeech, cut > cursor { result.append(NSRange(location: cursor, length: cut - cursor)) }
            cursor = match.range.location + match.range.length
            inSpeech.toggle()
        }
        let end = range.location + range.length
        if inSpeech, end > cursor { result.append(NSRange(location: cursor, length: end - cursor)) }
        return result
    }

    private static let closers: [unichar: [unichar]] = [
        0x00AB: [0x00BB], // « »
        0x201C: [0x201D], // “ ”
        0x201E: [0x201C, 0x201D], // „ “
        0x0022: [0x0022], // " "
        0x2018: [0x2019], // ‘ ’ — британские реплики
    ]

    /// Речь в кавычках: «…», “…”, „…“, "…". Кавычки в середине фразы бывают и
    /// у названий («Война и мир») — речью считаются только те, что похожи на
    /// реплику: с запятой или точкой перед закрывающей кавычкой, после двоеточия,
    /// с тире после, или кавычки во весь абзац.
    static func quoted(_ paragraph: NSRange, in string: NSString) -> [NSRange] {
        var result: [NSRange] = []
        let end = paragraph.location + paragraph.length
        var index = paragraph.location
        while index < end {
            let unit = string.character(at: index)
            guard let closing = closers[unit], opens(at: index, in: string, paragraph: paragraph),
                  let close = closingIndex(after: index, open: unit, closers: closing, in: string, end: end)
            else {
                index += 1
                continue
            }
            let inner = NSRange(location: index + 1, length: close - index - 1)
            if inner.length > 0, isSpeech(inner, open: index, close: close, in: string, paragraph: paragraph) {
                result.append(contentsOf: toggled(inner, in: string))
            }
            index = close + 1
        }
        return result
    }

    /// Прямая кавычка открывает, только если перед ней начало абзаца, пробел,
    /// скобка или тире; изогнутые — всегда.
    private static func opens(at index: Int, in string: NSString, paragraph: NSRange) -> Bool {
        let unit = string.character(at: index)
        guard unit == 0x22 || unit == 0x2018 else { return true }
        guard index > paragraph.location else { return true }
        let before = string.character(at: index - 1)
        return isSpace(before) || before == 0x28 || before == 0x5B || dashes.contains(before) || before == 0x3A
    }

    private static func closingIndex(after open: Int, open unit: unichar, closers: [unichar], in string: NSString, end: Int) -> Int? {
        var depth = 0
        var index = open + 1
        while index < end {
            let current = string.character(at: index)
            // ’ между буквами — апостроф (don’t), а не кавычка.
            if current == 0x2019, index + 1 < end, isLetter(string.character(at: index + 1)) {
                index += 1
                continue
            }
            if current == unit, unit != 0x22, !closers.contains(current) {
                depth += 1
            } else if closers.contains(current) {
                if depth == 0 { return index }
                depth -= 1
            }
            index += 1
        }
        return nil
    }

    private static let speechEnd: Set<unichar> = [0x2C, 0x2E, 0x21, 0x3F, 0x2026, 0x2014, 0x2013] // , . ! ? … — –

    private static func isSpeech(_ inner: NSRange, open: Int, close: Int, in string: NSString, paragraph: NSRange) -> Bool {
        var last = inner.location + inner.length - 1
        while last > inner.location, isSpace(string.character(at: last)) { last -= 1 }
        if speechEnd.contains(string.character(at: last)) { return true }
        // После двоеточия: «Пьер сказал: „Пойдём“».
        var before = open - 1
        while before >= paragraph.location, isSpace(string.character(at: before)) { before -= 1 }
        if before >= paragraph.location, string.character(at: before) == 0x3A { return true }
        // Тире после кавычки: «Пойдём», — сказал он.
        var after = close + 1
        let end = paragraph.location + paragraph.length
        if after < end, string.character(at: after) == 0x2C { after += 1 }
        while after < end, isSpace(string.character(at: after)) { after += 1 }
        if after < end, dashes.contains(string.character(at: after)) { return true }
        // Ремарка внутри кавычек в начале абзаца: «Пойдём, — сказал он, — пора», и встал.
        if before < paragraph.location {
            var scan = inner.location + 1
            let innerEnd = inner.location + inner.length - 1
            while scan < innerEnd {
                if dashes.contains(string.character(at: scan)), isSpace(string.character(at: scan - 1)),
                   isSpace(string.character(at: scan + 1)) { return true }
                scan += 1
            }
        }
        // Кавычки во весь абзац.
        return before < paragraph.location && after >= end
    }

    /// Без пустых кусков и пробелов по краям.
    private static func trimmed(_ ranges: [NSRange], string: NSString) -> [NSRange] {
        ranges.compactMap { range in
            var from = range.location
            var to = range.location + range.length
            while from < to, isSpace(string.character(at: from)) { from += 1 }
            while to > from, isSpace(string.character(at: to - 1)) { to -= 1 }
            guard to > from else { return nil }
            let piece = NSRange(location: from, length: to - from)
            return hasLetters(string.substring(with: piece)) ? piece : nil
        }
    }

    /// Всё, что в абзаце не речь, — слова автора (с буквами).
    static func complement(of speech: [NSRange], in paragraph: NSRange, string: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var cursor = paragraph.location
        for range in speech {
            if range.location > cursor { result.append(NSRange(location: cursor, length: range.location - cursor)) }
            cursor = max(cursor, range.location + range.length)
        }
        let end = paragraph.location + paragraph.length
        if end > cursor { result.append(NSRange(location: cursor, length: end - cursor)) }
        return result.filter { hasLetters(string.substring(with: $0)) }
    }

    static func isLetter(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.letters.contains(scalar)
    }

    public static func hasLetters(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
    }

    // MARK: - Отпечаток

    /// Текст без того, что вставляет вёрстка: мягких переносов, картинок, лишних пробелов.
    static func normalized(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var space = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0xAD, 0xFFFC, 0x2060, 0x200B: continue
            case 0x20, 0x09, 0x0A, 0x0D, 0xA0, 0x2028, 0x2029, 0x202F, 0x2009:
                space = true
            default:
                if space, !result.isEmpty { result.append(" ") }
                space = false
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// FNV-1a, 64 бита: ключ стабилен между запусками, в отличие от `hashValue`.
    static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }
}
