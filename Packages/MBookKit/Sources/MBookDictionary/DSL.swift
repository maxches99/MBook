import Foundation

/// Словари ABBYY Lingvo в исходном виде — DSL. Текстовый файл (обычно UTF-16LE,
/// бывает UTF-8 и cp1251): заголовок `#NAME`, `#INDEX_LANGUAGE`,
/// `#CONTENTS_LANGUAGE`, дальше карточки — одна или несколько строк-заголовков с
/// начала строки и тело, каждая строка которого начинается с пробела или табуляции.
public enum DSL {
    public struct Header: Sendable, Equatable {
        public var name: String?
        public var indexLanguage: String?
        public var contentsLanguage: String?
    }

    // MARK: - Кодировка и строки

    enum Encoding: Equatable {
        case utf16LE, utf16BE, utf8, cp1251
    }

    /// Кодировка по BOM, по нулям через байт (UTF-16 без BOM) или по пробе UTF-8.
    static func detectEncoding(_ head: Data) -> (encoding: Encoding, bomLength: Int) {
        let bytes = [UInt8](head.prefix(1 << 20))
        if bytes.starts(with: [0xFF, 0xFE]) { return (.utf16LE, 2) }
        if bytes.starts(with: [0xFE, 0xFF]) { return (.utf16BE, 2) }
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return (.utf8, 3) }
        let sample = bytes.prefix(4096)
        var oddZeros = 0
        var evenZeros = 0
        for (i, byte) in sample.enumerated() where byte == 0 {
            if i % 2 == 1 { oddZeros += 1 } else { evenZeros += 1 }
        }
        if oddZeros > sample.count / 8 { return (.utf16LE, 0) }
        if evenZeros > sample.count / 8 { return (.utf16BE, 0) }
        // Обрезанный посреди буквы хвост пробы не считается ошибкой UTF-8.
        var probe = Array(bytes)
        while let last = probe.last, last & 0xC0 == 0x80 || last >= 0xC0 { probe.removeLast(); if last >= 0xC0 { break } }
        if String(bytes: probe, encoding: .utf8) != nil { return (.utf8, 0) }
        return (.cp1251, 0)
    }

    /// Строки файла по одной, без чтения всего файла в строку: файл отображается в
    /// память, каждая строка декодируется отдельно. `body` получает строку без
    /// перевода строки и `\r`.
    static func forEachLine(in url: URL, _ body: (String) throws -> Void) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let (encoding, bom) = detectEncoding(data)
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var start = bom
            switch encoding {
            case .utf16LE, .utf16BE:
                var i = bom
                let little = encoding == .utf16LE
                while i + 1 < count {
                    let isNewline = little ? (bytes[i] == 0x0A && bytes[i + 1] == 0) : (bytes[i] == 0 && bytes[i + 1] == 0x0A)
                    if isNewline {
                        try body(decodeUTF16(bytes, start, i, little: little))
                        start = i + 2
                    }
                    i += 2
                }
                if start + 1 < count { try body(decodeUTF16(bytes, start, count - (count - start) % 2, little: little)) }
            case .utf8, .cp1251:
                var i = bom
                while i < count {
                    if bytes[i] == 0x0A {
                        try body(decode8(bytes, start, i, encoding))
                        start = i + 1
                    }
                    i += 1
                }
                if start < count { try body(decode8(bytes, start, count, encoding)) }
            }
        }
    }

    private static func decodeUTF16(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, little: Bool) -> String {
        // UTF-16LE на little-endian (все устройства Apple): единицы читаются прямо из отображения.
        if little, (end - start) % 2 == 0, let base = bytes.baseAddress, Int(bitPattern: base + start) % 2 == 0 {
            var count = (end - start) / 2
            let units = UnsafeRawPointer(base + start).assumingMemoryBound(to: UInt16.self)
            if count > 0, units[count - 1] == 0x0D { count -= 1 }
            return String(decoding: UnsafeBufferPointer(start: units, count: count), as: UTF16.self)
        }
        var units: [UInt16] = []
        units.reserveCapacity((end - start) / 2)
        var i = start
        while i < end, i + 1 < bytes.count {
            let unit = little ? UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8 : UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
            units.append(unit)
            i += 2
        }
        if units.last == 0x0D { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    private static func decode8(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ encoding: Encoding) -> String {
        var stop = end
        if stop > start, bytes[stop - 1] == 0x0D { stop -= 1 }
        let slice = UnsafeBufferPointer(rebasing: bytes[start..<stop])
        if encoding == .utf8 { return String(decoding: slice, as: UTF8.self) }
        return String(data: Data(slice), encoding: .windowsCP1251) ?? String(decoding: slice, as: UTF8.self)
    }

    // MARK: - Разбор файла

    /// Карточка: заголовки как в файле и строки тела (с начальными пробелами снятыми).
    struct Card {
        var headwords: [String] = []
        var body: [String] = []
    }

    /// Пройти файл: заголовок файла и карточки по одной. Комментарии `{{…}}`
    /// (и многострочные) убираются ещё здесь.
    static func parse(url: URL, header: inout Header, card handle: (Card) throws -> Void) throws {
        var current = Card()
        var inComment = false
        var seenCard = false
        func flush() throws {
            if !current.headwords.isEmpty, !current.body.isEmpty { try handle(current) }
            current = Card()
        }
        try forEachLine(in: url) { rawLine in
            var line = stripComments(rawLine, inComment: &inComment)
            if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
            if !seenCard, line.hasPrefix("#") {
                parseDirective(line, into: &header)
                return
            }
            guard line.contains(where: { !$0.isWhitespace }) else { return }
            if let first = line.first, first == " " || first == "\t" {
                guard !current.headwords.isEmpty else { return }
                current.body.append(String(line.drop { $0 == " " || $0 == "\t" }))
            } else {
                seenCard = true
                if !current.body.isEmpty { try flush() }
                current.headwords.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        try flush()
    }

    static func parseDirective(_ line: String, into header: inout Header) {
        let parts = line.dropFirst().split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2 else { return }
        let value = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        switch parts[0].uppercased() {
        case "NAME": header.name = value
        case "INDEX_LANGUAGE": header.indexLanguage = value
        case "CONTENTS_LANGUAGE": header.contentsLanguage = value
        default: break
        }
    }

    static func stripComments(_ line: String, inComment: inout Bool) -> String {
        guard inComment || line.contains("{{") else { return line }
        var result = ""
        var rest = Substring(line)
        while !rest.isEmpty {
            if inComment {
                guard let end = rest.range(of: "}}") else { return result }
                rest = rest[end.upperBound...]
                inComment = false
            } else if let start = rest.range(of: "{{") {
                result += rest[..<start.lowerBound]
                rest = rest[start.upperBound...]
                inComment = true
            } else {
                result += rest
                rest = ""
            }
        }
        return result
    }

    // MARK: - Заголовки

    /// Заголовок карточки: как показывать и по каким ключам искать.
    /// `{…}` — показывается, но не ищется; `(…)` — необязательная часть: ищется и
    /// с ней, и без неё («colo(u)r» — «color» и «colour»); `\x` — буква как есть;
    /// теги `[…]` убираются.
    public static func headword(_ raw: String) -> (display: String, keys: [String]) {
        enum Kind { case normal, unsorted, optional }
        var segments: [(text: String, kind: Kind)] = [("", .normal)]
        var kind = Kind.normal
        var chars = Array(raw)
        var i = 0
        var cleaned: [(Character, escaped: Bool)] = []
        // Сначала — теги и экранирование.
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                cleaned.append((chars[i + 1], true))
                i += 2
                continue
            }
            if c == "[", let close = chars[i...].firstIndex(of: "]") {
                i = close + 1
                continue
            }
            cleaned.append((c, false))
            i += 1
        }
        chars = []
        for (c, escaped) in cleaned {
            if !escaped {
                switch (c, kind) {
                case ("{", .normal):
                    kind = .unsorted; segments.append(("", .unsorted)); continue
                case ("}", .unsorted):
                    kind = .normal; segments.append(("", .normal)); continue
                case ("(", .normal):
                    kind = .optional; segments.append(("", .optional)); continue
                case (")", .optional):
                    kind = .normal; segments.append(("", .normal)); continue
                default: break
                }
            }
            segments[segments.count - 1].text.append(c)
        }
        let display = segments.map { $0.kind == .optional ? "(\($0.text))" : $0.text }.joined()
            .replacingOccurrences(of: "()", with: "")
        var keys = [""]
        for segment in segments {
            switch segment.kind {
            case .normal: keys = keys.map { $0 + segment.text }
            case .unsorted: continue
            case .optional:
                guard !segment.text.isEmpty else { continue }
                keys = keys.flatMap { [$0, $0 + segment.text] }
                if keys.count > 16 { keys = Array(keys.prefix(16)) }
            }
        }
        var seen = Set<String>()
        let unique = keys.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert(DictionaryKey.fold($0)).inserted }
        return (display.split(whereSeparator: \.isWhitespace).joined(separator: " "), unique)
    }

    // MARK: - Тело статьи

    /// Тело карточки в `ArticleText`. `headword` подставляется вместо `~`.
    public static func render(body: [String], headword: String) -> ArticleText {
        var builder = ArticleBuilder()
        var stack: [(name: String, style: ArticleText.Style, role: ArticleText.Role, link: String?)] = []
        var mediaDepth = 0
        var inRef = false  // внутри [ref]: текст копится — он же адрес
        var refText = ""

        for line in body {
            var text = Substring(line)
            builder.indent = 0
            // Подстатья: «@ слово» — жирной строкой, «@» один — конец подстатьи.
            if text.hasPrefix("@") {
                builder.breakParagraph()
                let sub = text.dropFirst().trimmingCharacters(in: .whitespaces)
                if !sub.isEmpty {
                    let saved = builder.style
                    builder.style = [.bold]
                    builder.append(headwordDisplay(sub))
                    builder.style = saved
                    builder.breakParagraph()
                }
                continue
            }
            var buffer = ""
            func emit() {
                guard !buffer.isEmpty else { return }
                if mediaDepth == 0 {
                    if inRef { refText += buffer }
                    builder.append(buffer)
                }
                buffer = ""
            }
            while let c = text.first {
                text = text.dropFirst()
                switch c {
                case "\\":
                    if let next = text.first {
                        buffer.append(next)
                        text = text.dropFirst()
                    }
                case "~":
                    buffer += headword
                case "^" where text.first == "~":
                    text = text.dropFirst()
                    buffer += headword.prefix(1).uppercased() + headword.dropFirst()
                case "<" where text.first == "<":
                    guard let end = text.range(of: ">>") else { buffer.append(c); continue }
                    emit()
                    let target = String(text[text.index(after: text.startIndex)..<end.lowerBound])
                    text = text[end.upperBound...]
                    let saved = (builder.link, builder.style)
                    builder.link = headwordDisplay(target)
                    builder.style.insert(.underline)
                    builder.append(target)
                    (builder.link, builder.style) = saved
                case "[":
                    guard let close = text.firstIndex(of: "]") else { buffer.append(c); continue }
                    emit()
                    let tag = String(text[..<close])
                    text = text[text.index(after: close)...]
                    let isClosing = tag.hasPrefix("/")
                    let body = isClosing ? String(tag.dropFirst()) : tag
                    let name = String(body.prefix { !$0.isWhitespace }).lowercased()
                    if name == "s" || name == "video" {
                        mediaDepth = max(0, mediaDepth + (isClosing ? -1 : 1))
                        continue
                    }
                    if isClosing {
                        if name == "ref", let position = stack.lastIndex(where: { $0.name == "ref" }) {
                            // Ссылка — на сам текст внутри [ref].
                            let target = refText.trimmingCharacters(in: .whitespaces)
                            inRef = false
                            refText = ""
                            builder.retarget(link: target)
                            restore(&builder, &stack, from: position)
                            continue
                        }
                        if name.hasPrefix("m") { builder.indent = 0; continue }
                        if let position = stack.lastIndex(where: { $0.name == name }) { restore(&builder, &stack, from: position) }
                        continue
                    }
                    if name == "m" || (name.count == 2 && name.hasPrefix("m") && name.last?.isNumber == true) {
                        builder.indent = name == "m" ? 1 : Int(String(name.last!)) ?? 1
                        continue
                    }
                    stack.append((name, builder.style, builder.role, builder.link))
                    switch name {
                    case "b": builder.style.insert(.bold)
                    case "i": builder.style.insert(.italic)
                    case "u": builder.style.insert(.underline)
                    case "sup": builder.style.insert(.superscript)
                    case "sub": builder.style.insert(.subscript)
                    case "p": builder.role = .label; builder.style.insert(.italic)
                    case "trn", "trn1": builder.role = .translation
                    case "!trs", "!trn": builder.role = .plain
                    case "ex": builder.role = .example
                    case "com", "*": builder.role = .comment
                    case "t": builder.role = .transcription
                    case "ref":
                        builder.link = "\u{0}"  // заменится текстом ссылки при закрытии
                        builder.style.insert(.underline)
                        inRef = true
                        refText = ""
                    default: break  // c, lang, ', url, preview, br — без оформления
                    }
                default:
                    buffer.append(c)
                }
            }
            emit()
            builder.breakParagraph()
        }
        return builder.finish()
    }

    private static func restore(
        _ builder: inout ArticleBuilder,
        _ stack: inout [(name: String, style: ArticleText.Style, role: ArticleText.Role, link: String?)],
        from position: Int
    ) {
        let saved = stack[position]
        stack.removeSubrange(position...)
        builder.style = saved.style
        builder.role = saved.role
        builder.link = saved.link
    }

    /// Заголовок для показа и ссылок: без тегов, фигурных скобок и экранирования.
    static func headwordDisplay(_ raw: String) -> String {
        headword(raw).display.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
    }
}

