import Foundation
import MBookTypeset
import NaturalLanguage

// MARK: - Быстрое чтение по слову (ADR-079): нарезка абзацев в кадры

/// Нарезка главы в кадры. Слова находит `NLTokenizer` (русский, английский и языки
/// без пробелов), а склейку решают правила поверх него: пунктуация прилипает к слову,
/// «кто-то», «e.g.» и «1 000» — одно слово, тире — отдельный кадр, длинное слово
/// дробится по мягким переносам книги или по слогам системного словаря.
/// Чистая функция — проверяется тестами без экрана и без часов.
public enum RapidTokenizer {
    /// Слово от стольких букв дробится на куски.
    public static let splitLetters = 13
    /// Кусок длинного слова — не длиннее стольких букв (если есть где разрезать).
    public static let chunkLetters = 10
    /// И не короче стольких: огрызок из двух букв читать труднее целого слова.
    public static let minimumChunkLetters = 3

    public static func plan(spineIndex: Int, paragraphs: [RapidParagraph], language: String? = nil) -> RapidPlan {
        var frames: [RapidFrame] = []
        var texts: [String] = []
        var textCharacters = 0
        var words = 0
        for (index, paragraph) in paragraphs.enumerated() {
            switch paragraph.role {
            case .skipped(let kind):
                texts.append("")
                frames.append(RapidFrame(
                    kind: .skipped(kind), text: "", focus: nil,
                    plainOffset: paragraph.start, plainLength: paragraph.plainLength, paragraph: index
                ))
            case .heading:
                texts.append(paragraph.text)
                let title = collapse(paragraph.text)
                guard !title.isEmpty else { continue }
                frames.append(RapidFrame(
                    kind: .heading, text: title, focus: nil, pauses: .paragraph,
                    letters: title.filter { $0.isLetter || $0.isNumber }.count,
                    plainOffset: paragraph.start, plainLength: paragraph.plainLength, paragraph: index,
                    rangeInParagraph: NSRange(location: 0, length: (paragraph.text as NSString).length),
                    startsPhrase: true
                ))
            case .text:
                texts.append(paragraph.text)
                let units = self.units(of: paragraph, language: language)
                let made = self.frames(of: units, in: paragraph, index: index, language: language)
                frames.append(contentsOf: made)
                textCharacters += (paragraph.text as NSString).length + 1
                words += units.filter { !$0.isDash }.count
            }
        }
        let perWord = words > 0 ? Double(textCharacters) / Double(words) : nil
        return RapidPlan(spineIndex: spineIndex, frames: frames, paragraphs: texts, charactersPerWord: perWord)
    }

    // MARK: - Слова

    /// Слово с прилипшей пунктуацией или тире. Позиции — UTF-16 чистого текста абзаца.
    struct Unit {
        var text: String
        var start: Int
        var end: Int
        /// Само слово, без пунктуации по краям.
        var coreStart: Int
        var coreEnd: Int
        /// Сколько символов (`Character`) пунктуации перед словом в `text`.
        var leading: Int
        var isDash = false
    }

    static func units(of paragraph: RapidParagraph, language: String?) -> [Unit] {
        let text = paragraph.text
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        if let language, !language.isEmpty {
            tokenizer.setLanguage(NLLanguage(rawValue: String(language.prefix(2)).lowercased()))
        }
        var tokens: [NSRange] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            tokens.append(NSRange(range, in: text))
            return true
        }
        let cuts = Set(paragraph.cuts.map(\.at))

        func string(_ range: Range<Int>) -> String {
            String(decoding: units[range], as: UTF16.self)
        }
        func isSpace(_ index: Int) -> Bool {
            guard index >= 0, index < units.count, let scalar = Unicode.Scalar(units[index]) else { return false }
            return Character(scalar).isWhitespace
        }
        // Тире: длинное и среднее всегда, дефис — только отбитый пробелом («слово - слово»).
        func isDash(_ index: Int) -> Bool {
            guard index >= 0, index < units.count else { return false }
            switch units[index] {
            case 0x2014, 0x2013, 0x2015, 0x2012, 0x2E3A, 0x2E3B: return true
            case 0x2D: return isSpace(index - 1) || isSpace(index + 1) || index == 0 || index == units.count - 1
            default: return false
            }
        }
        func isSeparator(_ index: Int) -> Bool { isSpace(index) || isDash(index) }

        var result: [Unit] = []
        /// Пунктуация, которая ждёт следующего слова: открывающая кавычка, скобка.
        var pendingLead = ""
        var pendingLeadStart: Int?
        var cursor = 0

        func attachToLast(_ range: Range<Int>) {
            guard !range.isEmpty else { return }
            if let last = result.indices.last, !result[last].isDash {
                result[last].text += string(range)
                result[last].end = range.upperBound
            } else {
                // Пунктуация без слова перед ней (начало абзаца, после тире) — к следующему.
                if pendingLeadStart == nil { pendingLeadStart = range.lowerBound }
                pendingLead += string(range)
            }
        }

        /// Промежуток между словами: склеить их или разложить пунктуацию и тире.
        func gap(_ range: Range<Int>, next token: NSRange?) -> Bool {
            if let token, let last = result.last, !last.isDash, pendingLead.isEmpty,
               shouldMerge(range, next: token, previous: last) {
                return true
            }
            // Хвост сразу за словом — его пунктуация; голова перед следующим — его.
            // Слова до промежутка нет (начало абзаца, тире) — разбираем всё как середину.
            var lower = range.lowerBound
            if let last = result.last, !last.isDash {
                while lower < range.upperBound, !isSeparator(lower) { lower += 1 }
                attachToLast(range.lowerBound..<lower)
            }
            var upper = range.upperBound
            if token != nil {
                while upper > lower, !isSeparator(upper - 1) { upper -= 1 }
            }
            var index = lower
            while index < upper {
                if isSpace(index) {
                    index += 1
                    continue
                }
                var end = index + 1
                if isDash(index) {
                    while end < upper, isDash(end) { end += 1 }
                    result.append(Unit(
                        text: string(index..<end), start: index, end: end,
                        coreStart: index, coreEnd: end, leading: 0, isDash: true
                    ))
                    pendingLead = ""
                    pendingLeadStart = nil
                } else {
                    while end < upper, !isSeparator(end) { end += 1 }
                    let piece = string(index..<end)
                    if piece.allSatisfy(isBullet) {
                        // Маркер списка не слово.
                    } else if piece.allSatisfy(isOpening) {
                        if pendingLeadStart == nil { pendingLeadStart = index }
                        pendingLead += piece
                    } else {
                        attachToLast(index..<end)
                    }
                }
                index = end
            }
            if upper < range.upperBound {
                if pendingLeadStart == nil { pendingLeadStart = upper }
                pendingLead += string(upper..<range.upperBound)
            }
            return false
        }

        func shouldMerge(_ range: Range<Int>, next token: NSRange, previous: Unit) -> Bool {
            // Сноска или формула между словами — граница.
            if cuts.contains(where: { $0 >= range.lowerBound && $0 <= range.upperBound }) { return false }
            if range.isEmpty {
                // Языки без пробелов: слова идут вплотную, и это разные слова.
                let before = range.lowerBound > 0 ? units[range.lowerBound - 1] : 0
                let after = units[token.location]
                return !isIdeographic(before) && !isIdeographic(after)
            }
            if (range.lowerBound..<range.upperBound).allSatisfy({ !isSeparator($0) }) {
                // «кто-то», «e.g», «U.S.A», «Ну...да».
                return true
            }
            // «1 000 000»: группы разрядов через один пробел.
            if range.count == 1, isSpace(range.lowerBound),
               string(previous.coreStart..<previous.coreEnd).allSatisfy({ $0.isNumber || $0.isWhitespace }),
               token.length == 3, string(token.location..<(token.location + 3)).allSatisfy(\.isNumber) {
                return true
            }
            return false
        }

        for token in tokens {
            let merged = gap(cursor..<token.location, next: token)
            let tokenRange = token.location..<(token.location + token.length)
            if merged, let last = result.indices.last {
                result[last].text += string(cursor..<tokenRange.upperBound)
                result[last].end = tokenRange.upperBound
                result[last].coreEnd = tokenRange.upperBound
            } else {
                let start = pendingLeadStart ?? token.location
                result.append(Unit(
                    text: pendingLead + string(tokenRange), start: start, end: tokenRange.upperBound,
                    coreStart: token.location, coreEnd: tokenRange.upperBound, leading: pendingLead.count
                ))
                pendingLead = ""
                pendingLeadStart = nil
            }
            cursor = tokenRange.upperBound
        }
        _ = gap(cursor..<units.count, next: nil)
        return result
    }

    // MARK: - Кадры

    static func frames(of units: [Unit], in paragraph: RapidParagraph, index: Int, language: String?) -> [RapidFrame] {
        var frames: [RapidFrame] = []
        var cuts = paragraph.cuts[...]
        let source = Array(paragraph.text.utf16)
        var startsPhrase = true

        func flushCuts(upTo position: Int) {
            while let cut = cuts.first, cut.at <= position {
                cuts.removeFirst()
                frames.append(RapidFrame(
                    kind: .skipped(cut.kind), text: "", focus: nil,
                    plainOffset: paragraph.plainOffset(at: cut.at) - cut.plainLength, plainLength: cut.plainLength,
                    paragraph: index, rangeInParagraph: NSRange(location: cut.at, length: 0)
                ))
            }
        }

        for (position, unit) in units.enumerated() {
            flushCuts(upTo: unit.start)
            let next = position + 1 < units.count ? units[position + 1] : nil
            let core = String(decoding: source[unit.coreStart..<unit.coreEnd], as: UTF16.self)
            let trailing = String(unit.text.dropFirst(unit.leading + core.count))
            var pauses: RapidPause = []
            if unit.isDash {
                pauses.insert(.dash)
            } else {
                if trailing.contains(where: { ",;:".contains($0) }) { pauses.insert(.clause) }
                if trailing.contains(where: { ".!?…。！？".contains($0) }), next.map(startsSentence) ?? true {
                    pauses.insert(.sentence)
                }
                if core.contains(where: \.isNumber) { pauses.insert(.number) }
            }
            if next == nil { pauses.insert(.paragraph) }
            let letters = core.filter { $0.isLetter || $0.isNumber }.count
            if letters >= RapidTiming.longWordLetters { pauses.insert(.long) }

            let pieces = unit.isDash || pauses.contains(.number) || letters < splitLetters
                ? [0]
                : chunkStarts(core: core, coreStart: unit.coreStart, softBreaks: paragraph.softBreaks, language: language)
            let coreUnits = Array(core.utf16)
            for (piece, from) in pieces.enumerated() {
                let isFirst = piece == 0
                let isLast = piece == pieces.count - 1
                let to = isLast ? coreUnits.count : pieces[piece + 1]
                var body = String(decoding: coreUnits[from..<to], as: UTF16.self)
                let lead = isFirst ? String(unit.text.prefix(unit.leading)) : ""
                if !isLast, !body.hasSuffix("-") { body += "-" }
                let text = lead + body + (isLast ? trailing : "")
                let start = isFirst ? unit.start : unit.coreStart + from
                let end = isLast ? unit.end : unit.coreStart + to
                let pieceLetters = body.filter { $0.isLetter || $0.isNumber }.count
                frames.append(RapidFrame(
                    kind: .word,
                    text: text,
                    focus: unit.isDash ? 0 : focusIndex(in: text, leading: lead.count, letters: pieceLetters),
                    pauses: isLast ? pauses : (pauses.intersection([.long]).union(.chunk)),
                    letters: pieceLetters,
                    plainOffset: paragraph.plainOffset(at: start),
                    plainLength: max(paragraph.plainEnd(at: end) - paragraph.plainOffset(at: start), 0),
                    paragraph: index,
                    rangeInParagraph: NSRange(location: start, length: end - start),
                    startsPhrase: isFirst && startsPhrase
                ))
            }
            startsPhrase = pauses.contains(.sentence)
        }
        flushCuts(upTo: Int.max)
        return frames
    }

    /// Опорная буква: около 35 % букв слова от начала (у слова из 1–2 букв — первая),
    /// пунктуация перед словом не считается. Номер — символа в тексте кадра.
    public static func focusIndex(in text: String, leading: Int, letters: Int) -> Int {
        let target = letters <= 1 ? 0 : min(Int(Double(letters) * 0.35), letters - 1)
        var seen = 0
        for (offset, character) in text.enumerated() where offset >= leading {
            guard character.isLetter || character.isNumber else { continue }
            if seen == target { return offset }
            seen += 1
        }
        return min(leading, max(text.count - 1, 0))
    }

    /// Где резать длинное слово: начала кусков (UTF-16 от начала слова), первый — 0.
    /// Места — дефисы самого слова и мягкие переносы книги, а если их нет —
    /// слоги по системному словарю. Куски по возможности не длиннее `chunkLetters`.
    static func chunkStarts(core: String, coreStart: Int, softBreaks: [Int], language: String?) -> [Int] {
        let units = Array(core.utf16)
        let length = units.count
        var candidates = Set(softBreaks.compactMap { $0 > coreStart && $0 < coreStart + length ? $0 - coreStart : nil })
        if candidates.isEmpty {
            candidates.formUnion(WordHyphenation.points(in: core, language: language))
        }
        for (offset, unit) in units.enumerated() where unit == 0x2D && offset + 1 < length {
            candidates.insert(offset + 1)
        }
        let sorted = candidates.filter { $0 >= minimumChunkLetters && length - $0 >= minimumChunkLetters }.sorted()
        var starts = [0]
        var from = 0
        let hyphens = Set(units.indices.filter { units[$0] == 0x2D }.map { $0 + 1 })
        while length - from > chunkLetters {
            let usable = sorted.filter { $0 - from >= minimumChunkLetters }
            let fitting = usable.filter { $0 - from <= chunkLetters }
            // Свой дефис слова — лучшее место: кусок не рвёт слог.
            guard let pick = fitting.last(where: hyphens.contains) ?? fitting.last ?? usable.first else { break }
            starts.append(pick)
            from = pick
        }
        return starts
    }

    // MARK: - Знаки

    /// Следующее слово начинает предложение: с заглавной, с цифры, с тире или кавычки,
    /// или у его письма нет регистра. «т. е. так» — не конец предложения.
    static func startsSentence(_ unit: Unit) -> Bool {
        if unit.isDash { return true }
        guard let first = unit.text.first(where: { $0.isLetter || $0.isNumber }) else { return true }
        if first.isNumber || first.isUppercase { return true }
        return !first.isCased
    }

    static func isOpening(_ character: Character) -> Bool {
        "«„“‘‚([{¿¡‹\"'".contains(character)
    }

    static func isBullet(_ character: Character) -> Bool {
        "•◦▪▫‣⁃∙·*⁂".contains(character)
    }

    static func isIdeographic(_ unit: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return scalar.properties.isIdeographic
            || (0x3040...0x30FF).contains(scalar.value)   // хирагана и катакана
            || (0x0E00...0x0E7F).contains(scalar.value)   // тайский
    }

    /// Заголовок одной строкой: переводы строк и двойные пробелы — в пробел.
    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

private extension Character {
    /// У буквы есть регистр: у кириллицы и латиницы да, у иероглифов нет.
    var isCased: Bool { isUppercase || isLowercase }
}
