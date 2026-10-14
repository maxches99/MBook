import CoreGraphics
import Foundation

/// Страницы PDF → книга для вёрстки (ADR-109). Чистая функция под тестами, без PDFKit:
/// на входе строки с кеглем, жирностью и рамками, на выходе главы из абзацев.
///
/// 1. Колонтитулы и номера страниц: строки в верхней и нижней полосе (8 % высоты), чей
///    текст без цифр повторяется на разных страницах, и одиночные номера.
/// 2. Сноски: мелкий кегль внизу страницы, строка начинается знаком («1», «*», «¹»);
///    в тексте — такой же знак мелким кеглем после слова.
/// 3. Колонки и порядок чтения: просвет посередине страницы, строка через обе колонки
///    (заголовок) читается раньше того, что ниже.
/// 4. Абзацы: просвет больше строки, красная строка, короткая строка на знаке конца.
///    Абзац переходит через колонку и страницу, если строка дошла до края и следующая —
///    без отступа.
/// 5. Переносы: «ули-» + «це» → «улице» по частоте форм в самой книге (`HyphenJoiner`).
/// 6. Заголовки: кегль от 1,15 основного (уровни по размеру) или отдельная жирная
///    короткая строка; главы — по самому крупному уровню, который встречается хотя бы
///    дважды, или по оглавлению PDF.
/// 7. Картинки — областью страницы на своём месте в порядке чтения.
public enum ReflowAssembler {
    public struct OutlineEntry: Sendable, Equatable {
        public var title: String
        public var page: Int

        public init(title: String, page: Int) {
            self.title = title
            self.page = page
        }
    }

    /// Глава длиннее — режется на части по абзацам: одна глава на мегабайт верстается медленно.
    static let longChapter = 60_000
    static let partLength = 30_000

    // MARK: - Внутреннее

    struct Item {
        enum Kind {
            case line(ReflowLine)
            case image(CGRect)
        }

        var page: Int
        var kind: Kind
        /// Рамка в долях страницы.
        var minX: Double
        var maxX: Double
        var top: Double
        var bottom: Double
        /// Пункты: кегль и высота строки.
        var size: Double
        var heightPoints: Double
        var widthPoints: Double
        var columnLeft = 0.0
        var columnRight = 1.0

        var midY: Double { (top + bottom) / 2 }
        var height: Double { bottom - top }
        var line: ReflowLine? { if case let .line(line) = kind { line } else { nil } }
    }

    struct Note {
        var marker: String
        var spans: [ReflowBook.Span]
    }

    enum Role: Equatable {
        case body
        case heading(Int)
    }

    static let terminators: Set<Character> = [".", "!", "?", "…", ":", "»", "\"", "”", ";"]

    // MARK: - Сборка

    public static func assemble(_ pages: [ReflowPage], outline: [OutlineEntry] = []) -> ReflowBook {
        let body = bodySize(pages)
        let removed = runningLines(pages)
        var notesByPage: [Int: [Note]] = [:]
        var pageItems: [[Item]] = []
        var allTexts: [String] = []
        for page in pages {
            var lines: [ReflowLine] = []
            for (index, line) in page.lines.enumerated() where !removed.contains(LineID(page: page.index, line: index)) {
                if line.text.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                lines.append(line)
                allTexts.append(line.text)
            }
            let (bodyLines, notes) = splitNotes(lines, page: page, body: body)
            if !notes.isEmpty { notesByPage[page.index] = notes }
            pageItems.append(order(items(bodyLines, images: page.images, page: page)))
        }
        let frequencies = TextRewriting.frequencies(allTexts)
        let levels = headingLevels(pages, body: body)
        let usesIndent = documentUsesIndent(pageItems, body: body)

        var builder = BlockBuilder(body: body, levels: levels, usesIndent: usesIndent, frequencies: frequencies)
        for (index, items) in pageItems.enumerated() {
            let page = pages[index]
            builder.pending.append(ReflowBook.pageAnchor(page.index))
            if items.isEmpty, page.isBlank {
                // Скан без распознанного текста — страница целиком картинкой.
                builder.image(page: page.index, rect: CGRect(origin: .zero, size: page.size))
                continue
            }
            for item in items { builder.add(item, notes: notesByPage[page.index] ?? []) }
        }
        builder.finish()

        var notes: [String: [ReflowBook.Span]] = [:]
        for (page, list) in notesByPage {
            for note in list { notes[noteID(page: page, marker: note.marker)] = note.spans }
        }
        let chapters = split(builder.blocks, outline: outline)
        return ReflowBook(pageCount: pages.count, chapters: chapters, notes: notes)
    }

    static func noteID(page: Int, marker: String) -> String { "pdfnote-\(page)-\(marker)" }

    // MARK: - Кегль

    static func rounded(_ size: Double) -> Double { (size * 2).rounded() / 2 }

    static func bodySize(_ pages: [ReflowPage]) -> Double {
        var weights: [Double: Int] = [:]
        for page in pages {
            for line in page.lines {
                for run in line.runs { weights[rounded(run.size), default: 0] += run.text.count }
            }
        }
        return weights.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key ?? 10
    }

    /// Кегли заголовков (от 1,15 основного) → уровень: самый крупный — 1.
    static func headingLevels(_ pages: [ReflowPage], body: Double) -> [Double: Int] {
        var sizes: Set<Double> = []
        for page in pages {
            for line in page.lines where line.size >= body * 1.15 && line.text.contains(where: \.isLetter) {
                sizes.insert(rounded(line.size))
            }
        }
        var result: [Double: Int] = [:]
        for (index, size) in sizes.sorted(by: >).enumerated() { result[size] = min(index + 1, 3) }
        return result
    }

    // MARK: - Колонтитулы

    struct LineID: Hashable {
        var page: Int
        var line: Int
    }

    static let pageNumber = try! NSRegularExpression(
        pattern: #"^[\s\-–—·.]*((стр|с|page|p)\.?\s*)?(\d{1,4}|[ivxlcdm]{1,7})(\s*(/|из|of)\s*\d{1,4})?[\s\-–—·.]*$"#,
        options: [.caseInsensitive]
    )

    static func isPageNumber(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && pageNumber.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) != nil
    }

    static func runningKey(_ text: String) -> String {
        text.lowercased().filter { !$0.isNumber }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func runningLines(_ pages: [ReflowPage]) -> Set<LineID> {
        var counts: [String: Set<Int>] = [:]
        var candidates: [(LineID, String, Bool)] = []
        for page in pages where page.size.height > 0 {
            let band = page.size.height * 0.08
            for (index, line) in page.lines.enumerated() {
                let inBand = line.rect.minY < band || line.rect.maxY > page.size.height - band
                guard inBand else { continue }
                let key = runningKey(line.text)
                candidates.append((LineID(page: page.index, line: index), key, isPageNumber(line.text)))
                if !key.isEmpty { counts[key, default: []].insert(page.index) }
            }
        }
        let threshold = pages.count <= 6 ? 2 : 3
        var result: Set<LineID> = []
        for (id, key, number) in candidates where number || (!key.isEmpty && (counts[key]?.count ?? 0) >= threshold) {
            result.insert(id)
        }
        return result
    }

    // MARK: - Сноски

    static let markerPattern = try! NSRegularExpression(pattern: #"^\s*(\d{1,3}|\*{1,3}|†|‡|[¹²³⁴⁵⁶⁷⁸⁹⁰]+)[\s\).]"#)

    static func noteMarker(_ line: ReflowLine, body: Double) -> String? {
        // Знак отдельным мелким куском: «1» кеглем 5 перед текстом кеглем 8.
        if let first = line.runs.first(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }),
           line.runs.count > 1, first.size < line.size * 0.85 {
            let marker = first.text.trimmingCharacters(in: .whitespaces)
            if isMarker(marker) { return normalizedMarker(marker) }
        }
        let text = line.text
        guard let match = markerPattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return normalizedMarker(String(text[range]))
    }

    static func isMarker(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 3 else { return false }
        return text.allSatisfy { $0.isNumber || "*†‡".contains($0) || "¹²³⁴⁵⁶⁷⁸⁹⁰".contains($0) }
    }

    static func normalizedMarker(_ marker: String) -> String {
        let superscripts: [Character: Character] = ["¹": "1", "²": "2", "³": "3", "⁴": "4", "⁵": "5", "⁶": "6", "⁷": "7", "⁸": "8", "⁹": "9", "⁰": "0"]
        return String(marker.map { superscripts[$0] ?? $0 })
    }

    /// Разделители срезаются только в начале: точка в конце сноски — её собственная.
    private static func trimmedLeading(_ text: String, _ separators: CharacterSet) -> String {
        let scalars = text.unicodeScalars.drop(while: { separators.contains($0) })
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    /// Текст сноски без знака в начале.
    static func textAfterMarker(_ line: ReflowLine) -> String {
        let separators = CharacterSet(charactersIn: " .)\t")
        if let first = line.runs.firstIndex(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }),
           line.runs.count > first + 1, isMarker(line.runs[first].text.trimmingCharacters(in: .whitespaces)) {
            return trimmedLeading(line.runs[(first + 1)...].map(\.text).joined(), separators)
        }
        let text = line.text
        guard let match = markerPattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              let range = Range(match.range, in: text) else { return text.trimmingCharacters(in: .whitespaces) }
        return trimmedLeading(String(text[range.upperBound...]), separators)
    }

    /// Строки страницы → основной текст и сноски внизу.
    static func splitNotes(_ lines: [ReflowLine], page: ReflowPage, body: Double) -> ([ReflowLine], [Note]) {
        guard page.size.height > 0 else { return (lines, []) }
        let sorted = lines.enumerated().sorted { $0.element.rect.minY < $1.element.rect.minY }
        guard let firstNote = sorted.first(where: { _, line in
            line.rect.minY > page.size.height * 0.5 && line.size <= body * 0.88 && noteMarker(line, body: body) != nil
        }) else { return (lines, []) }
        // Выше сносок должен быть обычный текст — иначе это страница мелким кеглем.
        let hasBodyAbove = sorted.contains { $0.element.rect.minY < firstNote.element.rect.minY && $0.element.size > body * 0.88 }
        guard hasBodyAbove else { return (lines, []) }
        var noteIndices: Set<Int> = []
        var notes: [Note] = []
        for (index, line) in sorted where line.rect.minY >= firstNote.element.rect.minY && line.size <= body * 0.88 {
            noteIndices.insert(index)
            var text = line.text.trimmingCharacters(in: .whitespaces)
            if let marker = noteMarker(line, body: body) {
                text = textAfterMarker(line)
                notes.append(Note(marker: marker, spans: [ReflowBook.Span(text: text)]))
            } else if !notes.isEmpty {
                // Продолжение сноски: перенос слова или пробел.
                var last = notes[notes.count - 1].spans[0].text
                last = joinText(last, text, joinsNext: false, frequencies: [:])
                notes[notes.count - 1].spans[0].text = last
            }
        }
        return (lines.enumerated().filter { !noteIndices.contains($0.offset) }.map(\.element), notes)
    }

    // MARK: - Порядок чтения

    static func items(_ lines: [ReflowLine], images: [CGRect], page: ReflowPage) -> [Item] {
        let width = max(page.size.width, 1)
        let height = max(page.size.height, 1)
        var result: [Item] = lines.map { line in
            Item(page: page.index, kind: .line(line), minX: line.rect.minX / width, maxX: line.rect.maxX / width,
                 top: line.rect.minY / height, bottom: line.rect.maxY / height, size: line.size,
                 heightPoints: line.rect.height, widthPoints: line.rect.width)
        }
        let pageArea = width * height
        for rect in images {
            let clipped = rect.intersection(CGRect(origin: .zero, size: page.size))
            guard !clipped.isNull, clipped.width * clipped.height >= pageArea * 0.015 else { continue }
            // Фон под текстом (подложка страницы) — не картинка.
            if clipped.width * clipped.height > pageArea * 0.8, !lines.isEmpty { continue }
            result.append(Item(page: page.index, kind: .image(clipped), minX: clipped.minX / width, maxX: clipped.maxX / width,
                               top: clipped.minY / height, bottom: clipped.maxY / height, size: 0,
                               heightPoints: clipped.height, widthPoints: clipped.width))
        }
        return result
    }

    static func order(_ items: [Item]) -> [Item] {
        guard !items.isEmpty else { return [] }
        var ordered: [Item]
        if let gutter = gutter(of: items) {
            ordered = []
            var left: [Item] = []
            var right: [Item] = []
            func flush() {
                ordered += rows(left) + rows(right)
                left = []
                right = []
            }
            for item in rows(items) {
                if item.minX < gutter, item.maxX > gutter {
                    flush()
                    var copy = item
                    copy.columnLeft = 0
                    copy.columnRight = 1
                    ordered.append(copy)
                } else if item.maxX <= gutter {
                    left.append(item)
                } else {
                    right.append(item)
                }
            }
            flush()
            // Края колонок — по всем строкам колонки страницы.
            ordered = withColumnEdges(ordered, gutter: gutter)
        } else {
            ordered = withColumnEdges(rows(items), gutter: nil)
        }
        return ordered
    }

    static func withColumnEdges(_ items: [Item], gutter: Double?) -> [Item] {
        func edges(_ lines: [Item]) -> (Double, Double) {
            let texts = lines.filter { $0.line != nil }
            guard !texts.isEmpty else { return (0, 1) }
            let lefts = texts.map(\.minX).sorted()
            let rights = texts.map(\.maxX).sorted()
            return (lefts[min(lefts.count - 1, lefts.count / 10)], rights[min(rights.count - 1, rights.count * 9 / 10)])
        }
        guard let gutter else {
            let (left, right) = edges(items)
            return items.map { var copy = $0; copy.columnLeft = left; copy.columnRight = right; return copy }
        }
        let leftColumn = items.filter { $0.maxX <= gutter }
        let rightColumn = items.filter { $0.minX >= gutter }
        let (l1, r1) = edges(leftColumn)
        let (l2, r2) = edges(rightColumn)
        let (l0, r0) = edges(items)
        return items.map { item in
            var copy = item
            if item.maxX <= gutter {
                copy.columnLeft = l1
                copy.columnRight = r1
            } else if item.minX >= gutter {
                copy.columnLeft = l2
                copy.columnRight = r2
            } else {
                copy.columnLeft = l0
                copy.columnRight = r0
            }
            return copy
        }
    }

    static func rows(_ items: [Item]) -> [Item] {
        let sorted = items.sorted { $0.midY != $1.midY ? $0.midY < $1.midY : $0.minX < $1.minX }
        var result: [Item] = []
        var row: [Item] = []
        for item in sorted {
            if let first = row.first, abs(item.midY - first.midY) > 0.5 * min(item.height, first.height) {
                result += row.sorted { $0.minX < $1.minX }
                row = []
            }
            row.append(item)
        }
        return result + row.sorted { $0.minX < $1.minX }
    }

    static func gutter(of items: [Item]) -> Double? {
        let lines = items.filter { $0.line != nil }
        guard lines.count >= 6 else { return nil }
        var best: (x: Double, crossing: Int)?
        var x = 0.3
        while x <= 0.7 {
            let crossing = lines.filter { $0.minX < x && $0.maxX > x }.count
            if best == nil || crossing < best!.crossing { best = (x, crossing) }
            x += 0.01
        }
        guard let best else { return nil }
        let left = lines.filter { $0.maxX <= best.x }.count
        let right = lines.filter { $0.minX >= best.x }.count
        guard left >= 3, right >= 3, Double(best.crossing) <= 0.2 * Double(lines.count) else { return nil }
        return best.x
    }

    /// Абзацы книги начинаются красной строкой: тогда строка без отступа на новой
    /// странице — продолжение абзаца, даже после точки.
    static func documentUsesIndent(_ pages: [[Item]], body: Double) -> Bool {
        var indented = 0
        var total = 0
        for items in pages {
            for item in items {
                guard item.line != nil, abs(item.size - body) < 0.6 else { continue }
                total += 1
                let indent = (item.minX - item.columnLeft) * (item.widthPoints / max(item.maxX - item.minX, 0.0001))
                if indent > body * 0.8, indent < body * 6 { indented += 1 }
            }
        }
        return total > 0 && Double(indented) / Double(total) >= 0.03
    }

    // MARK: - Текст строк

    /// Стык двух строк абзаца: что остаётся от левой и что ставится между ними —
    /// перенос слова (дефис уходит), мягкий перенос, OCR-склейка или пробел.
    static func junction(_ left: String, _ right: String, joinsNext: Bool, frequencies: [String: Int]) -> (left: String, separator: String) {
        var left = left
        while left.last == " " || left.last == "\t" { left.removeLast() }
        let right = right.drop { $0 == " " || $0 == "\t" }
        if left.isEmpty || joinsNext { return (left, "") }
        if left.last == "\u{00AD}" { return (String(left.dropLast()), "") }
        if left.last == "-", left.dropLast().last?.isLetter == true, right.first?.isLetter == true {
            if HyphenJoiner.joins(left: String(left.dropLast()), right: String(right), frequencies: frequencies) {
                return (String(left.dropLast()), "")
            }
            return (left, "")
        }
        return (left, " ")
    }

    static func joinText(_ left: String, _ right: String, joinsNext: Bool, frequencies: [String: Int]) -> String {
        let (head, separator) = junction(left, right, joinsNext: joinsNext, frequencies: frequencies)
        return head + separator + right.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Блоки

    struct BlockBuilder {
        let body: Double
        let levels: [Double: Int]
        let usesIndent: Bool
        let frequencies: [String: Int]
        var blocks: [ReflowBook.Block] = []
        var pending: [String] = []
        private var spans: [ReflowBook.Span] = []
        private var role: Role?
        private var previous: Item?

        init(body: Double, levels: [Double: Int], usesIndent: Bool, frequencies: [String: Int]) {
            self.body = body
            self.levels = levels
            self.usesIndent = usesIndent
            self.frequencies = frequencies
        }

        mutating func flush() {
            defer {
                spans = []
                role = nil
            }
            guard let role, spans.contains(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty || $0.note != nil }) else {
                // Пустой абзац: якоря страниц переходят к следующему.
                pending = spans.compactMap(\.anchor) + pending
                return
            }
            switch role {
            case .body: blocks.append(.paragraph(spans))
            case let .heading(level): blocks.append(.heading(level: level, spans: spans))
            }
        }

        mutating func image(page: Int, rect: CGRect) {
            flush()
            blocks.append(.image(page: page, x: rect.minX, y: rect.minY, width: rect.width, height: rect.height, anchors: pending))
            pending = []
            previous = nil
        }

        mutating func finish() {
            flush()
            guard !pending.isEmpty else { return }
            // Хвостовые пустые страницы — якорями в последний абзац.
            if case var .paragraph(last)? = blocks.last {
                last += pending.map { ReflowBook.Span(text: "", anchor: $0) }
                blocks[blocks.count - 1] = .paragraph(last)
            } else {
                blocks.append(.paragraph(pending.map { ReflowBook.Span(text: "", anchor: $0) }))
            }
            pending = []
        }

        func lineRole(_ item: Item, line: ReflowLine) -> Role {
            if let level = levels[ReflowAssembler.rounded(line.size)], line.size >= body * 1.15 { return .heading(level) }
            // Отдельная жирная короткая строка основным кеглем — заголовок нижнего уровня.
            if line.isBold, abs(line.size - body) < body * 0.15 {
                let width = item.maxX - item.minX
                let column = max(item.columnRight - item.columnLeft, 0.01)
                let text = line.text.trimmingCharacters(in: .whitespaces)
                let isolated = previous.map { $0.page != item.page || (item.top - $0.bottom) > 0.5 * item.height } ?? true
                if width < column * 0.7, text.last != ".", text.count <= 90, isolated {
                    return .heading(min((levels.values.max() ?? 0) + 1, 4))
                }
            }
            return .body
        }

        /// Начинает ли строка новый абзац после предыдущей.
        func startsParagraph(_ item: Item, after prev: Item) -> Bool {
            guard let line = item.line, let prevLine = prev.line else { return true }
            let points = item.widthPoints / max(item.maxX - item.minX, 0.0001)
            let size = max(line.size, 1)
            let indent = (item.minX - item.columnLeft) * points
            let prevIndent = (prev.minX - prev.columnLeft) * points
            let prevGap = (prev.columnRight - prev.maxX) * points
            let prevText = prevLine.text.trimmingCharacters(in: .whitespaces)
            let endsSentence = prevText.last.map { ReflowAssembler.terminators.contains($0) } ?? false
            let sameFlow = item.page == prev.page && item.top >= prev.top - 0.5 * prev.height && abs(item.columnLeft - prev.columnLeft) < 0.05
            if sameFlow {
                let gap = (item.top - prev.bottom) * (item.heightPoints / max(item.height, 0.0001))
                if gap > 0.8 * max(prev.heightPoints, item.heightPoints) { return true }
                if indent > 0.8 * size, indent > prevIndent + 0.5 * size { return true }
                if prevGap > 2.5 * size, endsSentence { return true }
                if prevGap > 0.3 * (prev.columnRight - prev.columnLeft) * points { return true }
                return false
            }
            // Через колонку или страницу.
            if prevGap > 2.5 * size { return true }
            if indent > 0.8 * size { return true }
            if endsSentence, !usesIndent { return true }
            return false
        }

        mutating func add(_ item: Item, notes: [Note]) {
            guard let line = item.line else {
                if case let .image(rect) = item.kind {
                    flush()
                    blocks.append(.image(page: item.page, x: rect.minX, y: rect.minY, width: rect.width, height: rect.height, anchors: pending))
                    pending = []
                    previous = nil
                }
                return
            }
            let newRole = lineRole(item, line: line)
            var continues = false
            if let prev = previous, let role {
                switch (role, newRole) {
                case (.body, .body):
                    continues = !startsParagraph(item, after: prev)
                case let (.heading(a), .heading(b)) where a == b:
                    let gap = (item.top - prev.bottom) * (item.heightPoints / max(item.height, 0.0001))
                    continues = item.page == prev.page && gap < 0.9 * item.heightPoints
                default:
                    continues = false
                }
            }
            if !continues { flush() }
            role = newRole
            var lineSpans = pending.map { ReflowBook.Span(text: "", anchor: $0) }
            pending = []
            lineSpans += Self.spans(of: line, notes: notes, page: item.page)
            if continues, let prevLine = previous?.line {
                appendJoined(lineSpans, joinsNext: prevLine.joinsNext)
            } else {
                // Начало абзаца — без ведущих пробелов.
                if let first = lineSpans.firstIndex(where: { $0.anchor == nil }) {
                    lineSpans[first].text = String(lineSpans[first].text.drop { $0 == " " || $0 == "\t" })
                }
                spans += lineSpans
            }
            previous = item
        }

        /// Строка к абзацу: перенос, пробел или OCR-склейка — по тексту на стыке.
        private mutating func appendJoined(_ next: [ReflowBook.Span], joinsNext: Bool) {
            guard let lastText = spans.lastIndex(where: { $0.anchor == nil && $0.note == nil }),
                  let firstText = next.firstIndex(where: { $0.anchor == nil && $0.note == nil }) else {
                spans += next
                return
            }
            let (head, separator) = ReflowAssembler.junction(spans[lastText].text, next[firstText].text,
                                                              joinsNext: joinsNext, frequencies: frequencies)
            spans[lastText].text = head + separator
            var rest = next
            rest[firstText].text = String(rest[firstText].text.drop { $0 == " " || $0 == "\t" })
            spans += rest
        }

        /// Куски строки: жирный и курсив, знаки сносок мелким кеглем после слова.
        static func spans(of line: ReflowLine, notes: [Note], page: Int) -> [ReflowBook.Span] {
            let size = line.size
            var result: [ReflowBook.Span] = []
            for (index, run) in line.runs.enumerated() {
                let marker = ReflowAssembler.normalizedMarker(run.text.trimmingCharacters(in: .whitespaces))
                let afterWord = index > 0 && line.runs[index - 1].text.last.map { !$0.isWhitespace } == true
                if run.size < size * 0.85, afterWord, ReflowAssembler.isMarker(marker), notes.contains(where: { $0.marker == marker }) {
                    result.append(ReflowBook.Span(text: marker, note: ReflowAssembler.noteID(page: page, marker: marker)))
                    continue
                }
                if let last = result.last, last.anchor == nil, last.note == nil, last.bold == run.bold, last.italic == run.italic {
                    result[result.count - 1].text += run.text
                } else {
                    result.append(ReflowBook.Span(text: run.text, bold: run.bold, italic: run.italic))
                }
            }
            // Знак сноски тем же кеглем, но в виде надстрочной цифры: «слово¹».
            if notes.contains(where: { _ in true }) {
                result = result.flatMap { span -> [ReflowBook.Span] in
                    guard span.note == nil, span.anchor == nil else { return [span] }
                    return splitSuperscripts(span, notes: notes, page: page)
                }
            }
            return result
        }

        static func splitSuperscripts(_ span: ReflowBook.Span, notes: [Note], page: Int) -> [ReflowBook.Span] {
            let supers: Set<Character> = ["¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹", "⁰"]
            guard span.text.contains(where: { supers.contains($0) }) else { return [span] }
            var result: [ReflowBook.Span] = []
            var buffer = ""
            var marker = ""
            func flushMarker() {
                guard !marker.isEmpty else { return }
                let normal = ReflowAssembler.normalizedMarker(marker)
                if notes.contains(where: { $0.marker == normal }) {
                    if !buffer.isEmpty { result.append(ReflowBook.Span(text: buffer, bold: span.bold, italic: span.italic)) }
                    buffer = ""
                    result.append(ReflowBook.Span(text: normal, note: ReflowAssembler.noteID(page: page, marker: normal)))
                } else {
                    buffer += marker
                }
                marker = ""
            }
            for character in span.text {
                if supers.contains(character) {
                    marker.append(character)
                } else {
                    flushMarker()
                    buffer.append(character)
                }
            }
            flushMarker()
            if !buffer.isEmpty { result.append(ReflowBook.Span(text: buffer, bold: span.bold, italic: span.italic)) }
            return result
        }
    }

    // MARK: - Главы

    static func split(_ blocks: [ReflowBook.Block], outline: [OutlineEntry]) -> [ReflowBook.Chapter] {
        guard !blocks.isEmpty else { return [ReflowBook.Chapter(title: String(localized: "Текст"), blocks: [])] }
        var starts: [(index: Int, title: String)] = []
        if outline.count >= 2 {
            // По оглавлению PDF: глава — с первого блока, который начинается на её странице.
            var anchorBlock: [Int: Int] = [:]
            for (index, block) in blocks.enumerated() {
                for anchor in anchors(of: block, leadingOnly: true) {
                    if let page = ReflowBook.page(ofAnchor: anchor), anchorBlock[page] == nil { anchorBlock[page] = index }
                }
            }
            var used: Set<Int> = []
            for entry in outline {
                let page = anchorBlock.keys.filter { $0 >= entry.page }.min()
                guard let page, let index = anchorBlock[page], !used.contains(index) else { continue }
                used.insert(index)
                starts.append((index, entry.title))
            }
            starts.sort { $0.index < $1.index }
        } else {
            var counts: [Int: Int] = [:]
            for block in blocks { if case let .heading(level, _) = block { counts[level, default: 0] += 1 } }
            if let level = counts.keys.sorted().first(where: { counts[$0]! >= 2 }) {
                for (index, block) in blocks.enumerated() {
                    if case let .heading(headingLevel, spans) = block, headingLevel <= level {
                        starts.append((index, spans.map(\.text).joined().trimmingCharacters(in: .whitespaces)))
                    }
                }
            }
        }
        var chapters: [ReflowBook.Chapter] = []
        func title(forPageOf blocks: ArraySlice<ReflowBook.Block>) -> String {
            for block in blocks {
                if let page = anchors(of: block, leadingOnly: false).compactMap(ReflowBook.page(ofAnchor:)).first {
                    return String(localized: "Страница \(page + 1)")
                }
            }
            return String(localized: "Начало")
        }
        if starts.isEmpty || starts[0].index > 0 {
            let end = starts.first?.index ?? blocks.count
            chapters += parts(Array(blocks[0..<end]), title: nil, titleFor: title(forPageOf:))
        }
        for (position, start) in starts.enumerated() {
            let end = position + 1 < starts.count ? starts[position + 1].index : blocks.count
            chapters += parts(Array(blocks[start.index..<end]), title: start.title, titleFor: title(forPageOf:))
        }
        return chapters
    }

    /// Длинная глава — частями по абзацам; без своего названия каждая часть — по странице.
    static func parts(_ blocks: [ReflowBook.Block], title: String?,
                      titleFor: (ArraySlice<ReflowBook.Block>) -> String) -> [ReflowBook.Chapter] {
        let total = blocks.reduce(0) { $0 + $1.text.count }
        let limit = title == nil ? partLength : longChapter
        guard total > limit else { return [ReflowBook.Chapter(title: title ?? titleFor(blocks[...]), blocks: blocks)] }
        var result: [ReflowBook.Chapter] = []
        var current: [ReflowBook.Block] = []
        var length = 0
        for block in blocks {
            current.append(block)
            length += block.text.count
            if length >= partLength {
                result.append(ReflowBook.Chapter(title: title ?? titleFor(current[...]), blocks: current, listed: title == nil || result.isEmpty))
                current = []
                length = 0
            }
        }
        if !current.isEmpty {
            result.append(ReflowBook.Chapter(title: title ?? titleFor(current[...]), blocks: current, listed: title == nil || result.isEmpty))
        }
        return result
    }

    static func anchors(of block: ReflowBook.Block, leadingOnly: Bool) -> [String] {
        switch block {
        case let .paragraph(spans), let .heading(_, spans):
            var result: [String] = []
            for span in spans {
                if let anchor = span.anchor { result.append(anchor); continue }
                if leadingOnly, !span.text.trimmingCharacters(in: .whitespaces).isEmpty { break }
            }
            return result
        case let .image(_, _, _, _, _, anchors):
            return anchors
        }
    }
}
