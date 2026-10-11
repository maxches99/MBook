import Foundation

/// StarDict: `.ifo` (сведения), `.idx` (слова по алфавиту и где статья),
/// `.dict` или `.dict.dz` (статьи подряд), необязательный `.syn` (синонимы —
/// другие слова, ведущие к той же статье). Формат — по описанию StarDict 2.4.2
/// (`doc/StarDictFileFormat`).
public enum StarDict {
    public struct Info: Sendable, Equatable {
        public var bookName: String
        public var wordCount: Int
        public var synWordCount: Int
        /// 64 — смещения в `.idx` восьмибайтовые (StarDict 3.0).
        public var offsetBits: Int
        /// Типы полей статьи, если они у всех статей одни: «m», «h», «tm»…
        public var sameTypeSequence: String?
        public var description: String?
        public var author: String?
        /// Языки из `lang=en-ru` (так пишет pyglossary), если есть.
        public var languages: (String, String)?

        public static func == (lhs: Info, rhs: Info) -> Bool {
            lhs.bookName == rhs.bookName && lhs.wordCount == rhs.wordCount && lhs.sameTypeSequence == rhs.sameTypeSequence
                && lhs.offsetBits == rhs.offsetBits && lhs.synWordCount == rhs.synWordCount
        }
    }

    public static func parseInfo(_ data: Data) throws -> Info {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("StarDict's dict ifo file") == true else {
            throw DictionaryError.unreadable(String(localized: "это не .ifo StarDict"))
        }
        var values: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            values[key] = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
        }
        let name = values["bookname"].flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Без названия")
        var languages: (String, String)?
        if let lang = values["lang"] {
            let parts = lang.split(whereSeparator: { "-_ >".contains($0) }).map(String.init)
            if parts.count == 2 { languages = (parts[0].lowercased(), parts[1].lowercased()) }
        }
        return Info(
            bookName: name,
            wordCount: Int(values["wordcount"] ?? "") ?? 0,
            synWordCount: Int(values["synwordcount"] ?? "") ?? 0,
            offsetBits: Int(values["idxoffsetbits"] ?? "") ?? 32,
            sameTypeSequence: values["sametypesequence"].flatMap { $0.isEmpty ? nil : $0 },
            description: values["description"],
            author: values["author"],
            languages: languages
        )
    }

    /// Слова `.idx` по порядку: слово, смещение и длина статьи в `.dict`.
    public static func parseIndex(_ data: Data, offsetBits: Int) throws -> [DictionaryIndex.Item] {
        var items: [DictionaryIndex.Item] = []
        let offsetSize = offsetBits == 64 ? 8 : 4
        var position = 0
        let count = data.count
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            while position < count {
                var end = position
                while end < count, bytes[end] != 0 { end += 1 }
                guard end + 1 + offsetSize + 4 <= count else {
                    throw DictionaryError.unreadable(String(localized: ".idx обрывается"))
                }
                let word = String(decoding: UnsafeBufferPointer(rebasing: bytes[position..<end]), as: UTF8.self)
                var at = end + 1
                var offset: UInt64 = 0
                for _ in 0..<offsetSize {
                    offset = offset << 8 | UInt64(bytes[at])
                    at += 1
                }
                var size: UInt32 = 0
                for _ in 0..<4 {
                    size = size << 8 | UInt32(bytes[at])
                    at += 1
                }
                items.append(DictionaryIndex.Item(headword: word, offset: offset, length: size))
                position = at
            }
        }
        return items
    }

    /// Синонимы `.syn`: слово и номер записи в `.idx`, к статье которой оно ведёт.
    public static func parseSynonyms(_ data: Data) throws -> [(word: String, index: Int)] {
        var result: [(String, Int)] = []
        var position = 0
        let count = data.count
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            while position < count {
                var end = position
                while end < count, bytes[end] != 0 { end += 1 }
                guard end + 5 <= count else { throw DictionaryError.unreadable(String(localized: ".syn обрывается")) }
                let word = String(decoding: UnsafeBufferPointer(rebasing: bytes[position..<end]), as: UTF8.self)
                let i = end + 1
                let index = Int(UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16 | UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 3]))
                result.append((word, index))
                position = end + 5
            }
        }
        return result
    }

    /// Статья из байтов `.dict`: поля по типам. Строчная буква — текст до нуля
    /// (у последнего поля при `sametypesequence` нуля нет), заглавная — размер u32 и
    /// двоичные данные (звук, картинка) — их пропускаем.
    public static func render(_ data: Data, sameTypeSequence: String?) -> ArticleText {
        var fields: [(type: Character, text: String)] = []
        let bytes = [UInt8](data)
        var position = 0

        func readText(last: Bool) -> String {
            var end = position
            if last {
                end = bytes.count
            } else {
                while end < bytes.count, bytes[end] != 0 { end += 1 }
            }
            let text = String(decoding: bytes[position..<end], as: UTF8.self)
            position = min(bytes.count, end + 1)
            return text
        }

        func skipBinary(last: Bool) {
            if last { position = bytes.count; return }
            guard position + 4 <= bytes.count else { position = bytes.count; return }
            let size = Int(UInt32(bytes[position]) << 24 | UInt32(bytes[position + 1]) << 16 | UInt32(bytes[position + 2]) << 8 | UInt32(bytes[position + 3]))
            position = min(bytes.count, position + 4 + size)
        }

        if let sequence = sameTypeSequence {
            let types = Array(sequence)
            for (number, type) in types.enumerated() where position < bytes.count {
                let last = number == types.count - 1
                if type.isUppercase { skipBinary(last: last) } else { fields.append((type, readText(last: last))) }
            }
        } else {
            while position < bytes.count {
                let type = Character(UnicodeScalar(bytes[position]))
                position += 1
                if type.isUppercase { skipBinary(last: false) } else { fields.append((type, readText(last: false))) }
            }
        }

        var paragraphs: [ArticleText.Paragraph] = []
        for field in fields {
            switch field.type {
            case "h":
                paragraphs += TagMarkup.render(field.text, collapsesWhitespace: true).paragraphs
            case "g", "x":
                paragraphs += TagMarkup.render(field.text, collapsesWhitespace: false).paragraphs
            case "t":
                let text = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    paragraphs.append(.init(spans: [.init(text: "[\(text)]", role: .transcription)]))
                }
            case "r", "n":
                continue  // список файлов ресурсов, данные WordNet
            default:  // m, l, y, k, w и неизвестные — простой текст
                for line in field.text.components(separatedBy: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { paragraphs.append(.init(spans: [.init(text: trimmed)])) }
                }
            }
        }
        return ArticleText(paragraphs: paragraphs)
    }
}
