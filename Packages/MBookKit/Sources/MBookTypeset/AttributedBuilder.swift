import CoreGraphics
import CoreText
import Foundation
import MBookDomain

/// Граница блока в строке главы: пагинатор двигает разрывы только по этим позициям
/// (ARCHITECTURE §4.4).
public struct BlockBreak: Sendable, Hashable {
    public let location: Int
    public let length: Int
    public var hard: Bool = false
    public var keepWithNext: Bool = false
    public var atomic: Bool = false

    public var end: Int { location + length }
}

public struct ImagePlacement: Sendable, Hashable {
    public let reference: ResourceRef
    public let size: CGSize
}

/// Сверстанная глава: строка, границы блоков, карта якорей.
/// `NSAttributedString` после сборки не меняется — отсюда `@unchecked Sendable`.
public final class TypesetChapter: @unchecked Sendable {
    public let spineIndex: Int
    public let attributed: NSAttributedString
    public let breaks: [BlockBreak]
    public let anchors: [String: Int]
    public let images: [Int: ImagePlacement]
    /// Позиции мягких переносов по возрастанию.
    let softHyphenPositions: [Int]
    /// Вставленный перевод (ADR-050): диапазоны строки вёрстки по возрастанию.
    /// Для читателя этого текста нет — смещения, поиск, цитаты и закладки идут
    /// по оригиналу, как будто перевода не вставляли.
    public let translationRanges: [NSRange]
    /// Отпечаток вставок: у главы с переводом и без него (или со скрытым абзацем)
    /// страницы разные, даже если длина строки случайно совпала.
    public let interlinearFingerprint: UInt32
    /// Формулы MathML (ADR-073) по возрастанию: заполнитель и текст формулы.
    /// Заполнитель и соединители внутри — скрытые знаки, как мягкий перенос.
    public let formulaRanges: [NSRange]

    /// Кусок строки вёрстки, которого нет в тексте читателя: мягкий перенос (один
    /// знак) или вставленный перевод. `before` — сколько скрытых знаков до него.
    struct HiddenRun {
        let location: Int
        let length: Int
        let before: Int
    }

    /// Перевод между позицией в строке вёрстки и смещением «как у читателя» —
    /// двоичным поиском по скрытым кускам, а не проходом по главе: эти переводы
    /// идут на главном потоке при каждом перелистывании и пересчёте подвала.
    let hiddenRuns: [HiddenRun]
    private let hiddenTotal: Int
    /// Выносить пунктуацию за край колонки при отрисовке (ReaderSettings).
    public internal(set) var hangingPunctuation = false
    /// Буквицы главы по возрастанию (ADR-090).
    public internal(set) var initials: [InitialMark] = []
    /// Спуск начала главы: на сколько точек ниже начинается первая страница (ADR-090).
    public internal(set) var openingSink: CGFloat = 0
    /// Под заголовком главы есть украшение — страницам стоит его искать.
    var hasOrnament = false
    /// Сноски внизу страницы (ADR-084): тела сносок главы мелким кеглем. nil —
    /// сноски поповером, страницы как раньше. Ставится до пагинации и больше не меняется.
    public internal(set) var footnoteArea: FootnoteArea?
    /// Типографская вёрстка (ADR-105): строки абзацев по Кнуту — Плассу, кадры страниц —
    /// из `frameString(width:)`. Ставится сборкой и больше не меняется.
    public internal(set) var typographic = false
    /// Межбуквенный или межсловный интервал (ADR-112): `kern` по всей строке главы —
    /// кадры строятся типсеттером без предела длины, как у типографской вёрстки.
    public internal(set) var spaced = false
    let frameCache = FrameStringCache()

    init(
        spineIndex: Int,
        attributed: NSAttributedString,
        breaks: [BlockBreak],
        anchors: [String: Int],
        images: [Int: ImagePlacement],
        translationRanges: [NSRange] = [],
        formulaRanges: [NSRange] = []
    ) {
        self.spineIndex = spineIndex
        self.attributed = attributed
        self.breaks = breaks
        self.anchors = anchors
        self.images = images
        self.translationRanges = translationRanges
        self.formulaRanges = formulaRanges
        let string = attributed.string as NSString
        var positions: [Int] = []
        var runs: [HiddenRun] = []
        var hidden = 0
        var next = 0
        var formula = 0
        var index = 0
        while index < string.length {
            while formula < formulaRanges.count, NSMaxRange(formulaRanges[formula]) <= index { formula += 1 }
            // Перевод скрыт целиком, вместе с переносами внутри него.
            if next < translationRanges.count, translationRanges[next].location == index {
                let range = translationRanges[next]
                runs.append(HiddenRun(location: index, length: range.length, before: hidden))
                for inner in index..<(index + range.length) where string.character(at: inner) == 0x00AD {
                    positions.append(inner)
                }
                hidden += range.length
                index += max(range.length, 1)
                next += 1
                continue
            }
            let character = string.character(at: index)
            if character == 0x00AD {
                positions.append(index)
                runs.append(HiddenRun(location: index, length: 1, before: hidden))
                hidden += 1
            } else if formula < formulaRanges.count, formulaRanges[formula].location <= index,
                      character == FormulaPlacement.joiner
                      || (character == FormulaPlacement.placeholder && index == formulaRanges[formula].location) {
                // Заполнитель формулы и соединители между знаками её текста.
                runs.append(HiddenRun(location: index, length: 1, before: hidden))
                hidden += 1
            }
            index += 1
        }
        softHyphenPositions = positions
        hiddenRuns = runs
        hiddenTotal = hidden
        var fingerprint = FNV1a()
        for range in translationRanges {
            fingerprint.combine(range.location)
            fingerprint.combine(range.length)
        }
        interlinearFingerprint = translationRanges.isEmpty ? 0 : fingerprint.value
    }

    public var length: Int { attributed.length }

    /// Смещение без мягких переносов и вставленного перевода: их вставил движок,
    /// в контракт позиции чтения они не входят (ARCHITECTURE §5, ADR-050).
    public func plainOffset(for index: Int) -> Int {
        index - hidden(before: min(max(index, 0), length))
    }

    /// Позиция символа читателя с номером `offset` — перед ним, но после скрытых
    /// кусков, которые стоят перед ним вплотную. Смещение «сразу за переносом»
    /// и «перед переносом» для читателя одно и то же, а страница, разорванная на
    /// переносе, начинается после него: без этого место чтения, сохранённое на
    /// такой странице, открывалось страницей раньше. С переводом так же: начало
    /// абзаца — после перевода предыдущего.
    ///
    /// Кусок `j` стоит перед символом читателя `location − before`; до цели
    /// лежат те, у которых эта величина ≤ offset. Она не убывает — границу ищем
    /// двоичным поиском.
    public func index(forPlainOffset offset: Int) -> Int {
        guard offset >= 0 else { return 0 }
        var low = 0
        var high = hiddenRuns.count
        while low < high {
            let middle = (low + high) / 2
            if hiddenRuns[middle].location - hiddenRuns[middle].before <= offset { low = middle + 1 } else { high = middle }
        }
        let skipped = low > 0 ? hiddenRuns[low - 1].before + hiddenRuns[low - 1].length : 0
        return min(offset + skipped, length)
    }

    public var plainLength: Int { length - hiddenTotal }

    /// Текст главы в единицах читателя: без мягких переносов и вставок перевода.
    public var plainString: String { plainText(in: NSRange(location: 0, length: length)) }

    /// Много смещений сразу — для цитат главы.
    public func indices(forPlainOffsets offsets: [Int]) -> [Int] {
        offsets.map(index(forPlainOffset:))
    }

    /// Текст диапазона так, как его видит читатель: без мягких переносов и без
    /// вставленного перевода.
    public func plainText(in range: NSRange) -> String {
        let safe = NSIntersectionRange(range, NSRange(location: 0, length: length))
        guard safe.length > 0 else { return "" }
        let string = attributed.string as NSString
        var units = [unichar](repeating: 0, count: safe.length)
        string.getCharacters(&units, range: safe)
        // Скрытые куски — мягкие переносы, перевод, заполнители и соединители формул —
        // вырезаются; первый задевающий диапазон ищем двоичным поиском.
        var low = 0
        var high = hiddenRuns.count
        while low < high {
            let middle = (low + high) / 2
            if hiddenRuns[middle].location + hiddenRuns[middle].length <= safe.location { low = middle + 1 } else { high = middle }
        }
        guard low < hiddenRuns.count, hiddenRuns[low].location < safe.location + safe.length else {
            return String(utf16CodeUnits: units, count: units.count)
        }
        var result: [unichar] = []
        result.reserveCapacity(units.count)
        var cursor = safe.location
        let end = safe.location + safe.length
        var next = low
        while next < hiddenRuns.count, hiddenRuns[next].location < end {
            let run = hiddenRuns[next]
            if run.location > cursor { result.append(contentsOf: units[(cursor - safe.location)..<(run.location - safe.location)]) }
            cursor = max(cursor, min(run.location + run.length, end))
            next += 1
        }
        if cursor < end { result.append(contentsOf: units[(cursor - safe.location)...]) }
        return String(utf16CodeUnits: result, count: result.count)
    }

    /// Текст диапазона как он нарисован — с переводом, без мягких переносов:
    /// для копирования выделенного перевода.
    public func displayText(in range: NSRange) -> String {
        let safe = NSIntersectionRange(range, NSRange(location: 0, length: length))
        return (attributed.string as NSString).substring(with: safe)
            .replacingOccurrences(of: "\u{00AD}", with: "")
            .replacingOccurrences(of: "\u{2060}", with: "")
    }

    /// Формула, в которой лежит позиция строки вёрстки.
    public func formulaRange(containing index: Int) -> NSRange? {
        guard !formulaRanges.isEmpty else { return nil }
        var low = 0
        var high = formulaRanges.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(formulaRanges[middle]) <= index { low = middle + 1 } else { high = middle }
        }
        guard low < formulaRanges.count, NSLocationInRange(index, formulaRanges[low]) else { return nil }
        return formulaRanges[low]
    }

    /// Формулы в единицах читателя: их текст — служебный (TeX), подсказкам над
    /// словами и подобному по нему ходить незачем.
    public var formulaPlainRanges: [NSRange] {
        formulaRanges.map { range in
            let start = plainOffset(for: range.location)
            return NSRange(location: start, length: plainOffset(for: NSMaxRange(range)) - start)
        }
    }

    /// Сверстанная формула, которой принадлежит позиция.
    public func formula(at index: Int) -> FormulaPlacement? {
        guard index >= 0, index < length else { return nil }
        return attributed.attribute(formulaAttributeName, at: index, effectiveRange: nil) as? FormulaPlacement
    }

    /// Вставки перевода, задевающие диапазон.
    public func translationRanges(intersecting range: NSRange) -> [NSRange] {
        guard !translationRanges.isEmpty else { return [] }
        // Первая вставка, которая кончается после начала диапазона.
        var low = 0
        var high = translationRanges.count
        while low < high {
            let middle = (low + high) / 2
            if translationRanges[middle].location + translationRanges[middle].length <= range.location { low = middle + 1 } else { high = middle }
        }
        var result: [NSRange] = []
        let end = range.location + range.length
        var index = low
        while index < translationRanges.count, translationRanges[index].location < end {
            result.append(translationRanges[index])
            index += 1
        }
        return result
    }

    /// Вставка перевода, в которой лежит позиция.
    public func translationRange(containing index: Int) -> NSRange? {
        translationRanges(intersecting: NSRange(location: index, length: 1))
            .first { NSLocationInRange(index, $0) }
    }

    /// Выделение целиком внутри перевода: с ним можно только копировать —
    /// цитата, словарик и поиск работают по оригиналу.
    public func isTranslation(_ range: NSRange) -> Bool {
        guard range.length > 0, let first = translationRange(containing: range.location) else { return false }
        return range.location + range.length <= first.location + first.length
    }

    /// Исходный кусок, к которому относится перевод под позицией.
    public func translationSource(at index: Int) -> String? {
        guard index >= 0, index < length else { return nil }
        return attributed.attribute(translationAttributeName, at: index, effectiveRange: nil) as? String
    }

    /// Диапазон без вставок перевода — куски оригинала. Если диапазон целиком в
    /// переводе (выделение в нём), он возвращается как есть.
    public func originalPieces(of range: NSRange) -> [NSRange] {
        let translations = translationRanges(intersecting: range)
        guard !translations.isEmpty else { return [range] }
        var pieces: [NSRange] = []
        var cursor = range.location
        let end = range.location + range.length
        for translation in translations {
            if translation.location > cursor { pieces.append(NSRange(location: cursor, length: translation.location - cursor)) }
            cursor = max(cursor, translation.location + translation.length)
        }
        if cursor < end { pieces.append(NSRange(location: cursor, length: end - cursor)) }
        return pieces.isEmpty ? [range] : pieces
    }

    /// Сколько скрытых знаков стоит строго до позиции.
    func hidden(before index: Int) -> Int {
        var low = 0
        var high = hiddenRuns.count
        while low < high {
            let middle = (low + high) / 2
            if hiddenRuns[middle].location < index { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return 0 }
        let run = hiddenRuns[low - 1]
        return run.before + min(run.length, index - run.location)
    }

    /// Ближайший якорь, начинающийся не позже позиции, — для восстановления места.
    public func anchor(before index: Int) -> String? {
        anchors.filter { $0.value <= index }.max { $0.value < $1.value }?.key
    }
}

public let imageAttributeName = NSAttributedString.Key("MBookImage")
/// Временная метка капители книги (ADR-105): снимается при сбросе абзаца.
let bookSmallCapsAttributeName = NSAttributedString.Key("MBookBookSmallCaps")
/// Ссылка на сноску: значение — идентификатор сноски в книге.
public let footnoteAttributeName = NSAttributedString.Key("MBookFootnote")
/// Внутренняя ссылка: значение — цель в формате документа (`LinkTarget.internalAnchor`).
public let linkAttributeName = NSAttributedString.Key("MBookLink")
/// Внешняя ссылка: значение — URL строкой.
public let externalLinkAttributeName = NSAttributedString.Key("MBookExternalLink")
/// Подпись картинки для VoiceOver: в текст страницы она не попадает, чтобы не
/// сдвигать смещения, но озвучить её надо.
public let imageAltAttributeName = NSAttributedString.Key("MBookImageAlt")
/// Чем был абзац в книге, если не обычным текстом: значение — `BlockRole.rawValue`.
/// Вёрстке не нужен; по нему быстрое чтение (ADR-079) показывает заголовок отдельным
/// кадром, а таблицу пропускает.
public let blockRoleAttributeName = NSAttributedString.Key("MBookBlockRole")
/// Подчёркивание и зачёркивание из книги: `TextDecoration`, рисует `PageRenderer` —
/// `CTRunDraw` линий не рисует.
public let decorationAttributeName = NSAttributedString.Key("MBookDecoration")

/// Линии по тексту (`<u>`, `<s>`, `text-decoration`).
public struct TextDecoration: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let underline = TextDecoration(rawValue: 1)
    public static let strikethrough = TextDecoration(rawValue: 2)
}

/// Роль абзаца в строке главы (`blockRoleAttributeName`).
public enum BlockRole: String, Sendable {
    case heading, table
}

/// Где сборка главы относительно её начала (ADR-090).
enum OpeningPhase {
    /// Ещё ни заголовка, ни текста.
    case start
    /// Был заголовок, текста ещё нет: следующий абзац текста — первый.
    case titled
    /// Первый абзац текста уже был.
    case done
}

/// Что сделать с первым абзацем главы.
struct OpeningRequest {
    var initial: InitialLetterStyle = .off
    var smallCaps: OpeningSmallCaps = .off

    var isEmpty: Bool { initial == .off && smallCaps == .off }
}

public struct AttributedBuilder {
    public struct Input: Sendable {
        public var node: DocumentNode
        public var spineIndex: Int
        public var columnWidth: Double
        public var columnHeight: Double
        public var imageSizes: [String: CGSize]
        public var bookLanguage: String?
        /// Только текст, без шрифтов и стилей абзацев: для поиска. Строка получается
        /// та же самая символ в символ — меняются лишь атрибуты.
        public var textOnly: Bool
        /// Перевод под абзацем или предложением (ADR-050); nil — только оригинал.
        public var interlinear: InterlinearInsert?
        /// Место под подсказки над словами (ADR-065): межстрочный интервал
        /// побольше. Только форма страниц — сами подсказки в строку не входят.
        public var wordWise: Bool

        public init(
            node: DocumentNode,
            spineIndex: Int,
            columnWidth: Double,
            columnHeight: Double,
            imageSizes: [String: CGSize] = [:],
            bookLanguage: String? = nil,
            textOnly: Bool = false,
            interlinear: InterlinearInsert? = nil,
            wordWise: Bool = false
        ) {
            self.node = node
            self.spineIndex = spineIndex
            self.columnWidth = columnWidth
            self.columnHeight = columnHeight
            self.imageSizes = imageSizes
            self.bookLanguage = bookLanguage
            self.textOnly = textOnly
            self.interlinear = interlinear
            self.wordWise = wordWise
        }
    }

    fileprivate struct Context {
        var fontScale: Double = 1
        var bold = false
        var italic = false
        var monospaced = false
        /// Шрифт, который просит книга; наследуется вложенными блоками.
        var fontFamily: BookFontFamily?
        var alignment: TextAlignment = .inherited
        var firstLineIndent: Double?
        var marginLeading: Double = 0
        var marginTrailing: Double = 0
        var spaceBefore: Double = 0
        var spaceAfter: Double = 0
        var keepWithNext = false
        var atomic = false
        /// Интерлиньяж не нужен строке, в которой стоит картинка: множитель
        /// раздувает высоту строки и отрывает картинку от текста.
        var tightLines = false
        /// 1 — верхний индекс, -1 — нижний, 0 — строка.
        var baseline = 0
        var footnoteID: String?
        var link: LinkTarget?
        /// Внутри пункта списка отступ и выключку задаёт список, а не абзац.
        var inListItem = false
        var lang: String?
        var listCounter: Int?
        /// Позиции колонок таблицы от начала строки, в точках.
        var tabStops: [CGFloat] = []
        /// Заголовок или таблица — помечается атрибутом `blockRoleAttributeName`.
        var role: BlockRole?
        /// Внутри эпиграфа, цитаты, стихов, списка, таблицы, иллюстрации: начало
        /// главы (ADR-090) здесь не ищем.
        var inAside = false
        /// Капитель книги (ADR-105).
        var caps: FontCaps = .normal
        /// Строка стиха: при типографской вёрстке строфа держится вместе (ADR-105).
        var verse = false
        /// Подчёркивание и зачёркивание книги.
        var decoration: TextDecoration = []
    }

    let settings: ReaderSettings
    private let fonts = FontProvider()
    /// Висячий отступ переехавшей части строки стиха, в кеглях (ADR-105).
    static let verseHang = 1.2

    public init(settings: ReaderSettings) {
        self.settings = settings
    }

    public func build(_ input: Input) -> TypesetChapter {
        var state = State(input: input, settings: settings)
        state.unitGranularity = input.interlinear?.layout.granularity
        state.keepBookInitials = settings.respectBookStyles && settings.bookInitials
        // Своя буквица не добавляется к главе, где книга размечает свои.
        state.chapterHasBookInitials = state.keepBookInitials && Self.hasBookInitials(input.node)
        var context = Context()
        context.lang = input.bookLanguage
        emitBlocks([input.node], context: context, state: &state)
        state.flushParagraph(context: Context(), builder: self)
        state.finishOpeningTitle(builder: self)
        state.keepStanzasTogether()
        // Диапазоны формул — по готовой строке: перевод мог вклиниться в абзац после них.
        var formulaRanges: [NSRange] = []
        if state.hasFormulas, !input.textOnly {
            state.string.enumerateAttribute(
                formulaAttributeName, in: NSRange(location: 0, length: state.string.length)
            ) { value, range, _ in
                if value != nil { formulaRanges.append(range) }
            }
        }
        let chapter = TypesetChapter(
            spineIndex: input.spineIndex,
            attributed: state.string,
            breaks: state.breaks,
            anchors: state.anchors,
            images: state.images,
            translationRanges: state.translationRanges,
            formulaRanges: formulaRanges
        )
        chapter.hangingPunctuation = settings.hangingPunctuation && !input.textOnly
        chapter.typographic = settings.typesetting == .typographic && !input.textOnly
        chapter.spaced = settings.hasSpacing && !input.textOnly
        if !input.textOnly {
            chapter.openingSink = state.openingSink
            chapter.hasOrnament = state.ornamentPlaced
            if state.hasInitials {
                var marks: [InitialMark] = []
                state.string.enumerateAttribute(
                    initialAttributeName, in: NSRange(location: 0, length: state.string.length)
                ) { value, range, _ in
                    if let placement = value as? InitialPlacement { marks.append(InitialMark(range: range, placement: placement)) }
                }
                chapter.initials = marks
            }
        }
        return chapter
    }

    /// Есть ли в главе буквицы, размеченные книгой.
    static func hasBookInitials(_ node: DocumentNode) -> Bool {
        switch node {
        case .block(_, let attrs, let children):
            return attrs.style.initialLetter || children.contains(where: hasBookInitials)
        case .inline(_, let children):
            return children.contains(where: hasBookInitials)
        case .text, .image, .rule, .math:
            return false
        }
    }

    /// Куски главы для перевода (ADR-050) — ровно те, по которым вёрстка потом
    /// ищет перевод: абзацы или предложения без мягких переносов, по порядку,
    /// без повторов. Картинки, код и строки таблиц не переводятся.
    public func translationUnits(_ input: Input, granularity: TranslationGranularity) -> [String] {
        var input = input
        input.textOnly = true
        input.interlinear = nil
        var state = State(input: input, settings: settings)
        state.unitGranularity = granularity
        var context = Context()
        context.lang = input.bookLanguage
        emitBlocks([input.node], context: context, state: &state)
        state.flushParagraph(context: Context(), builder: self)
        return state.units
    }

    // MARK: - Обход дерева

    fileprivate func emitBlocks(_ nodes: [DocumentNode], context: Context, state: inout State) {
        for node in nodes {
            switch node {
            case .block(let kind, let attrs, let children):
                emitBlock(kind: kind, attrs: attrs, children: children, context: context, state: &state)

            case .rule:
                // Своя черта после заголовка уже есть — украшение под ним не нужно.
                if state.openingPhase == .titled { state.ornamentSuppressed = true }
                state.flushParagraph(context: context, builder: self)
                state.finishOpeningTitle(builder: self)
                var ruleContext = context
                ruleContext.alignment = .center
                ruleContext.firstLineIndent = 0
                state.append(text: "⁂", context: ruleContext, builder: self)
                state.flushParagraph(context: ruleContext, builder: self)

            case .image(let ref, let alt, _):
                emitImage(ref, alt: alt, context: context, state: &state)

            case .text(let raw):
                state.append(text: raw, context: context, builder: self)

            case .inline(let kind, let children):
                emitInline(kind: kind, children: children, context: context, state: &state)

            case .math(let formula):
                emitMath(formula, context: context, state: &state)
            }
        }
    }

    fileprivate func emitBlock(
        kind: BlockKind, attrs: NodeAttributes, children: [DocumentNode], context: Context, state: inout State
    ) {
        var inner = context
        if settings.respectBookStyles {
            let style = attrs.style
            inner.fontScale = context.fontScale * style.fontScale
            if style.weight == .bold { inner.bold = true }
            if style.italic { inner.italic = true }
            if style.monospaced { inner.monospaced = true }
            if let family = style.fontFamily { inner.fontFamily = family }
            if style.alignment != .inherited, !context.inListItem { inner.alignment = style.alignment }
            inner.firstLineIndent = context.inListItem
                ? context.firstLineIndent
                : (style.firstLineIndent ?? context.firstLineIndent)
            inner.marginLeading = context.marginLeading + style.marginLeading
            inner.marginTrailing = context.marginTrailing + style.marginTrailing
            inner.spaceBefore = style.spaceBefore
            inner.spaceAfter = style.spaceAfter
            inner.keepWithNext = style.keepWithNext
            if style.caps != .normal { inner.caps = style.caps }
            if style.underline { inner.decoration.insert(.underline) }
            if style.strikethrough { inner.decoration.insert(.strikethrough) }
        } else {
            inner.fontScale = 1
            inner.firstLineIndent = context.firstLineIndent
        }
        if let lang = attrs.lang { inner.lang = lang }

        switch kind {
        case .heading:
            if !settings.respectBookStyles {
                inner.bold = true
                inner.alignment = .center
                inner.fontScale = 1.3
                inner.spaceBefore = 1.2
                inner.spaceAfter = 0.6
            }
            inner.keepWithNext = true
            inner.firstLineIndent = 0
            inner.role = .heading
            // Заголовок в начале главы (ADR-090): по центру, а если глава с него
            // начинается — со спуском.
            let opening = state.openingPhase != .done && !context.inAside
            let before = state.string.length
            if opening, settings.chapterOpening {
                inner.alignment = .center
                inner.marginLeading = 0
                inner.marginTrailing = 0
                if state.string.length == 0, state.paragraph.length == 0 {
                    state.openingSink = (CGFloat(state.input.columnHeight) * 0.3).rounded()
                }
            }
            emitLeaf(children, attrs: attrs, context: inner, state: &state)
            if opening { state.markOpeningTitle(context: inner, from: before) }

        case .paragraph, .codeBlock, .verse:
            // Отступ и интервал читателя — только обычному абзацу текста: у стиха
            // свой висячий отступ, у кода и центрованных строк отступа быть не должно.
            if kind == .paragraph, !inner.inListItem {
                if let indent = settings.paragraphIndent, inner.alignment != .center, inner.alignment != .trailing {
                    inner.firstLineIndent = indent
                }
                if settings.paragraphSpacing > 0 { inner.spaceAfter = max(inner.spaceAfter, settings.paragraphSpacing) }
            }
            // Начало главы (ADR-090): заголовок абзацем, первый абзац текста или прочее.
            var titleLike = false
            if kind == .paragraph, !inner.inListItem, !context.inAside {
                switch openingRole(for: attrs, children: children, context: &inner, state: &state) {
                case .title:
                    titleLike = true
                case .body(let request?):
                    // Буквица и капитель ложатся на этот абзац при его сбросе.
                    state.flushParagraph(context: inner, builder: self)
                    state.openingRequest = request
                case .body(nil), .none:
                    break
                }
            } else {
                state.finishOpeningTitle(builder: self)
            }
            // У стиха свой отступ из парсера (висячий), сбрасывать его нельзя.
            if kind == .verse { inner.atomic = true }
            // Типографская вёрстка (ADR-105): стих — влево, переехавшая часть длинной
            // строки — с висячим отступом, строфа держится вместе.
            if kind == .verse, settings.typesetting == .typographic {
                inner.alignment = .leading
                inner.verse = true
                if (inner.firstLineIndent ?? 0) >= 0 {
                    inner.marginLeading += Self.verseHang + (inner.firstLineIndent ?? 0)
                    inner.firstLineIndent = -Self.verseHang
                }
            }
            // Код не выключаем по формату: растянутые пробелы ломают выравнивание.
            if kind == .codeBlock {
                inner.monospaced = true
                inner.firstLineIndent = 0
                inner.alignment = .leading
            }
            let before = state.string.length
            emitLeaf(children, attrs: attrs, context: inner, state: &state)
            if titleLike { state.markOpeningTitle(context: inner, from: before) }

        case .list(let ordered):
            var counter = 1
            inner.inAside = true
            state.finishOpeningTitle(builder: self)
            state.flushParagraph(context: inner, builder: self)
            for child in children {
                guard case .block(.listItem, let itemAttrs, let itemChildren) = child else {
                    emitBlocks([child], context: inner, state: &state)
                    continue
                }
                var itemContext = inner
                // Висячий маркер: перенесённые строки встают под текст, а не под «•».
                // Пункты короткие — выключка по формату растянула бы их вразрядку.
                itemContext.marginLeading = inner.marginLeading + 1.5
                itemContext.firstLineIndent = ordered ? -1.5 : -0.6
                itemContext.alignment = .leading
                itemContext.inListItem = true
                itemContext.listCounter = ordered ? counter : nil
                state.markerPending = ordered ? "\(counter). " : "• "
                emitLeaf(itemChildren, attrs: itemAttrs, context: itemContext, state: &state)
                counter += 1
            }

        case .listItem:
            emitLeaf(children, attrs: attrs, context: inner, state: &state)

        case .table:
            inner.inAside = true
            state.finishOpeningTitle(builder: self)
            emitTable(children, attrs: attrs, context: inner, state: &state)

        case .tableRow, .tableCell:
            // Строка или ячейка вне таблицы (битая разметка) — просто текст.
            emitLeaf(children, attrs: attrs, context: inner, state: &state)

        case .blockquote, .epigraph, .poem, .figure, .section:
            if case .section = kind {} else {
                inner.inAside = true
                state.flushParagraph(context: inner, builder: self)
                state.finishOpeningTitle(builder: self)
            }
            // Буквица книги на контейнере (`div.chapter::first-letter`) — первому абзацу внутри.
            if state.keepBookInitials, attrs.style.initialLetter { state.bookInitialPending = true }
            state.flushParagraph(context: inner, builder: self)
            if let id = attrs.id { state.anchors[id] = state.string.length }
            emitBlocks(children, context: inner, state: &state)
            state.flushParagraph(context: inner, builder: self)
        }
    }

    // MARK: - Начало главы (ADR-090)

    fileprivate enum OpeningRole {
        /// Заголовок, набранный абзацем по центру («Глава первая»).
        case title
        /// Абзац текста; буквица и капитель — если это начало главы или буквица книги.
        case body(OpeningRequest?)
    }

    /// Что этот абзац для начала главы. Первый абзац текста после заголовка (и после
    /// эпиграфа, стихов, картинки) получает буквицу и капитель, а с «оформлением
    /// начала главы» — ещё и строку без отступа. Глава без заголовка (продолжение
    /// разрезанной главы, титульная страница) своей буквицы не получает.
    fileprivate func openingRole(
        for attrs: NodeAttributes, children: [DocumentNode], context: inout Context, state: inout State
    ) -> OpeningRole? {
        let text = children.map(\.plainText).joined()
        let hasLetters = text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        let centered = context.alignment == .center || context.alignment == .trailing
        let body = hasLetters && !centered && context.marginLeading < 0.5 && !context.monospaced
        let bookInitial = state.keepBookInitials && (attrs.style.initialLetter || state.bookInitialPending)
        state.bookInitialPending = false

        if state.openingPhase != .done, hasLetters, centered {
            return .title
        }
        guard body else {
            state.finishOpeningTitle(builder: self)
            return nil
        }
        var request = OpeningRequest()
        if state.openingPhase != .done {
            state.finishOpeningTitle(builder: self)
            let titled = state.openingPhase == .titled
            state.openingPhase = .done
            if titled {
                if !state.chapterHasBookInitials { request.initial = settings.initialLetter }
                request.smallCaps = settings.openingSmallCaps
                if settings.chapterOpening || request.initial != .off || request.smallCaps != .off {
                    context.firstLineIndent = 0
                }
            }
        }
        if bookInitial {
            // Книга просит буквицу: опущенную, если читатель не выбрал приподнятую.
            request.initial = settings.initialLetter == .raised ? .raised : .dropped
            context.firstLineIndent = 0
        }
        return .body(request.isEmpty ? nil : request)
    }

    /// Буквица и капитель на собранном абзаце. Текст не меняется — только атрибуты.
    /// Возвращает, встала ли буквица.
    fileprivate func decorateOpening(
        _ paragraph: NSMutableAttributedString, request: OpeningRequest, context: Context, input: Input
    ) -> Bool {
        let text = paragraph.string as NSString
        var placed = false
        var smallCapsStart = 0
        var wrap: CGFloat = 0
        if request.initial != .off, let unit = OpeningText.initialUnit(in: text),
           paragraph.attribute(footnoteAttributeName, at: unit.letter.location, effectiveRange: nil) == nil,
           paragraph.attribute(translationAttributeName, at: unit.letter.location, effectiveRange: nil) == nil,
           let placement = makeInitial(paragraph, unit: unit, kind: request.initial == .raised ? .raised : .dropped,
                                       context: context, input: input) {
            let range = NSRange(location: 0, length: NSMaxRange(unit.letter))
            let delegateKey = NSAttributedString.Key(kCTRunDelegateAttributeName as String)
            paragraph.addAttribute(initialAttributeName, value: placement, range: range)
            if let hidden = placement.makeHiddenDelegate() { paragraph.addAttribute(delegateKey, value: hidden, range: range) }
            if placement.kind == .raised, let delegate = placement.makeDelegate() {
                let head = text.rangeOfComposedCharacterSequence(at: 0)
                paragraph.addAttribute(delegateKey, value: delegate, range: head)
                paragraph.addAttribute(initialHeadAttributeName, value: true, range: head)
            } else {
                wrap = placement.wrapWidth
            }
            smallCapsStart = range.length
            placed = true
        }
        if request.smallCaps != .off {
            applyOpeningSmallCaps(paragraph, from: smallCapsStart, mode: request.smallCaps, wrap: wrap, context: context, input: input)
        }
        return placed
    }

    /// Буквица из знаков `unit`: кегль — чтобы прописная встала от высоты прописных
    /// первой строки до базовой линии N-й. Кавычка или тире перед буквой — кеглем
    /// текста на первой строке; при висячей пунктуации — за краем колонки, если
    /// помещается в поле.
    fileprivate func makeInitial(
        _ paragraph: NSAttributedString, unit: (prefix: NSRange, letter: NSRange),
        kind: InitialPlacement.Kind, context: Context, input: Input
    ) -> InitialPlacement? {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        var bodyFont: CTFont
        if !settings.bionic, let value = paragraph.attribute(fontKey, at: unit.letter.location, effectiveRange: nil),
           CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() {
            bodyFont = value as! CTFont
        } else if let value = attributes(for: context)[fontKey] {
            // «Опорные буквы» сделали начало слова жирным — буквица всё равно обычная.
            bodyFont = value as! CTFont
        } else {
            return nil
        }
        // Буква в верхнем индексе (сноска, «1-й») — не буквица.
        if paragraph.attribute(NSAttributedString.Key(kCTBaselineOffsetAttributeName as String),
                               at: unit.letter.location, effectiveRange: nil) != nil { return nil }
        let size = CTFontGetSize(bodyFont)
        let bodyCap = CTFontGetCapHeight(bodyFont)
        let advance = lineAdvance(context: context, input: input)
        guard size > 0, bodyCap > 0, advance > 0 else { return nil }
        let lines = settings.initialLines
        let target = CGFloat(lines - 1) * advance + bodyCap
        let capFont = CTFontCreateCopyWithAttributes(bodyFont, size * target / bodyCap, nil, nil)
        let text = paragraph.string as NSString
        let letterLine = Self.drawingLine(text.substring(with: unit.letter), font: capFont)
        let ink = CTLineGetImageBounds(letterLine, nil)
        guard !ink.isNull, ink.width > 0 else { return nil }
        let letterWidth = CGFloat(CTLineGetTypographicBounds(letterLine, nil, nil, nil))
        let ascent = CTFontGetAscent(bodyFont)
        let descent = CTFontGetDescent(bodyFont)

        var prefixLine: CTLine?
        var prefixWidth: CGFloat = 0
        if unit.prefix.length > 0 {
            let line = Self.drawingLine(text.substring(with: unit.prefix), font: bodyFont)
            prefixLine = line
            prefixWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        let hang = prefixLine != nil && settings.hangingPunctuation && prefixWidth <= CGFloat(settings.horizontalMargin) - 2
        let prefixX: CGFloat = hang ? -prefixWidth : 0
        let letterStart: CGFloat = hang ? 0 : prefixWidth

        var pieces: [InitialPlacement.Piece] = []
        var bounds: CGRect
        var wrap: CGFloat = 0
        var raisedAdvance: CGFloat = 0
        var raisedAscent: CGFloat = 0
        switch kind {
        case .dropped:
            // Буква — от края колонки (без её собственного поля слева), база — на N-й строке.
            let origin = CGPoint(x: letterStart - ink.minX, y: -CGFloat(lines - 1) * advance)
            pieces.append(.init(line: letterLine, offset: origin))
            bounds = ink.offsetBy(dx: origin.x, dy: origin.y)
            wrap = (origin.x + ink.maxX + size * 0.3).rounded(.up)
        case .raised:
            pieces.append(.init(line: letterLine, offset: CGPoint(x: letterStart, y: 0)))
            bounds = ink.offsetBy(dx: letterStart, dy: 0)
            raisedAdvance = letterStart + letterWidth
            raisedAscent = max(ink.maxY + size * 0.1, ascent)
        }
        if let prefixLine {
            pieces.insert(.init(line: prefixLine, offset: CGPoint(x: prefixX, y: 0)), at: 0)
            bounds = bounds.union(CGRect(x: prefixX, y: -descent, width: prefixWidth, height: ascent + descent))
        }
        return InitialPlacement(
            kind: kind, lines: lines, pieces: pieces, bounds: bounds, wrapWidth: wrap,
            lineAdvance: advance, bodyCapHeight: bodyCap, advance: raisedAdvance, ascent: raisedAscent,
            bodyAscent: ascent, bodyDescent: descent
        )
    }

    /// Строка для отрисовки куска буквицы: цвет — из контекста, как у текста.
    static func drawingLine(_ text: String, font: CTFont) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]))
    }

    /// Шаг базовых линий абзаца — меряем у CoreText, а не считаем: множитель
    /// интерлиньяжа он применяет по-своему.
    fileprivate func lineAdvance(context: Context, input: Input) -> CGFloat {
        var plain = context
        plain.spaceBefore = 0
        plain.spaceAfter = 0
        plain.firstLineIndent = 0
        plain.marginLeading = 0
        plain.marginTrailing = 0
        var attributes = attributes(for: plain)
        attributes[NSAttributedString.Key(kCTParagraphStyleAttributeName as String)] =
            paragraphStyle(for: plain, columnWidth: 1000, wordWise: input.wordWise)
        let sample = NSAttributedString(string: "Ж\u{2028}Ж\u{2028}Ж", attributes: attributes)
        let framesetter = CTFramesetterCreateWithAttributedString(sample)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(), CGPath(rect: CGRect(x: 0, y: 0, width: 1000, height: 1000), transform: nil), nil
        )
        guard (CTFrameGetLines(frame) as? [CTLine])?.count == 3 else { return 0 }
        var origins = [CGPoint](repeating: .zero, count: 3)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 3), &origins)
        return (origins[0].y - origins[2].y) / 2
    }

    /// Капитель: первые слова (до знака препинания, не больше трёх) или первая
    /// строка. Первую строку подбираем: капитель шире строчных, и слово, которое
    /// влезало строчными, может уехать — тогда капителью набираем на слово меньше.
    fileprivate func applyOpeningSmallCaps(
        _ paragraph: NSMutableAttributedString, from start: Int, mode: OpeningSmallCaps,
        wrap: CGFloat, context: Context, input: Input
    ) {
        let text = paragraph.string as NSString
        var limit = text.length
        // Вставленный перевод (ADR-050) капителью не набирается.
        paragraph.enumerateAttribute(translationAttributeName, in: NSRange(location: 0, length: text.length)) { value, range, stop in
            if value != nil {
                limit = range.location
                stop.pointee = true
            }
        }
        let ends = OpeningText.wordEnds(in: text, from: start, limit: 40).filter { $0 <= limit }
        guard !ends.isEmpty else { return }
        var count = 0
        switch mode {
        case .off:
            return
        case .words:
            var wordStart = start
            for end in ends {
                count += 1
                if count == 3 || OpeningText.endsPhrase(text, wordEnd: end, wordStart: wordStart) { break }
                wordStart = end
            }
        case .line:
            let emSize = settings.fontSize * context.fontScale
            let indents = context.marginLeading + context.marginTrailing + (context.firstLineIndent ?? 0)
            let width = CGFloat(input.columnWidth - indents * emSize) - wrap
            guard width > 20 else { return }
            let plain = Self.firstLineLength(paragraph, width: width)
            count = ends.filter { $0 <= plain }.count
            while count > 0 {
                let trial = NSMutableAttributedString(attributedString: paragraph)
                SmallCaps.apply(to: trial, range: NSRange(location: start, length: ends[count - 1] - start))
                if Self.firstLineLength(trial, width: width) >= ends[count - 1] { break }
                count -= 1
            }
        }
        guard count > 0 else { return }
        SmallCaps.apply(to: paragraph, range: NSRange(location: start, length: ends[count - 1] - start))
    }

    private static func firstLineLength(_ paragraph: NSAttributedString, width: CGFloat) -> Int {
        let typesetter = CTTypesetterCreateWithAttributedString(paragraph)
        return CTTypesetterSuggestLineBreak(typesetter, 0, Double(width))
    }

    /// Украшение под заголовком главы: место под него — интервалом после заголовка.
    fileprivate func ornamentMark() -> OrnamentMark {
        let kind = settings.chapterOrnament
        let size = CGFloat(settings.fontSize)
        var glyph: CTLine?
        if kind == .asterism || kind == .fleuron,
           let font = attributes(for: Context())[NSAttributedString.Key(kCTFontAttributeName as String)] {
            glyph = Self.drawingLine(kind == .asterism ? "⁂" : "❦", font: font as! CTFont)
        }
        return OrnamentMark(kind: kind, gap: (size * 2.2).rounded(), glyph: glyph, ruleWidth: (size * 3.5).rounded())
    }

    // MARK: - Таблицы

    /// Таблица двумя способами. Если колонки по ширине содержимого помещаются в
    /// колонку текста — строка таблицы становится абзацем, ячейки разделены
    /// табуляцией с позициями по колонкам: выглядит таблицей, а текст остаётся
    /// текстом (поиск, выделение, чтение вслух). Если не помещаются — каждая
    /// строка становится карточкой: первая ячейка заголовком, остальные
    /// «Заголовок колонки: значение». Узкая колонка на телефоне так читается
    /// лучше, чем таблица с переносами в каждой ячейке.
    fileprivate func emitTable(_ children: [DocumentNode], attrs: NodeAttributes, context: Context, state: inout State) {
        state.flushParagraph(context: context, builder: self)
        if let id = attrs.id { state.anchors[id] = state.string.length }

        let rows: [(attrs: NodeAttributes, cells: [(header: Bool, attrs: NodeAttributes, children: [DocumentNode])])] =
            children.compactMap { row in
                guard case .block(.tableRow, let rowAttrs, let cells) = row else { return nil }
                let parsed = cells.compactMap { cell -> (Bool, NodeAttributes, [DocumentNode])? in
                    guard case .block(.tableCell(let header), let cellAttrs, let content) = cell else { return nil }
                    return (header, cellAttrs, content)
                }
                return parsed.isEmpty ? nil : (rowAttrs, parsed.map { (header: $0.0, attrs: $0.1, children: $0.2) })
            }
        guard !rows.isEmpty else { return }
        let columns = rows.map(\.cells.count).max() ?? 0
        let headerRow = rows.first.flatMap { row in row.cells.allSatisfy(\.header) ? row : nil }

        var base = context
        base.alignment = .leading
        base.firstLineIndent = 0
        base.spaceBefore = 0
        base.spaceAfter = 0.25
        base.role = .table
        let emSize = settings.fontSize * context.fontScale
        let gap = CGFloat(1.2 * emSize)
        let available = CGFloat(state.input.columnWidth) - CGFloat((context.marginLeading + context.marginTrailing) * emSize)

        // Ширина колонки — самая широкая ячейка в одну строку.
        var widths = [CGFloat](repeating: 0, count: columns)
        for row in rows {
            for (index, cell) in row.cells.enumerated() {
                var cellContext = base
                if cell.header { cellContext.bold = true }
                widths[index] = max(widths[index], measure(cell.children, context: cellContext))
            }
        }
        let total = widths.reduce(0, +) + gap * CGFloat(max(columns - 1, 0))
        let fitsAsGrid = columns >= 2 && total <= available

        if fitsAsGrid {
            var stops: [CGFloat] = []
            var position = CGFloat(context.marginLeading * emSize)
            for width in widths.dropLast() {
                position += width + gap
                stops.append(position)
            }
            for (rowIndex, row) in rows.enumerated() {
                var rowContext = base
                rowContext.tabStops = stops
                rowContext.atomic = true
                if rowIndex == 0 { rowContext.spaceBefore = 0.5 }
                if rowIndex == rows.count - 1 { rowContext.spaceAfter = 0.7 }
                let isHeader = row.cells.allSatisfy(\.header)
                if isHeader {
                    rowContext.bold = true
                    rowContext.keepWithNext = true
                    rowContext.spaceAfter = 0.4
                }
                state.flushParagraph(context: rowContext, builder: self)
                if let id = row.attrs.id { state.anchors[id] = state.string.length }
                for (index, cell) in row.cells.enumerated() {
                    if index > 0 { state.appendLiteral("\t", context: rowContext, builder: self) }
                    var cellContext = rowContext
                    if cell.header { cellContext.bold = true }
                    if let id = cell.attrs.id { state.anchors[id] = state.string.length + state.paragraph.length }
                    emitInlineContent(cell.children, context: cellContext, state: &state)
                }
                state.flushParagraph(context: rowContext, builder: self)
            }
            return
        }

        // Карточки.
        let dataRows = headerRow == nil ? rows[...] : rows.dropFirst()
        for (rowIndex, row) in dataRows.enumerated() {
            if let id = row.attrs.id { state.anchors[id] = state.string.length }
            for (index, cell) in row.cells.enumerated() {
                var cellContext = base
                cellContext.spaceAfter = 0.15
                if index == 0 {
                    cellContext.bold = true
                    cellContext.keepWithNext = row.cells.count > 1
                    cellContext.spaceBefore = rowIndex == 0 ? 0.5 : 0.7
                } else {
                    cellContext.marginLeading = context.marginLeading + 1
                }
                if rowIndex == dataRows.count - 1, index == row.cells.count - 1 { cellContext.spaceAfter = 0.7 }
                state.flushParagraph(context: cellContext, builder: self)
                if let id = cell.attrs.id { state.anchors[id] = state.string.length }
                if index > 0, let headerRow, headerRow.cells.indices.contains(index) {
                    var labelContext = cellContext
                    labelContext.bold = false
                    labelContext.italic = true
                    emitInlineContent(headerRow.cells[index].children, context: labelContext, state: &state)
                    state.appendLiteral(": ", context: labelContext, builder: self)
                }
                emitInlineContent(cell.children, context: cellContext, state: &state)
                state.flushParagraph(context: cellContext, builder: self)
            }
        }
    }

    /// Содержимое ячейки — в текущий абзац, без собственного абзаца.
    private func emitInlineContent(_ children: [DocumentNode], context: Context, state: inout State) {
        for child in children {
            switch child {
            case .text(let raw): state.append(text: raw, context: context, builder: self)
            case .inline(let kind, let grandchildren): emitInline(kind: kind, children: grandchildren, context: context, state: &state)
            case .block(_, _, let inner): emitInlineContent(inner, context: context, state: &state)
            // В ячейке таблицы формула всегда в строке: абзацем она разорвала бы строку таблицы.
            case .math(let formula): emitMath(formula, forceInline: true, context: context, state: &state)
            case .image, .rule: break
            }
        }
    }

    /// Ширина содержимого ячейки в одну строку.
    private func measure(_ children: [DocumentNode], context: Context) -> CGFloat {
        let text = TextNormalizer.normalize(children.map(\.plainText).joined())
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return 0 }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes(for: context)))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)).rounded(.up)
    }

    /// Блок, который целиком становится одним абзацем.
    fileprivate func emitLeaf(_ children: [DocumentNode], attrs: NodeAttributes, context: Context, state: inout State) {
        state.flushParagraph(context: context, builder: self)
        state.afterDisplayFormula = false
        if let id = attrs.id { state.anchors[id] = state.string.length }
        for child in children {
            switch child {
            case .text(let raw): state.append(text: raw, context: context, builder: self)
            case .inline(let kind, let grandchildren):
                emitInline(kind: kind, children: grandchildren, context: context, state: &state)
            case .image(let ref, let alt, _):
                emitImage(ref, alt: alt, context: context, state: &state)
            case .math(let formula):
                emitMath(formula, context: context, state: &state)
            case .block, .rule:
                emitBlocks([child], context: context, state: &state)
            }
        }
        state.flushParagraph(context: context, builder: self)
    }

    fileprivate func emitInline(kind: InlineKind, children: [DocumentNode], context: Context, state: inout State) {
        var inner = context
        switch kind {
        case .emphasis: inner.italic = true
        case .strong: inner.bold = true
        case .code: inner.monospaced = true
        case .superscriptText, .subscriptText:
            if context.baseline == 0 { inner.fontScale = context.fontScale * 0.75 }
            inner.baseline = kind == .superscriptText ? 1 : -1
        case .footnote(let id):
            // Ссылка на сноску — верхний индекс, даже если книга забыла <sup>.
            inner.footnoteID = id
            if context.baseline == 0 {
                inner.fontScale = context.fontScale * 0.75
                inner.baseline = 1
            }
        case .link(let target):
            inner.link = target
        case .anchor(let id):
            // Якорь посреди абзаца: позиция — с учётом ещё не сброшенного абзаца.
            state.anchors[id] = state.string.length + state.paragraph.length
            return
        case .strikethrough: inner.decoration.insert(.strikethrough)
        case .underline: inner.decoration.insert(.underline)
        case .smallCaps(let all): inner.caps = all ? .allSmall : .small
        case .fontScale(let scale):
            // Как и кегль блока — только с оформлением книги: иначе размер задаёт читатель.
            if settings.respectBookStyles { inner.fontScale = context.fontScale * scale }
        }
        emitBlocks(children, context: inner, state: &state)
    }

    fileprivate func emitImage(_ ref: ResourceRef, alt: String?, context: Context, state: inout State) {
        state.flushParagraph(context: context, builder: self)
        state.finishOpeningTitle(builder: self)

        // Картинка — всегда ровно один символ-заполнитель, даже если ресурс не
        // прочитался. Иначе длина главы зависела бы от того, удалось ли загрузить
        // файл, и поиск с позицией чтения разъезжались бы с отрисовкой.
        let placed: CGSize
        if let size = state.input.imageSizes[ref.identifier], size.width > 0, size.height > 0 {
            let maxWidth = state.input.columnWidth
            let maxHeight = state.input.columnHeight * 0.92
            let scale = min(maxWidth / size.width, maxHeight / size.height, 1)
            placed = CGSize(width: size.width * scale, height: size.height * scale)
        } else {
            placed = .zero
        }

        var imageContext = context
        imageContext.alignment = .center
        imageContext.atomic = true
        imageContext.tightLines = true
        imageContext.firstLineIndent = 0
        imageContext.spaceBefore = placed == .zero ? 0 : 0.5
        imageContext.spaceAfter = placed == .zero ? 0 : 0.5
        state.appendImage(
            ImagePlacement(reference: ref, size: placed),
            accessibilityLabel: alt,
            context: imageContext,
            builder: self
        )
        state.flushParagraph(context: imageContext, builder: self)
    }

    // MARK: - Формулы (ADR-073)

    /// Формула: в строке — как слово, выключная — своим абзацем по центру. Текст
    /// формулы (TeX или линейная запись) лежит в строке скрытым за заполнителем —
    /// см. `FormulaPlacement`. Широкая формула ужимается до колонки.
    fileprivate func emitMath(_ formula: MathFormula, forceInline: Bool = false, context: Context, state: inout State) {
        let display = formula.display && !forceInline
        var mathContext = context
        if display {
            state.flushParagraph(context: context, builder: self)
            mathContext.alignment = .center
            mathContext.firstLineIndent = 0
            mathContext.atomic = true
            mathContext.tightLines = true
            mathContext.keepWithNext = false
            mathContext.spaceBefore = 0.5
            mathContext.spaceAfter = 0.5
            mathContext.baseline = 0
        }
        var placement: FormulaPlacement?
        if !state.input.textOnly {
            let emSize = settings.fontSize * mathContext.fontScale
            var laidOut = formula
            laidOut.display = display
            let box = MathLayout(fonts: fonts, size: CGFloat(emSize)).layout(laidOut)
            let available = CGFloat(state.input.columnWidth - (mathContext.marginLeading + mathContext.marginTrailing) * emSize)
            let maxHeight = CGFloat(state.input.columnHeight) * 0.9
            var scale: CGFloat = 1
            if available > 0, box.width > available { scale = available / box.width }
            let height = box.ascent + box.descent
            if maxHeight > 0, height * scale > maxHeight { scale = maxHeight / height }
            placement = FormulaPlacement(box: box, scale: scale, display: display)
        }
        state.appendFormula(Self.formulaText(formula.text), placement: placement, context: mathContext, builder: self)
        if display {
            state.paragraphIsDisplayFormula = true
            state.flushParagraph(context: mathContext, builder: self)
            state.afterDisplayFormula = true
        }
    }

    /// Текст формулы в строке: одной строкой, без знаков, которые вёрстка
    /// понимает по-своему (переводы строк, мягкий перенос, заполнитель, соединитель).
    static func formulaText(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\u{00AD}", "\u{FFFC}", "\u{2060}", "\u{FEFF}", "\u{200B}":
                continue
            case "\n", "\r", "\t", "\u{2028}", "\u{2029}", "\u{0085}", "\u{000B}", "\u{000C}":
                scalars.append(" ")
            default:
                scalars.append(scalar)
            }
        }
        let text = MathNode.collapse(String(scalars))
        return text.isEmpty ? "□" : text
    }

    // MARK: - Атрибуты

    fileprivate func attributes(for context: Context) -> [NSAttributedString.Key: Any] {
        let size = settings.fontSize * context.fontScale
        let font = fonts.font(
            family: settings.fontFamily,
            // Шрифт книги — только если читатель оставил «как в книге»; оформление
            // книги целиком выключено — контекст шрифта книги не получает вовсе.
            book: settings.bookFonts ? context.fontFamily : nil,
            size: size,
            weight: context.bold ? .bold : .regular,
            italic: context.italic,
            monospaced: context.monospaced
        )
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String):
                OpenTypeFeatures.font(font, oldstyleFigures: settings.oldstyleFigures && !context.monospaced),
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        if settings.ligatures != .standard, !context.monospaced {
            attributes[NSAttributedString.Key(kCTLigatureAttributeName as String)] = settings.ligatures.attributeValue
        }
        // Капитель книги (ADR-105) — только при типографской вёрстке: метка, по которой
        // сброс абзаца наберёт кусок капителью, когда шрифты абзаца уже известны.
        if context.caps != .normal, settings.typesetting == .typographic {
            attributes[bookSmallCapsAttributeName] = context.caps == .allSmall
        }
        // kCTSuperscriptAttributeName у большинства шрифтов ничего не сдвигает —
        // поднимаем явно, сдвигом базовой линии.
        if context.baseline != 0 {
            attributes[NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)] =
                context.baseline > 0 ? size * 0.45 : -size * 0.2
        }
        if let footnoteID = context.footnoteID {
            attributes[footnoteAttributeName] = footnoteID
        }
        if let role = context.role {
            attributes[blockRoleAttributeName] = role.rawValue
        }
        if !context.decoration.isEmpty {
            attributes[decorationAttributeName] = context.decoration.rawValue
        }
        switch context.link {
        case .internalAnchor(let target)?: attributes[linkAttributeName] = target
        case .external(let url)?: attributes[externalLinkAttributeName] = url.absoluteString
        case nil: break
        }
        return attributes
    }

    fileprivate func paragraphStyle(for context: Context, columnWidth: Double, wordWise: Bool = false) -> CTParagraphStyle {
        let emSize = settings.fontSize * context.fontScale
        var alignment: CTTextAlignment
        switch context.alignment {
        case .center: alignment = .center
        case .trailing: alignment = .right
        case .leading: alignment = .left
        case .justified: alignment = .justified
        case .inherited: alignment = settings.justified ? .justified : .left
        }
        // В узкой строке (эпиграф с большим отступом из CSS книги) выключка по
        // формату разгоняет слова вразрядку: меньше 16 кеглей — набираем влево.
        let measure = columnWidth / emSize - context.marginLeading - context.marginTrailing
        if alignment == .justified, measure < 16 { alignment = .left }

        let headIndent = CGFloat(context.marginLeading * emSize)
        // Буферы живут ровно до конца вызова: CTParagraphStyleCreate копирует значения.
        let alignmentBuffer = UnsafeMutablePointer<CTTextAlignment>.allocate(capacity: 1)
        let breakBuffer = UnsafeMutablePointer<CTLineBreakMode>.allocate(capacity: 1)
        let numbers = UnsafeMutablePointer<CGFloat>.allocate(capacity: 6)
        defer {
            alignmentBuffer.deallocate()
            breakBuffer.deallocate()
            numbers.deallocate()
        }
        alignmentBuffer.pointee = alignment
        breakBuffer.pointee = .byWordWrapping
        numbers[0] = headIndent + CGFloat((context.firstLineIndent ?? 0) * emSize)  // первая строка
        numbers[1] = headIndent
        numbers[2] = CGFloat(-context.marginTrailing * emSize)
        numbers[3] = CGFloat(context.spaceBefore * emSize)
        numbers[4] = CGFloat(context.spaceAfter * emSize)
        // Строка с картинкой остаётся плотной и при подсказках: над картинкой слов нет.
        let lineHeight = wordWise ? WordWiseLayout.lineHeightMultiple(settings.lineHeightMultiple) : settings.lineHeightMultiple
        numbers[5] = context.tightLines ? 1 : CGFloat(lineHeight)
        let tabs = context.tabStops.map { CTTextTabCreate(.left, Double($0), nil) } as CFArray
        let tabsBuffer = UnsafeMutablePointer<CFArray>.allocate(capacity: 1)
        tabsBuffer.initialize(to: tabs)
        defer { tabsBuffer.deinitialize(count: 1); tabsBuffer.deallocate() }

        var specs: [CTParagraphStyleSetting] = [
            CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignmentBuffer),
            CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: MemoryLayout<CGFloat>.size, value: numbers + 0),
            CTParagraphStyleSetting(spec: .headIndent, valueSize: MemoryLayout<CGFloat>.size, value: numbers + 1),
            CTParagraphStyleSetting(spec: .tailIndent, valueSize: MemoryLayout<CGFloat>.size, value: numbers + 2),
            CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: MemoryLayout<CGFloat>.size, value: numbers + 3),
            CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: numbers + 4),
            CTParagraphStyleSetting(spec: .lineHeightMultiple, valueSize: MemoryLayout<CGFloat>.size, value: numbers + 5),
            CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: breakBuffer),
        ]
        // Позиции табуляции — только у строк таблицы: у остальных абзацев (код в <pre>)
        // остаются системные.
        if !context.tabStops.isEmpty {
            specs.append(CTParagraphStyleSetting(spec: .tabStops, valueSize: MemoryLayout<CFArray>.size, value: tabsBuffer))
        }
        return CTParagraphStyleCreate(specs, specs.count)
    }

    /// «Опорные буквы»: первые ~40 % букв каждого слова — полужирным. Буквы и
    /// позиции не меняются, только начертание: поиск, цитаты и место чтения
    /// работают как обычно. Уже жирное и слова из одной буквы не трогаем.
    fileprivate func emboldenWordStarts(_ paragraph: NSMutableAttributedString) {
        let text = paragraph.string as NSString
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        var bold: [ObjectIdentifier: CTFont] = [:]
        var index = 0
        while index < text.length {
            guard Self.isWordCharacter(text.character(at: index)) else {
                index += 1
                continue
            }
            var end = index
            var letters: [Int] = []
            while end < text.length, Self.isWordCharacter(text.character(at: end)) || text.character(at: end) == 0x00AD {
                if text.character(at: end) != 0x00AD { letters.append(end) }
                end += 1
            }
            if letters.count >= 2 {
                let count = letters.count <= 3 ? 1 : Int((Double(letters.count) * 0.4).rounded(.up))
                let range = NSRange(location: index, length: letters[count - 1] + 1 - index)
                paragraph.enumerateAttribute(fontKey, in: range) { value, run, _ in
                    guard let value, CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { return }
                    let font = value as! CTFont
                    guard !CTFontGetSymbolicTraits(font).contains(.traitBold) else { return }
                    let key = ObjectIdentifier(font)
                    let heavy = bold[key] ?? CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitBold, .traitBold) ?? font
                    bold[key] = heavy
                    paragraph.addAttribute(fontKey, value: heavy, range: run)
                }
            }
            index = end
        }
    }

    /// В центрированном и выключенном вправо тексте переносы не нужны: дыр там
    /// не бывает, а висящий дефис заметен.
    fileprivate func allowsHyphenation(_ context: Context) -> Bool {
        guard settings.hyphenation, !context.monospaced else { return false }
        switch context.alignment {
        case .justified: return true
        case .inherited: return settings.justified
        case .center, .trailing, .leading: return false
        }
    }

    /// Мягкие переносы вставляются заранее: у CoreText нет собственного управления
    /// переносами, но по U+00AD он строку разрывает (ARCHITECTURE §4.5).
    fileprivate func hyphenate(_ text: String, language: String?) -> String {
        guard settings.hyphenation, text.count > 4 else { return text }
        let identifier = (language?.isEmpty == false ? language! : "ru")
        // Типографская вёрстка (ADR-105): словари Ляна, системный — если своего нет.
        let liang = settings.typesetting == .typographic ? LiangPatterns.forLanguage(identifier) : nil
        let locale = liang == nil ? Hyphenation.locale(for: identifier) : nil
        guard liang != nil || locale != nil else { return text }
        let shortest = liang == nil ? 6 : LiangPatterns.minimumWord

        var units = Array(text.utf16)
        var positions: [Int] = []

        // Точки переноса ищем по словам: запрос «перед индексом» на границе
        // предложения возвращает kCFNotFound и обрывает поиск на первом же знаке.
        var wordStart: Int?
        for index in 0...units.count {
            let isWord = index < units.count && Self.isWordCharacter(units[index])
            if isWord {
                if wordStart == nil { wordStart = index }
                continue
            }
            if let start = wordStart, index - start >= shortest {
                let points = liang?.points(inCompound: units[start..<index])
                    ?? Hyphenation.points(in: units[start..<index], locale: locale!, localeID: identifier)
                for point in points {
                    positions.append(start + point)
                }
            }
            wordStart = nil
        }
        guard !positions.isEmpty else { return text }

        for position in positions.sorted(by: >) where position < units.count {
            units.insert(0x00AD, at: position)
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func isWordCharacter(_ unit: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.letters.contains(scalar) || scalar == "-"
    }

    // MARK: - Состояние сборки

    fileprivate struct State {
        let input: Input
        let settings: ReaderSettings
        var string = NSMutableAttributedString()
        var breaks: [BlockBreak] = []
        var anchors: [String: Int] = [:]
        var images: [Int: ImagePlacement] = [:]
        var paragraph = NSMutableAttributedString()
        var paragraphStart: Int = 0
        var markerPending: String?
        var paragraphImage: ImagePlacement?
        /// Формулы (ADR-073): есть ли в главе, в текущем абзаце, абзац — выключная
        /// формула, предыдущий абзац был выключной формулой (продолжение — без отступа).
        var hasFormulas = false
        var paragraphHasFormula = false
        var paragraphIsDisplayFormula = false
        var afterDisplayFormula = false
        /// Режим перевода: по каким кускам искать перевод (и собирать ключи).
        var unitGranularity: TranslationGranularity?
        var units: [String] = []
        private var seenUnits: Set<String> = []
        var translationRanges: [NSRange] = []
        /// Начало главы (ADR-090): где мы относительно заголовка и первого абзаца.
        var openingPhase: OpeningPhase = .start
        /// Что сделать с абзацем, который сбросится следующим.
        var openingRequest: OpeningRequest?
        /// Последний абзац заголовка начала главы — под ним украшение.
        var openingTitle: (range: NSRange, context: Context)?
        var ornamentDecided = false
        var ornamentSuppressed = false
        var ornamentPlaced = false
        var openingSink: CGFloat = 0
        var keepBookInitials = false
        var chapterHasBookInitials = false
        var bookInitialPending = false
        var hasInitials = false
        /// Строки стихов (ADR-105): номер границы блока и есть ли промежуток до и после.
        var verseBreaks: [(index: Int, gapBefore: Bool, gapAfter: Bool)] = []

        init(input: Input, settings: ReaderSettings) {
            self.input = input
            self.settings = settings
        }

        /// Строфа держится вместе (ADR-105): строка стиха, за которой без промежутка идёт
        /// следующая строка, не остаётся последней на странице — пагинатор уводит
        /// строфу на следующую целиком, если та на ней поместится.
        mutating func keepStanzasTogether() {
            for (current, next) in zip(verseBreaks, verseBreaks.dropFirst())
            where next.index == current.index + 1 && !current.gapAfter && !next.gapBefore {
                breaks[current.index].keepWithNext = true
            }
        }

        /// Капитель книги (ADR-105) по меткам, которые поставили атрибуты контекста.
        static func applyBookSmallCaps(_ paragraph: NSMutableAttributedString) {
            let whole = NSRange(location: 0, length: paragraph.length)
            var pieces: [(NSRange, Bool)] = []
            paragraph.enumerateAttribute(bookSmallCapsAttributeName, in: whole) { value, range, _ in
                if let all = value as? Bool { pieces.append((range, all)) }
            }
            guard !pieces.isEmpty else { return }
            paragraph.removeAttribute(bookSmallCapsAttributeName, range: whole)
            for (range, all) in pieces { SmallCaps.applyBook(to: paragraph, range: range, all: all) }
        }

        /// Текст как есть, без нормализации: табуляция между ячейками таблицы.
        mutating func appendLiteral(_ text: String, context: Context, builder: AttributedBuilder) {
            paragraph.append(NSAttributedString(
                string: text,
                attributes: input.textOnly ? [:] : builder.attributes(for: context)
            ))
        }

        mutating func append(text raw: String, context: Context, builder: AttributedBuilder) {
            // В моноширинном блоке переводы строк — часть содержимого: схлопывать их
            // нельзя, но и абзацем каждая строка не является.
            let normalized = context.monospaced
                ? raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\u{2028}")
                : TextNormalizer.normalize(raw)
            guard !normalized.isEmpty else { return }
            var piece = normalized
            if paragraph.length == 0, let marker = markerPending {
                piece = marker + piece
                markerPending = nil
            } else if paragraph.length == 0, piece.hasPrefix(" ") {
                piece.removeFirst()
            }
            guard !piece.isEmpty else { return }
            let hyphenated = builder.allowsHyphenation(context)
                ? builder.hyphenate(piece, language: context.lang)
                : piece
            let start = paragraph.length
            paragraph.append(NSAttributedString(
                string: hyphenated,
                attributes: input.textOnly ? [:] : builder.attributes(for: context)
            ))
            if !input.textOnly, hyphenated.utf16.contains(where: { $0 == 0x0301 || $0 == 0x0300 }) {
                StressMarks.fix(paragraph, range: NSRange(location: start, length: paragraph.length - start))
            }
        }

        mutating func appendImage(
            _ placement: ImagePlacement,
            accessibilityLabel: String?,
            context: Context,
            builder: AttributedBuilder
        ) {
            let callbacks = CTRunDelegateCallbacks(
                version: kCTRunDelegateCurrentVersion,
                dealloc: { pointer in pointer.deallocate() },
                getAscent: { pointer in pointer.assumingMemoryBound(to: CGSize.self).pointee.height },
                getDescent: { _ in 0 },
                getWidth: { pointer in pointer.assumingMemoryBound(to: CGSize.self).pointee.width }
            )
            let storage = UnsafeMutablePointer<CGSize>.allocate(capacity: 1)
            storage.initialize(to: placement.size)
            guard let delegate = withUnsafePointer(to: callbacks, { pointer in
                CTRunDelegateCreate(pointer, storage)
            }) else {
                storage.deallocate()
                return
            }
            var attributes = builder.attributes(for: context)
            attributes[NSAttributedString.Key(kCTRunDelegateAttributeName as String)] = delegate
            attributes[imageAttributeName] = placement.reference.identifier
            if let accessibilityLabel, !accessibilityLabel.isEmpty {
                attributes[imageAltAttributeName] = accessibilityLabel
            }
            paragraphImage = placement
            paragraph.append(NSAttributedString(string: "\u{FFFC}", attributes: attributes))
        }

        mutating func appendFormula(_ text: String, placement: FormulaPlacement?, context: Context, builder: AttributedBuilder) {
            if paragraph.length == 0, let marker = markerPending {
                appendLiteral(marker, context: context, builder: builder)
                markerPending = nil
            }
            hasFormulas = true
            paragraphHasFormula = true
            guard !input.textOnly, let placement, let delegate = placement.makeDelegate() else {
                paragraph.append(NSAttributedString(string: text, attributes: input.textOnly ? [:] : builder.attributes(for: context)))
                return
            }
            let delegateKey = NSAttributedString.Key(kCTRunDelegateAttributeName as String)
            var base = builder.attributes(for: context)
            base[formulaAttributeName] = placement
            var head = base
            head[delegateKey] = delegate
            head[formulaHeadAttributeName] = true
            paragraph.append(NSAttributedString(string: "\u{FFFC}", attributes: head))
            var hidden = base
            if let zero = FormulaPlacement.hiddenDelegate { hidden[delegateKey] = zero }
            var joined = String.UnicodeScalarView()
            for character in text {
                joined.append("\u{2060}")
                joined.append(contentsOf: character.unicodeScalars)
            }
            paragraph.append(NSAttributedString(string: String(joined), attributes: hidden))
        }

        /// Абзац-заголовок начала главы только что сброшен.
        mutating func markOpeningTitle(context: Context, from location: Int) {
            guard openingPhase != .done, let first = breaks.first(where: { $0.location >= location }) else { return }
            openingPhase = .titled
            openingTitle = (NSRange(location: first.location, length: first.length), context)
        }

        /// Заголовок начала главы кончился: под последним его абзацем — украшение.
        mutating func finishOpeningTitle(builder: AttributedBuilder) {
            guard openingPhase == .titled, let title = openingTitle, !ornamentDecided else { return }
            ornamentDecided = true
            guard settings.chapterOpening, settings.chapterOrnament != .none, !ornamentSuppressed, !input.textOnly else { return }
            let mark = builder.ornamentMark()
            var spaced = title.context
            spaced.spaceAfter += Double(mark.gap) / (settings.fontSize * spaced.fontScale)
            string.addAttribute(
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String),
                value: builder.paragraphStyle(for: spaced, columnWidth: input.columnWidth, wordWise: input.wordWise),
                range: title.range
            )
            string.addAttribute(ornamentAttributeName, value: mark, range: title.range)
            ornamentPlaced = true
        }

        mutating func flushParagraph(context: Context, builder: AttributedBuilder) {
            guard paragraph.length > 0 else { return }
            defer {
                paragraphHasFormula = false
                paragraphIsDisplayFormula = false
            }
            let location = string.length
            // Строка перед ручным переводом (<br>) при выключке по формату растягивается
            // на всю ширину — вразрядку. Такой абзац — адрес, письмо, стих: ровняем влево.
            var context = context
            if paragraph.string.contains("\u{2028}"),
               context.alignment == .justified || (context.alignment == .inherited && settings.justified) {
                context.alignment = .leading
            }
            // Продолжение абзаца после выключной формулы («где x — …») — без красной строки.
            if afterDisplayFormula, !paragraphIsDisplayFormula {
                if !context.inListItem { context.firstLineIndent = 0 }
                afterDisplayFormula = false
            }
            let hasImage = paragraphImage != nil
            if let placement = paragraphImage {
                images[location] = placement
                paragraphImage = nil
            }
            if settings.bionic, !input.textOnly, !context.monospaced {
                builder.emboldenWordStarts(paragraph)
            }
            // Перевод после предложений и значки скрытых переводов встают внутрь
            // абзаца — до стиля абзаца, чтобы стиль лёг и на них (ADR-050).
            let below = hasImage || paragraphIsDisplayFormula ? nil : interleave(context: context, location: location, builder: builder)
            if !input.textOnly { Self.applyBookSmallCaps(paragraph) }
            // Буквица и капитель начала главы (ADR-090) — после вставок перевода:
            // первая строка меряется такой, какой её нарисуют.
            if let request = openingRequest {
                openingRequest = nil
                if !input.textOnly, !hasImage,
                   builder.decorateOpening(paragraph, request: request, context: context, input: input) {
                    hasInitials = true
                }
            }
            // Интервалы (ADR-112) — после буквицы: её знаки скрыты и ширины не получают.
            if !input.textOnly, settings.hasSpacing {
                TextSpacing.apply(to: paragraph, letter: settings.letterSpacing, word: settings.wordSpacing)
            }
            if !input.textOnly {
                paragraph.addAttribute(
                    NSAttributedString.Key(kCTParagraphStyleAttributeName as String),
                    value: builder.paragraphStyle(for: context, columnWidth: input.columnWidth, wordWise: input.wordWise),
                    range: NSRange(location: 0, length: paragraph.length)
                )
            }
            string.append(paragraph)
            string.append(NSAttributedString(
                string: "\n",
                attributes: input.textOnly ? [:] : builder.attributes(for: context)
            ))
            breaks.append(BlockBreak(
                location: location,
                length: string.length - location,
                hard: false,
                keepWithNext: context.keepWithNext,
                atomic: context.atomic || images[location] != nil
            ))
            if context.verse {
                verseBreaks.append((breaks.count - 1, context.spaceBefore > 0, context.spaceAfter > 0))
            }
            if let below { appendTranslationParagraph(below, context: context, builder: builder) }
            paragraph = NSMutableAttributedString()
            paragraphStart = string.length
        }

        // MARK: Перевод (ADR-050)

        /// Ключи кусков абзаца и вставки перевода внутрь него. Возвращает перевод,
        /// который надо поставить отдельным абзацем под этим (режим «после абзаца»).
        private mutating func interleave(
            context: Context, location: Int, builder: AttributedBuilder
        ) -> (key: String, text: String)? {
            guard let granularity = unitGranularity, !context.monospaced, context.tabStops.isEmpty else { return nil }
            // Текст абзаца без мягких переносов и карта «знак читателя → позиция в абзаце».
            let raw = paragraph.string as NSString
            var units: [unichar] = []
            var map: [Int] = []
            units.reserveCapacity(raw.length)
            map.reserveCapacity(raw.length + 1)
            for index in 0..<raw.length where raw.character(at: index) != 0x00AD {
                // Заполнитель и соединители формулы — не текст: ключ должен совпасть с текстовой сборкой.
                if paragraphHasFormula, raw.character(at: index) == FormulaPlacement.joiner
                    || raw.character(at: index) == FormulaPlacement.placeholder { continue }
                units.append(raw.character(at: index))
                map.append(index)
            }
            map.append(raw.length)
            let plain = String(utf16CodeUnits: units, count: units.count)
            let insert = input.textOnly ? nil : input.interlinear

            switch granularity {
            case .paragraph:
                let key = InterlinearUnits.key(plain)
                guard InterlinearUnits.isTranslatable(key) else { return nil }
                collect(key)
                guard let insert, let text = insert.translations[key], !text.isEmpty else { return nil }
                if insert.hidden.contains(key) {
                    insertPieces([(raw.length, builder.collapsedMarker(
                        key: key, context: context, layout: insert.layout, leadingSpace: true, trailingSpace: false
                    ))], location: location)
                    return nil
                }
                return (key, text)

            case .sentence:
                var pieces: [(at: Int, text: NSAttributedString)] = []
                let plainString = plain as NSString
                for range in InterlinearUnits.sentences(in: plain) {
                    let key = InterlinearUnits.key(plainString.substring(with: range))
                    guard InterlinearUnits.isTranslatable(key) else { continue }
                    collect(key)
                    guard let insert, let text = insert.translations[key], !text.isEmpty else { continue }
                    let at = map[range.location + range.length]
                    let leading = at > 0 && !Self.isSpace(raw.character(at: at - 1))
                    let trailing = at < raw.length
                    if insert.hidden.contains(key) {
                        pieces.append((at, builder.collapsedMarker(
                            key: key, context: context, layout: insert.layout, leadingSpace: leading, trailingSpace: trailing
                        )))
                    } else {
                        let body = (leading ? " " : "") + builder.translationText(text, layout: insert.layout, context: context)
                            + (trailing ? " " : "")
                        pieces.append((at, NSAttributedString(
                            string: body,
                            attributes: builder.translationAttributes(for: context, layout: insert.layout, key: key)
                        )))
                    }
                }
                insertPieces(pieces, location: location)
                return nil
            }
        }

        private mutating func collect(_ key: String) {
            guard seenUnits.insert(key).inserted else { return }
            units.append(key)
        }

        /// Вставить куски перевода в абзац (позиции — в абзаце до вставки, по
        /// возрастанию). Якоря внутри абзаца сдвигаются вслед за текстом.
        private mutating func insertPieces(_ pieces: [(at: Int, text: NSAttributedString)], location: Int) {
            guard !pieces.isEmpty else { return }
            let originalLength = paragraph.length
            let rebuilt = NSMutableAttributedString()
            var cursor = 0
            for piece in pieces {
                if piece.at > cursor {
                    rebuilt.append(paragraph.attributedSubstring(from: NSRange(location: cursor, length: piece.at - cursor)))
                }
                translationRanges.append(NSRange(location: location + rebuilt.length, length: piece.text.length))
                rebuilt.append(piece.text)
                cursor = max(cursor, piece.at)
            }
            if cursor < originalLength {
                rebuilt.append(paragraph.attributedSubstring(from: NSRange(location: cursor, length: originalLength - cursor)))
            }
            for (id, value) in anchors where value > location && value <= location + originalLength {
                let inParagraph = value - location
                let shift = pieces.filter { $0.at <= inParagraph }.reduce(0) { $0 + $1.text.length }
                anchors[id] = value + shift
            }
            paragraph = rebuilt
        }

        /// Перевод абзаца — своим абзацем под оригиналом: мельче, с отступом слева.
        private mutating func appendTranslationParagraph(
            _ translation: (key: String, text: String), context: Context, builder: AttributedBuilder
        ) {
            guard let layout = input.interlinear?.layout else { return }
            let location = string.length
            var style = context
            style.fontScale = context.fontScale * InterlinearLayout.fontScale
            style.firstLineIndent = 0
            style.marginLeading = context.marginLeading / InterlinearLayout.fontScale + 1
            style.marginTrailing = context.marginTrailing / InterlinearLayout.fontScale
            style.spaceBefore = 0.15
            style.spaceAfter = max(context.spaceAfter / InterlinearLayout.fontScale, 0.8)
            style.keepWithNext = false
            style.atomic = false
            style.tightLines = false
            let body = NSMutableAttributedString(
                string: builder.translationText(translation.text, layout: layout, context: context) + "\n",
                attributes: builder.translationAttributes(for: context, layout: layout, key: translation.key)
            )
            body.addAttribute(
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String),
                value: builder.paragraphStyle(for: style, columnWidth: input.columnWidth),
                range: NSRange(location: 0, length: body.length)
            )
            string.append(body)
            translationRanges.append(NSRange(location: location, length: body.length))
            breaks.append(BlockBreak(location: location, length: body.length))
        }

        private static func isSpace(_ unit: unichar) -> Bool {
            unit == 0x20 || unit == 0x00A0 || unit == 0x0A || unit == 0x2028 || unit == 0x09
        }
    }

    // MARK: - Оформление перевода

    /// Атрибуты вставленного перевода: мельче оригинала, курсив по выбору, без
    /// ссылок и сносок; значение атрибута перевода — исходный кусок.
    fileprivate func translationAttributes(
        for context: Context, layout: InterlinearLayout, key: String
    ) -> [NSAttributedString.Key: Any] {
        var inner = context
        inner.fontScale = context.fontScale * InterlinearLayout.fontScale
        inner.bold = false
        if layout.appearance == .italic { inner.italic = true }
        inner.baseline = 0
        inner.footnoteID = nil
        inner.link = nil
        var result = attributes(for: inner)
        result[translationAttributeName] = key
        if layout.appearance == .accent { result[translationAccentAttributeName] = true }
        return result
    }

    /// Значок скрытого перевода: тап по нему показывает перевод снова.
    fileprivate func collapsedMarker(
        key: String, context: Context, layout: InterlinearLayout, leadingSpace: Bool, trailingSpace: Bool
    ) -> NSAttributedString {
        var attributes = translationAttributes(for: context, layout: layout, key: key)
        attributes[translationCollapsedAttributeName] = true
        // Неразрывный пробел: значок не уезжает на строку один.
        let text = (leadingSpace ? "\u{00A0}" : "") + "⋯" + (trailingSpace ? " " : "")
        return NSAttributedString(string: text, attributes: attributes)
    }

    /// Текст перевода: пробелы и переводы строк нормализованы, переносы — по языку перевода.
    fileprivate func translationText(_ raw: String, layout: InterlinearLayout, context: Context) -> String {
        let text = TextNormalizer.normalize(raw.replacingOccurrences(of: "\n", with: " "))
            .trimmingCharacters(in: .whitespaces)
        return allowsHyphenation(context) ? hyphenate(text, language: layout.targetLanguage) : text
    }
}

/// Точки переноса в слове по системному словарю — для тех, кому мягкие переносы
/// главы не годятся: быстрое чтение (ADR-079) дробит длинное слово по слогам и
/// там, где вёрстка переносов не ставила (выключка влево, переносы выключены).
public enum WordHyphenation {
    /// Позиции (UTF-16) внутри слова, перед которыми можно перенести, по возрастанию.
    /// Пусто — словаря для языка нет или слово не делится.
    public static func points(in word: String, language: String?) -> [Int] {
        let identifier = language?.isEmpty == false ? language! : "ru"
        let units = Array(word.utf16)
        guard units.count >= 4, let locale = Hyphenation.locale(for: identifier) else { return [] }
        return Hyphenation.points(in: units[...], locale: locale, localeID: identifier)
            .filter { $0 > 0 && $0 < units.count }
            .sorted()
    }
}

enum Hyphenation {
    private static let cache = LockedBox<[String: CFLocale?]>([:])

    /// Точки переноса по словам. Словарный запрос дорогой, а слова в книге
    /// повторяются: без кэша переносы съедали ~90% сборки главы.
    ///
    /// Кэш компактный (ADR-068): ключ — 64-битный хеш локали и слова, значение — маска точек
    /// в одном слове машины (слово до 62 знаков, бит 63 — «искали»). Пара «строка → массив»
    /// стоила ~200 байт на слово, и после индексации «Войны и мира» кэш держал ~20 МБ;
    /// теперь ~24 байта. Столкновение хешей дало бы лишний мягкий перенос в одном слове.
    private static let words = LockedBox<[UInt64: UInt64]>([:])
    private static let wordLimit = 200_000
    private static let searched: UInt64 = 1 << 63
    /// Кэш можно собрать заново: при нехватке памяти он пустеет.
    private static let pressure = MemoryPressure.shared.observe { event in
        if case .warning = event { words.mutate { $0.removeAll() } }
    }

    static func points(in word: ArraySlice<UInt16>, locale: CFLocale, localeID: String) -> [Int] {
        _ = pressure
        let length = word.count
        let cacheable = length <= 62
        var key: UInt64 = 0xcbf2_9ce4_8422_2325
        if cacheable {
            for byte in localeID.utf8 { key = (key ^ UInt64(byte)) &* 0x100_0000_01b3 }
            key = (key ^ 0xFFFF) &* 0x100_0000_01b3
            for unit in word { key = (key ^ UInt64(unit)) &* 0x100_0000_01b3 }
            if let mask = words.read({ $0[key] }) { return decode(mask, length: length) }
        }

        let source = String(decoding: word, as: UTF16.self) as CFString
        var points: [Int] = []
        var index = length
        while index > 1 {
            let location = CFStringGetHyphenationLocationBeforeIndex(
                source, index, CFRange(location: 0, length: length), 0, locale, nil
            )
            guard location != kCFNotFound, location > 0, location < index else { break }
            points.append(location)
            index = location
        }
        if cacheable {
            var mask = searched
            for point in points where point < 63 { mask |= 1 << UInt64(point) }
            words.mutate { cache in
                if cache.count >= wordLimit { cache.removeAll(keepingCapacity: true) }
                cache[key] = mask
            }
        }
        return points
    }

    /// Точки по убыванию — как их отдаёт словарь.
    private static func decode(_ mask: UInt64, length: Int) -> [Int] {
        var points: [Int] = []
        var point = min(length, 62)
        while point > 0 {
            if mask & (1 << UInt64(point)) != 0 { points.append(point) }
            point -= 1
        }
        return points
    }

    static func locale(for identifier: String) -> CFLocale? {
        if let cached = cache.value[identifier] { return cached }
        let candidate = Locale(identifier: identifier) as CFLocale
        let resolved: CFLocale? = CFStringIsHyphenationAvailableForLocale(candidate) ? candidate : nil
        cache.mutate { $0[identifier] = resolved }
        return resolved
    }
}

/// Мелкий потокобезопасный ящик: кэш локалей общий, а вёрстка идёт и с фоновых задач.
final class LockedBox<Value>: @unchecked Sendable {
    private var storage: Value
    private let lock = NSLock()

    init(_ value: Value) { storage = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// Чтение под замком, без копии значения: мутация в другом потоке не заставит копировать словарь.
    func read<Result>(_ body: (Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(storage)
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
