import CoreGraphics
import CoreText
import Foundation

/// Типографская вёрстка (ADR-105): строки абзацев, выключенных по формату, выбирает
/// Кнут — Пласс, а не жадный CoreText. Кадр страницы по-прежнему строит
/// `CTFramesetter` — с отступами, буквицей, картинками, интерлиньяжем, — но из
/// «строки кадра»: копии строки главы той же длины, где
///
/// - пробел (или мягкий перенос) в месте выбранного разрыва заменён на U+2028 — CoreText
///   обязан перенести строку здесь и выключает её по формату, как обычную;
/// - у строки, которую алгоритм растянул или сжал, межбуквенный интервал изменён на доли
///   процента (`kern`), а глифы чуть расширены или сужены (шрифт с матрицей) — как font
///   expansion в pdfTeX; остаток растяжения CoreText раздаёт пробелам;
/// - у сжатой строки пробелы уже (шрифт с узким пробелом) — иначе CoreText её не
///   вместит и разорвёт раньше.
///
/// Смещения у копии те же, что у строки главы: всё, что работает с позициями (выделение,
/// поиск, якоря, сноски, подсказки над словами), ничего не замечает. Текст для читателя
/// берётся из `TypesetChapter.attributed`, а не из копии.
struct TypographicLayout {
    /// Расширение глифов: до ±1 % шагами по 0,5 % — шрифтов-вариантов немного, а глаз
    /// разницы в форме буквы не видит.
    static let expansionLimit: CGFloat = 0.02
    static let expansionStep: CGFloat = 0.005
    /// Межбуквенный интервал (`kern` на буквах) отдан расширению глифов: с `kern` на каждой
    /// букве типсеттер главы строится в 4–5 раз дольше (TrackRuns), а бюджет вёрстки главы
    /// (ARCHITECTURE §4.6) этого не выдерживает. `kern` остался только под дефис переноса;
    /// пробелы сжатых строк сужаются шрифтом.
    static let trackingLimit: CGFloat = 0
    /// Запас по ширине, чтобы погрешность измерения не заставила CoreText разорвать
    /// строку раньше: остаток он всё равно раздаст пробелам при выключке.
    static let safety: CGFloat = 0.5
    /// Пробел: растяжение и сжатие в долях ширины — как у TeX (1/2 и 1/3).
    static let spaceStretch: CGFloat = 0.5
    static let spaceShrink: CGFloat = 1.0 / 3
    /// Штраф за перенос по слогам.
    static let hyphenPenalty: CGFloat = 50
    /// Допуски проходов: без переносов, с переносами, аварийный.
    static let pretolerance: CGFloat = 100
    static let tolerance: CGFloat = 400

    let chapter: TypesetChapter
    let width: CGFloat

    /// Что получилось с главой — для замеров `mbook-dump --typography`.
    struct Report: Sendable {
        var paragraphs = 0
        /// Абзацы, разбитые за первый проход — без переносов.
        var firstPass = 0
        /// Абзацы, разбить которые не вышло: слово шире строки и т. п. — у них строки CoreText.
        var fallbacks = 0
        var lines = 0
        var hyphens = 0
    }

    /// Правка одной строки абзаца в копии.
    private struct LineEdit {
        /// Знак разрыва (пробел или мягкий перенос), который станет U+2028; nil — последняя
        /// строка абзаца, её кончает сам абзац.
        let breakIndex: Int?
        let start: Int
        /// Последний видимый знак строки — без межбуквенной добавки, чтобы край был ровным.
        let last: Int
        let expansion: Int
        let kern: CGFloat
        let spaceKern: CGFloat
        let lastKern: CGFloat
        /// Знаки строки без ширины (мягкие переносы, скрытые знаки буквицы и формул):
        /// межбуквенная добавка им не положена — CoreText прибавил бы её к ширине строки.
        let silent: Set<Int>
    }

    func build() -> (NSAttributedString, Report) {
        let source = chapter.attributed
        let string = source.string as NSString
        let length = string.length
        var report = Report()
        var edits: [LineEdit] = []
        var units = [unichar](repeating: 0, count: length)
        string.getCharacters(&units, range: NSRange(location: 0, length: length))

        var start = 0
        while start < length {
            var end = start
            while end < length, units[end] != 0x0A { end += 1 }
            if end - start > 1, let paragraph = layout(NSRange(location: start, length: end - start), units: units, report: &report) {
                edits += paragraph
            }
            start = end + 1
        }
        guard !edits.isEmpty else { return (source, report) }

        let copy = NSMutableAttributedString(attributedString: source)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
        let delegateKey = NSAttributedString.Key(kCTRunDelegateAttributeName as String)
        var expanded: [ExpandedKey: CTFont] = [:]
        var narrowed: [NarrowKey: CTFont] = [:]
        copy.beginEditing()
        for edit in edits {
            if let breakIndex = edit.breakIndex {
                copy.replaceCharacters(in: NSRange(location: breakIndex, length: 1), with: "\u{2028}")
            }
            if edit.expansion != 0 {
                let range = NSRange(location: edit.start, length: edit.last + 1 - edit.start)
                var runs: [(NSRange, CTFont)] = []
                copy.enumerateAttributes(in: range) { attributes, run, _ in
                    guard attributes[delegateKey] == nil, let value = attributes[fontKey],
                          CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { return }
                    runs.append((run, value as! CTFont))
                }
                for (run, font) in runs {
                    let key = ExpandedKey(font: Unmanaged.passUnretained(font).toOpaque(), step: edit.expansion)
                    let wide = expanded[key] ?? {
                        // Поверх своей матрицы шрифта: растянутый пробел межсловного интервала
                        // (ADR-112) должен остаться растянутым.
                        var matrix = CTFontGetMatrix(font).scaledBy(x: 1 + CGFloat(edit.expansion) * Self.expansionStep, y: 1)
                        let made = CTFontCreateCopyWithAttributes(font, 0, &matrix, nil)
                        expanded[key] = made
                        return made
                    }()
                    copy.addAttribute(fontKey, value: wide, range: run)
                }
            }
            if edit.spaceKern != 0, edit.last > edit.start {
                // Сжатие пробелов — шрифтом с узким пробелом, а не `kern`: с одиночным `kern`
                // на пробелах тысяч строк типсеттер главы строится нелинейно долго (TrackRuns:
                // глава в 800 тыс. знаков — 8 с). Шаг — 1/64 точки вниз: строка не станет
                // шире, чем посчитал алгоритм, а шрифтов-вариантов немного.
                let step = (edit.spaceKern * Self.spaceSteps).rounded(.down)
                for index in edit.start..<edit.last where !edit.silent.contains(index) {
                    let unit = units[index]
                    guard unit == 0x20 || unit == 0xA0 || unit == 0x202F else { continue }
                    let one = NSRange(location: index, length: 1)
                    if copy.attribute(delegateKey, at: index, effectiveRange: nil) == nil,
                       let value = copy.attribute(fontKey, at: index, effectiveRange: nil),
                       CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() {
                        let font = value as! CTFont
                        let key = NarrowKey(font: Unmanaged.passUnretained(font).toOpaque(), unit: unit, step: Int(step))
                        if let narrow = narrowed[key] ?? Self.narrowSpaceFont(font, unit: unit, by: step / Self.spaceSteps) {
                            narrowed[key] = narrow
                            copy.addAttribute(fontKey, value: narrow, range: one)
                            continue
                        }
                    }
                    addKern(copy, range: one, key: kernKey) { _ in edit.spaceKern }
                }
            }
            if edit.lastKern != 0 {
                addKern(copy, range: NSRange(location: edit.last, length: 1), key: kernKey) { _ in edit.lastKern }
            }
        }
        copy.endEditing()
        return (copy, report)
    }

    private struct ExpandedKey: Hashable {
        let font: UnsafeMutableRawPointer
        let step: Int
    }

    private struct NarrowKey: Hashable {
        let font: UnsafeMutableRawPointer
        let unit: unichar
        let step: Int
    }

    /// Шаги сжатия пробела: 1/64 точки.
    static let spaceSteps: CGFloat = 64

    /// Шрифт, у которого пробел `unit` уже на `amount` точек (`amount` < 0 — уже); nil —
    /// ширину пробела не узнать или он сжался бы почти в ноль: тогда `kern`.
    static func narrowSpaceFont(_ font: CTFont, unit: unichar, by amount: CGFloat) -> CTFont? {
        guard let space = SmallCaps.advance(of: unit, font: font), space > 0.5, space + amount > space * 0.2 else { return nil }
        var matrix = CTFontGetMatrix(font).scaledBy(x: (space + amount) / space, y: 1)
        return CTFontCreateCopyWithAttributes(font, 0, &matrix, nil)
    }

    /// Добавить к `kern` знаков диапазона: значение уже может быть (капитель без
    /// своей в шрифте ширит знаки трекингом, ADR-090).
    private func addKern(
        _ copy: NSMutableAttributedString, range: NSRange, key: NSAttributedString.Key, amount: (Int) -> CGFloat
    ) {
        var pieces: [(NSRange, CGFloat)] = []
        copy.enumerateAttribute(key, in: range) { value, run, _ in
            pieces.append((run, (value as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0))
        }
        for (run, base) in pieces {
            // Одинаковая добавка на кусок без пробелов — одним атрибутом, без дробления на знаки.
            var cursor = run.location
            while cursor < NSMaxRange(run) {
                let value = amount(cursor)
                var next = cursor + 1
                while next < NSMaxRange(run), amount(next) == value { next += 1 }
                copy.addAttribute(key, value: base + value, range: NSRange(location: cursor, length: next - cursor))
                cursor = next
            }
        }
    }

    // MARK: - Абзац

    /// Строки абзаца или nil, если абзац остаётся CoreText: не выключен по формату, в нём
    /// ручные переводы строк или табуляция (стих, таблица), письмо справа налево, слово
    /// шире строки.
    private func layout(_ range: NSRange, units: [unichar], report: inout Report) -> [LineEdit]? {
        let source = chapter.attributed
        let styleKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)
        guard let value = source.attribute(styleKey, at: range.location, effectiveRange: nil),
              CFGetTypeID(value as CFTypeRef) == CTParagraphStyleGetTypeID() else { return nil }
        let style = value as! CTParagraphStyle
        var alignment = CTTextAlignment.natural
        CTParagraphStyleGetValueForSpecifier(style, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        guard alignment == .justified else { return nil }
        for index in range.location..<NSMaxRange(range) {
            let unit = units[index]
            if unit == 0x2028 || unit == 0x2029 || unit == 0x09 || unit == 0x0D { return nil }
        }
        var firstHead: CGFloat = 0
        var head: CGFloat = 0
        var tail: CGFloat = 0
        CTParagraphStyleGetValueForSpecifier(style, .firstLineHeadIndent, MemoryLayout<CGFloat>.size, &firstHead)
        CTParagraphStyleGetValueForSpecifier(style, .headIndent, MemoryLayout<CGFloat>.size, &head)
        CTParagraphStyleGetValueForSpecifier(style, .tailIndent, MemoryLayout<CGFloat>.size, &tail)
        let right = tail <= 0 ? width + tail : min(tail, width)
        var dropped: (lines: Int, wrap: CGFloat)?
        if let mark = chapter.initials.first(where: { $0.range.location == range.location }), mark.placement.kind == .dropped {
            dropped = (mark.placement.lines, mark.placement.wrapWidth)
        }
        func lineWidth(_ line: Int) -> CGFloat {
            var available = right - (line == 0 ? firstHead : head)
            if let dropped, line < dropped.lines { available -= dropped.wrap }
            return available
        }
        guard lineWidth(0) > 40, lineWidth(1) > 40 else { return nil }
        report.paragraphs += 1

        // Ширины — из одной строки CoreText на весь абзац: начало каждого знака.
        let paragraph = source.attributedSubstring(from: range)
        let line = CTLineCreateWithAttributedString(paragraph)
        let length = range.length
        var xs = [CGFloat](repeating: .nan, count: length + 1)
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            if CTRunGetStatus(run).contains(.rightToLeft) {
                report.paragraphs -= 1
                return nil
            }
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
            // У прогона со шрифтом с матрицей (растянутый пробел межсловного интервала,
            // ADR-112) позиции — в пространстве его текстовой матрицы: вернуть в строку.
            let matrix = CTRunGetTextMatrix(run)
            for glyph in 0..<count where indices[glyph] < length {
                let index = indices[glyph]
                let x = positions[glyph].applying(matrix).x
                if xs[index].isNaN || x < xs[index] { xs[index] = x }
            }
        }
        xs[length] = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        for index in stride(from: length - 1, through: 0, by: -1) where xs[index].isNaN { xs[index] = xs[index + 1] }
        func advance(_ index: Int) -> CGFloat { max(xs[index + 1] - xs[index], 0) }
        // Знаки с run delegate (заполнитель формулы, картинка в строке) не растягиваются и
        // не сжимаются: расширение глифов в `build()` их не трогает. Их ширина — жёсткая:
        // иначе сжатая строка с формулой выходит шире плана, и CoreText рвёт её раньше.
        let delegateKey = NSAttributedString.Key(kCTRunDelegateAttributeName as String)
        var rigidBefore = [CGFloat](repeating: 0, count: length + 1)
        var rigidUnits = [Bool](repeating: false, count: length)
        paragraph.enumerateAttribute(delegateKey, in: NSRange(location: 0, length: length)) { value, run, _ in
            guard value != nil else { return }
            for index in run.location..<NSMaxRange(run) { rigidUnits[index] = true }
        }
        for index in 0..<length { rigidBefore[index + 1] = rigidBefore[index] + (rigidUnits[index] ? advance(index) : 0) }
        func rigid(_ from: Int, _ to: Int) -> CGFloat { rigidBefore[to] - rigidBefore[from] }

        let base = range.location
        let hanging = chapter.hangingPunctuation
        let letterFlex = Self.expansionLimit + Self.trackingLimit
        var hyphenWidths: [UnsafeMutableRawPointer: CGFloat] = [:]
        func hyphenWidth(at index: Int) -> CGFloat {
            guard !hanging else { return 0 }
            let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
            guard let value = source.attribute(fontKey, at: base + index, effectiveRange: nil),
                  CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { return 0 }
            let font = value as! CTFont
            let key = Unmanaged.passUnretained(font).toOpaque()
            if let known = hyphenWidths[key] { return known }
            let width = SmallCaps.advance(of: 0x2D, font: font) ?? 0
            hyphenWidths[key] = width
            return width
        }
        func leftHang(_ index: Int) -> CGFloat {
            guard hanging, index < length, let factor = PageLayout.leftHang(units[base + index]) else { return 0 }
            return advance(index) * factor
        }
        func rightHang(before index: Int) -> CGFloat {
            guard hanging else { return 0 }
            var last = index - 1
            while last >= 0, units[base + last] == 0x20 || units[base + last] == 0xA0 { last -= 1 }
            guard last >= 0, let factor = PageLayout.rightHang(units[base + last]) else { return 0 }
            return advance(last) * factor
        }
        func isLetter(_ unit: unichar) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return CharacterSet.letters.contains(scalar)
        }

        // Боксы, клей и штрафы. `positions` — знак строки абзаца, к которому относится элемент.
        var items: [KnuthPlass.Item] = []
        var positions: [Int] = []
        var boxStart: Int?
        func closeBox(at index: Int) {
            guard let start = boxStart else { return }
            let width = xs[index] - xs[start]
            let flexible = max(width - rigid(start, index), 0)
            items.append(.box(width, stretch: flexible * letterFlex, shrink: flexible * letterFlex))
            positions.append(start)
            boxStart = nil
        }
        let laterHead = head < 0.5
        for index in 0..<length {
            // Скрытый текст формулы (TeX с пробелами) — часть её бокса: разрыв внутри
            // формулы запрещают соединители, и CoreText его не сделает.
            let unit = rigidUnits[index] ? 0 : units[base + index]
            switch unit {
            case 0x20:
                closeBox(at: index)
                let width = advance(index)
                var glue = KnuthPlass.Item.glue(width, stretch: width * Self.spaceStretch, shrink: width * Self.spaceShrink)
                glue.hangBefore = rightHang(before: index)
                glue.hangAfter = laterHead ? leftHang(index + 1) : 0
                items.append(glue)
                positions.append(index)
            case 0x00AD:
                closeBox(at: index)
                if index > 0, index + 1 < length, isLetter(units[base + index - 1]), isLetter(units[base + index + 1]) {
                    items.append(.penalty(hyphenWidth(at: index), Self.hyphenPenalty, flagged: true))
                    positions.append(index)
                }
            case 0xA0, 0x202F:
                // Неразрывный пробел тянется вместе с остальными, но строку не рвёт.
                closeBox(at: index)
                let width = advance(index)
                items.append(.box(width, stretch: width * Self.spaceStretch, shrink: width * Self.spaceShrink))
                positions.append(index)
            default:
                if boxStart == nil { boxStart = index }
            }
        }
        closeBox(at: length)
        items.append(.glue(0, stretch: 100_000, shrink: 0))
        positions.append(length)
        items.append(.penalty(0, -KnuthPlass.Parameters.infinity))
        positions.append(length)

        let firstHang = firstHead < 0.5 && dropped == nil ? leftHang(0) : 0
        var parameters = KnuthPlass.Parameters()
        parameters.allowHyphens = false
        parameters.tolerance = Self.pretolerance
        var solution = KnuthPlass.breakLines(items, lineWidth: lineWidth, firstHang: firstHang, parameters: parameters)
        if solution != nil { report.firstPass += 1 }
        if solution == nil {
            parameters.allowHyphens = true
            parameters.tolerance = Self.tolerance
            solution = KnuthPlass.breakLines(items, lineWidth: lineWidth, firstHang: firstHang, parameters: parameters)
        }
        if solution == nil {
            parameters.tolerance = KnuthPlass.Parameters.infinity
            solution = KnuthPlass.breakLines(items, lineWidth: lineWidth, firstHang: firstHang, parameters: parameters)
        }
        guard let lines = solution else {
            report.fallbacks += 1
            return nil
        }
        report.lines += lines.count

        // Строки → правки копии. Последняя строка абзаца кончается его концом: её трогаем,
        // только если алгоритм её сжал, — иначе CoreText её не вместит.
        var edits: [LineEdit] = []
        var lineStart = 0
        for (number, solved) in lines.enumerated() {
            let final = number == lines.count - 1
            if final, solved.ratio >= 0 { break }
            let breakItem = items[solved.breakIndex]
            var breakAt = positions[solved.breakIndex]
            if final {
                breakAt = length
                while breakAt > lineStart, units[base + breakAt - 1] == 0x20 { breakAt -= 1 }
            }
            let hyphenated = !final && breakItem.kind == .penalty
            if hyphenated { report.hyphens += 1 }
            var last = breakAt - 1
            guard last >= lineStart else { break }
            while last > lineStart, units[base + last] == 0x20 || units[base + last] == 0xA0 { last -= 1 }
            guard last >= lineStart else { return nil }
            let hyphen = hyphenated ? breakItem.width : 0
            let natural = xs[breakAt] - xs[lineStart]
            var spaces = 0
            var visible = 0
            var silent: Set<Int> = []
            for index in lineStart..<last {
                let unit = units[base + index]
                if advance(index) > 0.01 {
                    visible += 1
                    if unit == 0x20 || unit == 0xA0 || unit == 0x202F { spaces += 1 }
                } else {
                    silent.insert(base + index)
                }
            }
            let letters = natural - (lineStart..<breakAt).reduce(CGFloat(0)) { sum, index in
                let unit = units[base + index]
                return unit == 0x20 || unit == 0xA0 || unit == 0x202F ? sum + advance(index) : sum
            }

            // Доля растяжения, которую берут буквы: половина — расширением глифов
            // (шагами), остаток — межбуквенным интервалом.
            let ratio = min(max(solved.ratio, -1), 1)
            let flex = ratio * letterFlex
            let steps = Int((flex / 2 / Self.expansionStep).rounded())
            let expansion = min(max(steps, -Int(Self.expansionLimit / Self.expansionStep)), Int(Self.expansionLimit / Self.expansionStep))
            let scale = CGFloat(expansion) * Self.expansionStep
            let tracking = flex - scale
            let kern: CGFloat = 0 // остаток растяжения CoreText раздаст пробелам при выключке
            _ = tracking
            let fixed = rigid(lineStart, breakAt)
            let expected = (natural - fixed) * (1 + scale) + fixed + kern * CGFloat(visible) + hyphen

            // CoreText видит ширину без висячей пунктуации: строку, которую выключат шире
            // (вынос знаков за край), а сейчас она не влезает, сжимаем пробелами.
            let available = lineWidth(number) - Self.safety
            var spaceKern: CGFloat = 0
            if expected > available {
                guard spaces > 0 else {
                    report.fallbacks += 1
                    return nil
                }
                spaceKern = (available - expected) / CGFloat(spaces)
            }
            edits.append(LineEdit(
                breakIndex: final ? nil : base + breakAt, start: base + lineStart, last: base + last, expansion: expansion,
                kern: kern, spaceKern: spaceKern, lastKern: hyphen, silent: silent
            ))
            lineStart = breakAt + 1
        }
        return edits
    }
}

// MARK: - Строка кадра главы

/// Строка кадра для ширины колонки: одна на главу, считается при первом обращении.
final class FrameStringCache: @unchecked Sendable {
    private let box = LockedBox<(width: CGFloat, string: NSAttributedString, report: TypographicLayout.Report)?>(nil)

    private let setter = LockedBox<(width: CGFloat, framesetter: CTFramesetter)?>(nil)
    /// Главы, за которыми сейчас держится типсеттер: не больше двух на процесс (текущая и
    /// соседняя) — типсеттер главы стоит десятков мегабайт.
    private static let holders = LockedBox<[Weak]>([])

    private final class Weak {
        weak var cache: FrameStringCache?
        init(_ cache: FrameStringCache) { self.cache = cache }
    }

    func framesetter(width: CGFloat, make: () -> CTFramesetter) -> CTFramesetter {
        if let cached = setter.value, abs(cached.width - width) < 0.01 { return cached.framesetter }
        let made = make()
        setter.mutate { $0 = (width, made) }
        var dropped: [FrameStringCache] = []
        Self.holders.mutate { holders in
            holders.removeAll { $0.cache == nil || $0.cache === self }
            holders.append(Weak(self))
            while holders.count > 2 {
                if let old = holders.removeFirst().cache { dropped.append(old) }
            }
        }
        for cache in dropped { cache.setter.mutate { $0 = nil } }
        return made
    }

    func value(width: CGFloat, make: () -> (NSAttributedString, TypographicLayout.Report)) -> (NSAttributedString, TypographicLayout.Report) {
        if let cached = box.value, abs(cached.width - width) < 0.01 { return (cached.string, cached.report) }
        let made = make()
        box.mutate { $0 = (width, made.0, made.1) }
        return made
    }
}

extension TypesetChapter {
    /// Строка, из которой CoreText строит кадры страниц этой главы: при обычной вёрстке —
    /// сама строка главы, при типографской — её копия с разрывами по Кнуту — Плассу.
    /// Пагинатор, раскладка страницы и сноски берут кадры только отсюда — иначе разбивка
    /// и картинка разъедутся.
    func frameString(width: CGFloat) -> NSAttributedString {
        guard typographic else { return attributed }
        return frameCache.value(width: width) { TypographicLayout(chapter: self, width: width).build() }.0
    }

    /// Фреймсеттер кадров главы. Типографская вёрстка — через типсеттер с
    /// `kCTTypesetterOptionAllowUnboundedLayout`: у строки длиннее ~10 тыс. знаков
    /// типсеттер по умолчанию при разбиении на строки не учитывает `kern` и трекинг —
    /// сжатая пробелами строка Кнута — Пласса у него «не влезает», и CoreText рвёт её
    /// раньше (проверено на macOS 26: граница — 10 240 знаков всей строки).
    ///
    /// То же нужно обычной вёрстке с интервалами (ADR-112): `kern` стоит на каждой букве,
    /// и без этого длинная глава вылезала бы строками за колонку.
    func makeFramesetter(width: CGFloat, retained: Bool = false) -> CTFramesetter {
        guard typographic || spaced else { return CTFramesetterCreateWithAttributedString(attributed) }
        // Типсеттер на всю главу дорог и по времени, и по памяти (глифы всей главы), а
        // `CTFramesetter` потокобезопасен и неизменен. Раскладка страниц (`retained`) держит
        // его за главой — листание не пересоздаёт его на каждую страницу; пагинатор берёт
        // временный и отпускает вместе с главой, иначе фоновая пагинация копила бы их все.
        guard retained else { return makeTypographicFramesetter(width: width) }
        return frameCache.framesetter(width: width) { self.makeTypographicFramesetter(width: width) }
    }

    private func makeTypographicFramesetter(width: CGFloat) -> CTFramesetter {
        let string = frameString(width: width)
        guard typographic || spaced,
              let typesetter = CTTypesetterCreateWithAttributedStringAndOptions(
                string, [kCTTypesetterOptionAllowUnboundedLayout: true] as CFDictionary
              ) else { return CTFramesetterCreateWithAttributedString(string) }
        return CTFramesetterCreateWithTypesetter(typesetter)
    }

    /// Что сделала типографская вёрстка с главой при этой ширине (для замеров).
    func typographicReport(width: CGFloat) -> TypographicLayout.Report? {
        guard typographic else { return nil }
        return frameCache.value(width: width) { TypographicLayout(chapter: self, width: width).build() }.1
    }
}
