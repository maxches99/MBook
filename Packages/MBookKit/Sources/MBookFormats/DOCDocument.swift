import Foundation
import MBookDomain

/// Старый Word (.doc, Word 97–2003): составной файл с потоками `WordDocument`
/// и `0Table`/`1Table`. Разбираем сами — системный конвертер есть только на
/// macOS. Путь как у спецификации [MS-DOC]: FIB → CLX → таблица кусков
/// (текст по кускам: сжатый cp1252 или UTF-16LE), стили STSH и свойства
/// абзацев PAPX — чтобы узнать заголовки и разбить на главы как у DOCX;
/// свойства знаков CHPX — жирный и курсив; сноски — из своего поддокумента.
public enum DOCDocument {
    /// Составной файл, внутри которого есть поток `WordDocument`.
    public static func isWordDocument(_ data: Data) -> Bool {
        guard CompoundFile.isCompound(data), let file = try? CompoundFile(data: data) else { return false }
        return file.contains("WordDocument")
    }

    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let file = try CompoundFile(data: data)
        guard file.contains("WordDocument") else { throw BookError.unsupportedFormat(String(localized: "составной файл без документа Word")) }
        let word = try WordFile(file: file)

        let paragraphs = word.paragraphs(in: 0..<word.ccpText, footnotes: true)
        let chapters = assemble(paragraphs)
        if chapters.isEmpty { throw BookError.corrupted(String(localized: "в файле нет текста")) }

        let summary = (try? file.stream("\u{5}SummaryInformation")).map(SummaryInformation.init)
        let fallback = name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        let text = chapters.map(\.node.plainText).joined(separator: " ")
        return try SimpleDocument(
            metadata: BookMetadata(
                title: summary?.title ?? fallback,
                authors: summary?.author.map { [$0] } ?? [],
                language: TextDocument.language(of: text)
            ),
            chapters: chapters,
            footnotes: word.footnoteNodes()
        )
    }

    /// Абзацы → главы: заголовки самого крупного уровня режут книгу, как у DOCX;
    /// ячейки подряд собираются в таблицу.
    static func assemble(_ paragraphs: [WordParagraph]) -> [SimpleDocument.Chapter] {
        let paragraphs = headingsBySize(paragraphs)
        let splitLevel = paragraphs.compactMap { $0.plain.isEmpty || $0.inTable ? nil : $0.level }.min()
        var chapters: [SimpleDocument.Chapter] = []
        var current: [DocumentNode] = []
        var title: String?
        var rows: [DocumentNode] = []
        var row: [DocumentNode] = []
        var cell: [[DocumentNode]] = []

        func endCell() {
            // В ячейке таблицы — строчные узлы: абзацы ячейки через перевод строки.
            var inlines: [DocumentNode] = []
            for (index, runs) in cell.enumerated() {
                if index > 0 { inlines.append(.text("\u{2028}")) }
                inlines += runs
            }
            row.append(.block(.tableCell(header: false), attrs: NodeAttributes(), children: inlines))
            cell = []
        }
        func endRow() {
            if !cell.isEmpty { endCell() }
            if !row.isEmpty { rows.append(.block(.tableRow, attrs: NodeAttributes(), children: row)) }
            row = []
        }
        func endTable() {
            endRow()
            if !rows.isEmpty { current.append(.block(.table, attrs: NodeAttributes(), children: rows)) }
            rows = []
        }

        for paragraph in paragraphs {
            switch paragraph.end {
            case .cell:
                if !paragraph.plain.isEmpty { cell.append(paragraph.runs) }
                endCell()
                continue
            case .row:
                endRow()
                continue
            case .paragraph where paragraph.inTable:
                if !paragraph.plain.isEmpty { cell.append(paragraph.runs) }
                continue
            default:
                endTable()
            }
            guard !paragraph.plain.isEmpty else { continue }
            if let level = paragraph.level {
                if level == splitLevel {
                    if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
                    current = []
                    title = paragraph.plain
                }
                current.append(.block(.heading(level: min(level, 6)), attrs: NodeAttributes(), children: paragraph.runs))
            } else {
                current.append(.block(.paragraph, attrs: NodeAttributes(style: SimpleDocument.firstLineStyle), children: paragraph.runs))
            }
        }
        endTable()
        if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
        return chapters
    }

    /// Документ без стилей заголовков (так пишут конвертеры, тот же textutil):
    /// заголовки — короткие абзацы кеглем заметно крупнее основного, как у RTF.
    /// Уровень — по убыванию кегля.
    static func headingsBySize(_ paragraphs: [WordParagraph]) -> [WordParagraph] {
        guard !paragraphs.contains(where: { $0.level != nil && !$0.plain.isEmpty }) else { return paragraphs }
        var weights: [Int: Int] = [:]
        for paragraph in paragraphs { weights[paragraph.size, default: 0] += paragraph.plain.count }
        guard let body = weights.max(by: { $0.value < $1.value })?.key else { return paragraphs }
        func isHeading(_ paragraph: WordParagraph) -> Bool {
            !paragraph.inTable && !paragraph.plain.isEmpty && paragraph.plain.count <= 120 && paragraph.size * 4 >= body * 5
        }
        let sizes = Set(paragraphs.filter(isHeading).map(\.size)).sorted(by: >)
        return paragraphs.map { paragraph in
            guard isHeading(paragraph), let rank = sizes.firstIndex(of: paragraph.size) else { return paragraph }
            var heading = paragraph
            heading.level = min(rank + 1, 6)
            return heading
        }
    }
}

/// Абзац Word: прогоны и чем он кончился.
struct WordParagraph {
    enum End { case paragraph, cell, row }
    var runs: [DocumentNode]
    var plain: String
    var end: End
    var level: Int?
    var inTable: Bool
    /// Кегль первого знака в полупунктах — для документов без стилей заголовков.
    var size: Int = 20
}

/// Разобранный поток WordDocument с таблицами: куски текста, стили, свойства.
struct WordFile {
    struct Piece {
        var cpStart: Int
        var cpEnd: Int
        /// Смещение в потоке WordDocument — уже байтовое, и для сжатых кусков.
        var fc: Int
        var compressed: Bool
    }

    struct Style {
        var sti: Int
        var name: String
        var kind: Int
        var base: Int
        var outline: Int?
        var bold: Bool?
        var italic: Bool?
        var size: Int?
    }

    struct ParagraphProperties {
        var istd: Int
        var grpprl: [UInt8]
    }

    struct CharacterProperties {
        var bold: Bool?
        var italic: Bool?
        var size: Int?
    }

    let word: [UInt8]
    let ccpText: Int
    let pieces: [Piece]
    let styles: [Int: Style]
    let papx: PropertyRuns<ParagraphProperties>
    let chpx: PropertyRuns<CharacterProperties>
    /// Сноски: знак в основном тексте (CP) → номер; текст — диапазоны CP в поддокументе сносок.
    let footnoteRefs: [Int: Int]
    let footnoteRanges: [Range<Int>]

    init(file: CompoundFile) throws {
        let word = try file.stream("WordDocument")
        guard word.count >= 0x1A2 + 8 else { throw BookError.corrupted(String(localized: "короткий заголовок Word")) }
        let ident = CompoundFile.u16(word, 0)
        let nFib = CompoundFile.u16(word, 2)
        guard ident == 0xA5EC || ident == 0xA5DC else { throw BookError.corrupted(String(localized: "не документ Word")) }
        // Word 6/95 (nFib 101–105) устроен иначе: без таблицы кусков в отдельном потоке.
        guard nFib >= 0xC0 else {
            throw BookError.unsupportedFormat(String(localized: "документ Word 6/95 слишком старый — пересохраните его в DOCX"))
        }
        let flags = CompoundFile.u16(word, 0x0A)
        if flags & 0x0100 != 0 {
            throw BookError.unsupportedFormat(String(localized: "документ Word защищён паролем"))
        }
        let tableName = flags & 0x0200 != 0 ? "1Table" : "0Table"
        let table = (try? file.stream(tableName)) ?? []
        self.word = word
        ccpText = Int(CompoundFile.u32(word, 0x4C))
        let ccpFtn = Int(CompoundFile.u32(word, 0x50))

        // Пары (смещение, длина) в таблице: номер пары из FibRgFcLcb97.
        func pair(_ index: Int) -> (fc: Int, lcb: Int) {
            let offset = 154 + index * 8
            return (Int(CompoundFile.u32(word, offset)), Int(CompoundFile.u32(word, offset + 4)))
        }

        pieces = Self.pieces(table: table, clx: pair(33), word: word, ccpText: ccpText + ccpFtn)
        styles = Self.styles(table: table, stsh: pair(1))
        papx = PropertyRuns(Self.fkps(table: table, plc: pair(13), word: word) { page, index, crun in
            let offset = Int(page[(crun + 1) * 4 + index * 13]) * 2
            guard offset > 0, offset < 511 else { return ParagraphProperties(istd: 0, grpprl: []) }
            var cb = Int(page[offset])
            var start = offset + 1
            if cb == 0 { cb = Int(page[offset + 1]) * 2; start += 1 } else { cb = cb * 2 - 1 }
            let end = min(start + cb, 511)
            guard end >= start + 2 else { return ParagraphProperties(istd: 0, grpprl: []) }
            return ParagraphProperties(istd: Int(CompoundFile.u16(page, start)), grpprl: Array(page[(start + 2)..<end]))
        })
        let styles = self.styles
        chpx = PropertyRuns(Self.fkps(table: table, plc: pair(12), word: word) { page, index, crun in
            let offset = Int(page[(crun + 1) * 4 + index]) * 2
            guard offset > 0, offset < 511 else { return CharacterProperties() }
            let end = min(offset + 1 + Int(page[offset]), 511)
            var properties = CharacterProperties()
            Sprm.each(Array(page[(offset + 1)..<end])) { sprm, operand in
                switch sprm {
                case 0x0835: properties.bold = Sprm.toggle(operand)
                case 0x0836: properties.italic = Sprm.toggle(operand)
                case 0x4A43: properties.size = Int(CompoundFile.u16(operand, 0))
                case 0x4A30:
                    // Знаковый стиль: «Strong»/«Emphasis» или стиль со своим жирным/курсивом.
                    if let style = styles[Int(CompoundFile.u16(operand, 0))] {
                        if properties.bold == nil { properties.bold = style.bold ?? (style.sti == 87 ? true : nil) }
                        if properties.italic == nil { properties.italic = style.italic ?? (style.sti == 88 ? true : nil) }
                    }
                default: break
                }
            }
            return properties
        })

        // Сноски: PlcffndRef (пара 2) — где знаки, PlcffndTxt (пара 3) — где тексты.
        var refs: [Int: Int] = [:]
        var ranges: [Range<Int>] = []
        let refPlc = pair(2), textPlc = pair(3)
        if ccpFtn > 0, refPlc.lcb >= 6, textPlc.lcb >= 8 {
            let count = (refPlc.lcb - 4) / 6
            for index in 0..<count { refs[Int(CompoundFile.u32(table, refPlc.fc + index * 4))] = index + 1 }
            let textCount = textPlc.lcb / 4 - 1
            for index in 0..<min(textCount, count) {
                let start = Int(CompoundFile.u32(table, textPlc.fc + index * 4))
                let end = Int(CompoundFile.u32(table, textPlc.fc + (index + 1) * 4))
                ranges.append((ccpText + start)..<(ccpText + max(start, min(end, ccpFtn))))
            }
        }
        footnoteRefs = refs
        footnoteRanges = ranges
    }

    // MARK: - Текст

    /// Абзацы в диапазоне CP. Поля показываются результатом, не кодом;
    /// картинки и служебные знаки пропускаются.
    func paragraphs(in range: Range<Int>, footnotes: Bool) -> [WordParagraph] {
        var result: [WordParagraph] = []
        var runs: [DocumentNode] = []
        var plain = ""
        var firstSize: Int?
        var sizeSeen = false
        var pending: [UInt16] = []
        var bold = false, italic = false
        var fields: [Bool] = [] // true — мы в коде поля
        var charCursor = 0

        func flushRun() {
            guard !pending.isEmpty else { return }
            let text = String(decoding: pending, as: UTF16.self)
            plain += text
            var node = DocumentNode.text(text)
            if italic { node = .inline(.emphasis, children: [node]) }
            if bold { node = .inline(.strong, children: [node]) }
            runs.append(node)
            pending = []
        }

        func appendUnit(_ unit: UInt16, fc: Int) {
            let properties = chpx.lookup(fc, cursor: &charCursor)
            if !sizeSeen, unit != 0x20, unit != 0x09 {
                firstSize = properties?.size
                sizeSeen = true
            }
            let newBold = properties?.bold ?? false, newItalic = properties?.italic ?? false
            if newBold != bold || newItalic != italic {
                flushRun()
                bold = newBold
                italic = newItalic
            }
            pending.append(unit)
        }

        for piece in pieces where piece.cpEnd > range.lowerBound && piece.cpStart < range.upperBound {
            let width = piece.compressed ? 1 : 2
            for cp in max(piece.cpStart, range.lowerBound)..<min(piece.cpEnd, range.upperBound) {
                let fc = piece.fc + (cp - piece.cpStart) * width
                guard fc + width <= word.count else { break }
                let unit = piece.compressed ? CP1252.unit(word[fc]) : CompoundFile.u16(word, fc)

                switch unit {
                case 0x13: fields.append(true); continue
                case 0x14: if !fields.isEmpty { fields[fields.count - 1] = false }; continue
                case 0x15: _ = fields.popLast(); continue
                default: break
                }
                if fields.contains(true) { continue }

                if footnotes, let number = footnoteRefs[cp] {
                    flushRun()
                    let mark = unit == 0x02 ? "\(number)" : String(decoding: [unit], as: UTF16.self)
                    runs.append(.inline(.footnote(id: "note-\(number)"), children: [.text(mark)]))
                    continue
                }

                switch unit {
                case 0x0D, 0x07, 0x0C:
                    flushRun()
                    let properties = papx.lookup(fc)
                    var inTable = false, rowEnd = false, outline: Int?
                    Sprm.each(properties?.grpprl ?? []) { sprm, operand in
                        switch sprm {
                        case 0x2416: inTable = operand.first == 1 || inTable
                        case 0x6649: inTable = CompoundFile.u32(operand, 0) > 0 || inTable
                        case 0x2417, 0x244C: rowEnd = operand.first == 1 || rowEnd
                        case 0x2640: outline = operand.first.map(Int.init)
                        default: break
                        }
                    }
                    let end: WordParagraph.End = unit == 0x07 ? (rowEnd ? .row : .cell) : .paragraph
                    let level = outline.map { $0 < 9 ? $0 + 1 : nil } ?? headingLevel(properties?.istd ?? 0)
                    result.append(WordParagraph(
                        runs: runs, plain: plain.trimmingCharacters(in: .whitespaces), end: end,
                        level: level, inTable: inTable || end != .paragraph,
                        size: firstSize ?? styleSize(properties?.istd ?? 0)
                    ))
                    runs = []
                    plain = ""
                    firstSize = nil
                    sizeSeen = false
                case 0x0B: appendUnit(0x2028, fc: fc)
                case 0x09, 0x20...: appendUnit(unit, fc: fc)
                case 0x1E: appendUnit(0x2011, fc: fc)
                default: break // 0x01 картинка, 0x08 рисунок, 0x05 примечание, 0x1F мягкий перенос…
                }
            }
        }
        flushRun()
        if !plain.trimmingCharacters(in: .whitespaces).isEmpty {
            result.append(WordParagraph(runs: runs, plain: plain.trimmingCharacters(in: .whitespaces), end: .paragraph, level: nil, inTable: false))
        }
        return result
    }

    /// Сноски по идентификаторам `note-N`.
    func footnoteNodes() -> [String: DocumentNode] {
        var notes: [String: DocumentNode] = [:]
        for (index, range) in footnoteRanges.enumerated() {
            let blocks = paragraphs(in: range, footnotes: false).compactMap { paragraph -> DocumentNode? in
                guard !paragraph.plain.isEmpty else { return nil }
                return .block(.paragraph, attrs: NodeAttributes(), children: paragraph.runs)
            }
            guard !blocks.isEmpty else { continue }
            notes["note-\(index + 1)"] = SimpleDocument.section(blocks)
        }
        return notes
    }

    // MARK: - Стили

    /// Уровень заголовка по стилю абзаца: встроенные «Heading 1–9» (sti 1–9),
    /// «Title», имена «Заголовок N», уровень структуры; иначе — от базового стиля.
    func headingLevel(_ istd: Int) -> Int? {
        var istd = istd
        for _ in 0..<10 {
            guard let style = styles[istd], style.kind == 1 else { return nil }
            if (1...9).contains(style.sti) { return style.sti }
            if style.sti == 62 { return 1 }
            if let outline = style.outline { return outline < 9 ? outline + 1 : nil }
            let name = style.name.lowercased()
            if name == "title" || name.hasPrefix("название") { return 1 }
            if name.hasPrefix("heading") || name.hasPrefix("заголовок") {
                return Int(name.filter(\.isNumber)).map { min(max($0, 1), 9) } ?? 1
            }
            guard style.base != 0x0FFF, style.base != istd else { return nil }
            istd = style.base
        }
        return nil
    }

    /// Кегль по стилю абзаца (с наследованием), по умолчанию — 10 пт.
    func styleSize(_ istd: Int) -> Int {
        var istd = istd
        for _ in 0..<10 {
            guard let style = styles[istd] else { break }
            if let size = style.size { return size }
            guard style.base != 0x0FFF, style.base != istd else { break }
            istd = style.base
        }
        return 20
    }

    static func styles(table: [UInt8], stsh: (fc: Int, lcb: Int)) -> [Int: Style] {
        guard stsh.lcb > 4, stsh.fc + stsh.lcb <= table.count else { return [:] }
        let end = stsh.fc + stsh.lcb
        let cbStshi = Int(CompoundFile.u16(table, stsh.fc))
        let stshi = stsh.fc + 2
        let count = Int(CompoundFile.u16(table, stshi))
        let baseSize = Int(CompoundFile.u16(table, stshi + 2))
        var styles: [Int: Style] = [:]
        var offset = stshi + cbStshi
        for istd in 0..<count {
            guard offset + 2 <= end else { break }
            let cb = Int(CompoundFile.u16(table, offset))
            offset += 2
            defer { offset += cb }
            guard cb >= baseSize + 2, offset + cb <= end else { continue }
            let sti = Int(CompoundFile.u16(table, offset) & 0x0FFF)
            let second = CompoundFile.u16(table, offset + 2)
            let kind = Int(second & 0x000F)
            let base = Int(second >> 4)
            let upxCount = Int(CompoundFile.u16(table, offset + 4) & 0x000F)
            let nameAt = offset + baseSize
            let length = Int(CompoundFile.u16(table, nameAt))
            let units = (0..<length).map { CompoundFile.u16(table, nameAt + 2 + $0 * 2) }
            var style = Style(sti: sti, name: String(decoding: units, as: UTF16.self), kind: kind, base: base)

            // UPX: у стиля абзаца — сначала свойства абзаца (istd + sprm), потом знаков.
            var upx = nameAt + 2 + (length + 1) * 2
            for index in 0..<upxCount {
                guard upx + 2 <= offset + cb else { break }
                let size = Int(CompoundFile.u16(table, upx))
                let body = upx + 2
                guard body + size <= offset + cb else { break }
                let isParagraph = kind == 1 && index == 0
                let grpprl = Array(table[(body + (isParagraph ? 2 : 0))..<(body + max(size, isParagraph ? 2 : 0))])
                Sprm.each(grpprl) { sprm, operand in
                    switch sprm {
                    case 0x2640 where isParagraph: style.outline = operand.first.map(Int.init)
                    case 0x0835 where !isParagraph: style.bold = Sprm.toggle(operand)
                    case 0x0836 where !isParagraph: style.italic = Sprm.toggle(operand)
                    case 0x4A43 where !isParagraph: style.size = Int(CompoundFile.u16(operand, 0))
                    default: break
                    }
                }
                upx = body + size + size % 2
            }
            styles[istd] = style
        }
        return styles
    }

    // MARK: - Куски и свойства

    static func pieces(table: [UInt8], clx: (fc: Int, lcb: Int), word: [UInt8], ccpText: Int) -> [Piece] {
        var offset = clx.fc
        let end = min(clx.fc + clx.lcb, table.count)
        while clx.lcb > 0, offset < end {
            switch table[offset] {
            case 0x01:
                // Prc — свойства кусков из быстрого сохранения: пропускаем.
                offset += 3 + Int(CompoundFile.u16(table, offset + 1))
            case 0x02:
                let lcb = Int(CompoundFile.u32(table, offset + 1))
                let plc = offset + 5
                let count = (lcb - 4) / 12
                guard count > 0, plc + lcb <= table.count else { return [] }
                return (0..<count).compactMap { index in
                    let start = Int(CompoundFile.u32(table, plc + index * 4))
                    let stop = Int(CompoundFile.u32(table, plc + (index + 1) * 4))
                    let raw = CompoundFile.u32(table, plc + (count + 1) * 4 + index * 8 + 2)
                    let compressed = raw & 0x4000_0000 != 0
                    let fc = Int(raw & 0x3FFF_FFFF)
                    guard stop > start else { return nil }
                    return Piece(cpStart: start, cpEnd: stop, fc: compressed ? fc / 2 : fc, compressed: compressed)
                }
            default:
                offset = end
            }
        }
        // Без CLX (редкие писатели): текст одним куском от fcMin.
        let fcMin = Int(CompoundFile.u32(word, 0x18))
        let fcMac = Int(CompoundFile.u32(word, 0x1C))
        let wide = CompoundFile.u16(word, 0x0A) & 0x1000 != 0
        let length = min(ccpText, (fcMac - fcMin) / (wide ? 2 : 1))
        guard length > 0 else { return [] }
        return [Piece(cpStart: 0, cpEnd: length, fc: fcMin, compressed: !wide)]
    }

    /// Страницы FKP (по 512 байт в WordDocument) из таблицы PlcBte: прогоны
    /// «от FC до FC — такие-то свойства».
    static func fkps<T>(
        table: [UInt8], plc: (fc: Int, lcb: Int), word: [UInt8],
        entry: ([UInt8], Int, Int) -> T
    ) -> [PropertyRuns<T>.Run] {
        guard plc.lcb >= 12, plc.fc + plc.lcb <= table.count else { return [] }
        let count = (plc.lcb - 4) / 8
        var runs: [PropertyRuns<T>.Run] = []
        for index in 0..<count {
            let pn = Int(CompoundFile.u32(table, plc.fc + (count + 1) * 4 + index * 4) & 0x3F_FFFF)
            let base = pn * 512
            guard base + 512 <= word.count else { continue }
            let page = Array(word[base..<base + 512])
            let crun = Int(page[511])
            guard crun > 0, (crun + 1) * 4 <= 511 else { continue }
            for run in 0..<crun {
                let start = Int(CompoundFile.u32(page, run * 4))
                let end = Int(CompoundFile.u32(page, (run + 1) * 4))
                guard end > start else { continue }
                runs.append(.init(start: start, end: end, value: entry(page, run, crun)))
            }
        }
        return runs
    }
}

/// Свойства по диапазонам смещений в потоке, с быстрым поиском.
struct PropertyRuns<T> {
    struct Run {
        var start: Int
        var end: Int
        var value: T
    }

    private let runs: [Run]

    init(_ runs: [Run]) { self.runs = runs.sorted { $0.start < $1.start } }

    func lookup(_ fc: Int) -> T? {
        var cursor = 0
        return lookup(fc, cursor: &cursor)
    }

    /// `cursor` — прошлая находка: текст идёт подряд, обычно она же и подходит.
    func lookup(_ fc: Int, cursor: inout Int) -> T? {
        if runs.indices.contains(cursor), runs[cursor].start <= fc, fc < runs[cursor].end { return runs[cursor].value }
        var low = 0, high = runs.count
        while low < high {
            let middle = (low + high) / 2
            if runs[middle].start <= fc { low = middle + 1 } else { high = middle }
        }
        let index = low - 1
        guard runs.indices.contains(index), fc < runs[index].end else { return nil }
        cursor = index
        return runs[index].value
    }
}

/// Список свойств Word (grpprl): код sprm и операнд, длина — из кода.
enum Sprm {
    static func each(_ grpprl: [UInt8], _ body: (UInt16, [UInt8]) -> Void) {
        var offset = 0
        while offset + 2 <= grpprl.count {
            let sprm = CompoundFile.u16(grpprl, offset)
            offset += 2
            let size: Int
            switch sprm >> 13 {
            case 0, 1: size = 1
            case 2, 4, 5: size = 2
            case 3: size = 4
            case 7: size = 3
            default:
                guard offset < grpprl.count else { return }
                if sprm == 0xD608 || sprm == 0xD606 {
                    // sprmTDefTable: длина — двухбайтовая и на единицу больше.
                    size = 2 + max(Int(CompoundFile.u16(grpprl, offset)) - 1, 0)
                } else if sprm == 0xC615, grpprl[offset] == 255 {
                    return // sprmPChgTabs с длинным форматом — дальше не разобрать
                } else {
                    size = 1 + Int(grpprl[offset])
                }
            }
            guard offset + size <= grpprl.count else { return }
            body(sprm, Array(grpprl[offset..<offset + size]))
            offset += size
        }
    }

    /// Переключатель знака: 0 — выкл, 1 — вкл, 0x80 — как у стиля, 0x81 — наоборот.
    static func toggle(_ operand: [UInt8]) -> Bool? {
        switch operand.first {
        case 0: false
        case 1, 0x81: true
        default: nil
        }
    }
}

/// Сжатые куски Word — cp1252; 0x80–0x9F отличаются от Latin-1.
enum CP1252 {
    private static let high: [UInt16] = [
        0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F,
        0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178,
    ]

    static func unit(_ byte: UInt8) -> UInt16 {
        (0x80...0x9F).contains(byte) ? high[Int(byte) - 0x80] : UInt16(byte)
    }
}

/// Сводка OLE (`\u{5}SummaryInformation`): название и автор.
struct SummaryInformation {
    var title: String?
    var author: String?

    init(_ bytes: [UInt8]) {
        guard bytes.count >= 48, CompoundFile.u16(bytes, 0) == 0xFFFE else { return }
        let section = Int(CompoundFile.u32(bytes, 44))
        let count = Int(CompoundFile.u32(bytes, section + 4))
        guard section > 0, count < 1000 else { return }
        var offsets: [UInt32: Int] = [:]
        for index in 0..<count {
            let id = CompoundFile.u32(bytes, section + 8 + index * 8)
            offsets[id] = section + Int(CompoundFile.u32(bytes, section + 12 + index * 8))
        }
        // Кодовая страница строк — свойство 1 (VT_I2).
        var codepage = 1252
        if let offset = offsets[1], CompoundFile.u32(bytes, offset) == 2 { codepage = Int(Int16(bitPattern: CompoundFile.u16(bytes, offset + 4))) }
        if codepage < 0 { codepage += 65536 }

        func string(_ id: UInt32) -> String? {
            guard let offset = offsets[id] else { return nil }
            let type = CompoundFile.u32(bytes, offset)
            let length = Int(CompoundFile.u32(bytes, offset + 4))
            let start = offset + 8
            var text: String?
            switch type {
            case 30 where length > 0 && start + length <= bytes.count:
                let raw = Data(bytes[start..<start + length])
                if codepage == 1200 {
                    text = String(data: raw, encoding: .utf16LittleEndian)
                } else if codepage == 65001 {
                    text = String(data: raw, encoding: .utf8)
                } else {
                    let cf = CFStringConvertWindowsCodepageToEncoding(UInt32(codepage))
                    let encoding = cf == kCFStringEncodingInvalidId ? String.Encoding.windowsCP1252 : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                    text = String(data: raw, encoding: encoding)
                }
            case 31 where length > 0 && start + length * 2 <= bytes.count:
                text = String(decoding: (0..<length).map { CompoundFile.u16(bytes, start + $0 * 2) }, as: UTF16.self)
            default: return nil
            }
            let trimmed = text?.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        title = string(2)
        author = string(4)
    }
}
