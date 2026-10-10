import CoreGraphics
import CoreText
import Foundation
import MBookDomain

/// Сверстанная формула MathML (ADR-073): размеры и что рисовать. Координаты — от
/// начала базовой линии формулы, ось Y вверх, как в CoreText. Растра нет: формула
/// рисуется при отрисовке страницы цветом текста текущей темы, поэтому ночная тема
/// и смена темы не требуют перевёрстки. Объект после сборки не меняется —
/// отсюда `@unchecked Sendable` (внутри `CTLine` и `CGPath`).
public final class MathBox: @unchecked Sendable {
    public let width: CGFloat
    public let ascent: CGFloat
    public let descent: CGFloat
    let items: [MathItem]

    init(width: CGFloat, ascent: CGFloat, descent: CGFloat, items: [MathItem]) {
        func finite(_ value: CGFloat) -> CGFloat { value.isFinite ? max(value, 0) : 0 }
        self.width = finite(width)
        self.ascent = finite(ascent)
        self.descent = finite(descent)
        self.items = items
    }

    /// Нарисовать с началом базовой линии в `origin`; `scale` — ужатие широкой формулы.
    public func draw(in context: CGContext, at origin: CGPoint, scale: CGFloat = 1, color: CGColor) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: origin.x, y: origin.y)
        if scale != 1 { context.scaleBy(x: scale, y: scale) }
        context.setFillColor(color)
        context.setStrokeColor(color)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for item in items {
            switch item {
            case .text(let line, let position):
                context.textPosition = position
                CTLineDraw(line, context)
            case .scaledText(let line, let position, let factor):
                context.saveGState()
                context.translateBy(x: position.x, y: position.y)
                context.scaleBy(x: factor.width, y: factor.height)
                context.textPosition = .zero
                CTLineDraw(line, context)
                context.restoreGState()
            case .rule(let rect):
                context.fill(rect)
            case .stroke(let path, let width):
                context.setLineWidth(width)
                context.addPath(path)
                context.strokePath()
            }
        }
    }

    /// Сколько штрихов и строк внутри — для тестов.
    var itemCount: Int { items.count }
}

enum MathItem {
    case text(CTLine, CGPoint)
    /// Глиф, растянутый по высоте или ширине: стрелка над широким основанием,
    /// незнакомая растягиваемая скобка.
    case scaledText(CTLine, CGPoint, CGSize)
    case rule(CGRect)
    case stroke(CGPath, CGFloat)

    func offset(dx: CGFloat, dy: CGFloat) -> MathItem {
        switch self {
        case .text(let line, let point):
            return .text(line, CGPoint(x: point.x + dx, y: point.y + dy))
        case .scaledText(let line, let point, let factor):
            return .scaledText(line, CGPoint(x: point.x + dx, y: point.y + dy), factor)
        case .rule(let rect):
            return .rule(rect.offsetBy(dx: dx, dy: dy))
        case .stroke(let path, let width):
            var transform = CGAffineTransform(translationX: dx, y: dy)
            return .stroke(path.copy(using: &transform) ?? path, width)
        }
    }
}

/// Вёрстка MathML своими силами, без WebKit (ADR-001): упрощённые правила TeX —
/// дроби на оси, индексы, пределы над и под знаком в выключной формуле, корни,
/// растягиваемые скобки, простые таблицы. Размер — от кегля читателя.
struct MathLayout {
    /// Промежуточный блок: размеры, что рисовать и признаки для соседей.
    struct Box {
        var width: CGFloat = 0
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var items: [MathItem] = []
        /// Один знак (`x`, `2`): индексы к нему ставятся по фиксированным высотам.
        var isSimple = false
        /// Курсивная буква: верхний индекс чуть отодвигается.
        var isItalic = false
        /// Оператор: класс для интервалов в строке и признак «большого».
        var operatorClass: OperatorClass?

        mutating func place(_ other: Box, dx: CGFloat, dy: CGFloat) {
            items.append(contentsOf: other.items.map { $0.offset(dx: dx, dy: dy) })
            ascent = max(ascent, other.ascent + dy)
            descent = max(descent, other.descent - dy)
        }
    }

    enum OperatorClass {
        case relation, binary, punctuation, largeOperator, limit, fence, other
    }

    /// Стиль в точке разметки: кегль, выключная формула или в строке, уровень индексов.
    struct Style {
        var size: CGFloat
        var display: Bool
        var level: Int
        var variant: String?

        func script(_ steps: Int = 1, minimum: CGFloat) -> Style {
            var style = self
            style.display = false
            style.level += steps
            style.size = max(size * pow(0.71, CGFloat(steps)), minimum)
            return style
        }
    }

    let fonts: FontProvider
    let baseSize: CGFloat
    /// Высота оси (середина минуса) в долях кегля — по шрифту формул.
    let axisRatio: CGFloat
    let hasMathAlphabets: Bool

    init(fonts: FontProvider, size: CGFloat) {
        self.fonts = fonts
        baseSize = max(size, 1)
        let face = FontProvider.mathFace
        hasMathAlphabets = face.hasMathAlphabets
        let font = fonts.mathFont(size: Double(baseSize))
        var glyph: CGGlyph = 0
        var minus: UniChar = 0x2212
        var ratio: CGFloat = 0.25
        if CTFontGetGlyphsForCharacters(font, &minus, &glyph, 1), glyph != 0 {
            var bounds = CGRect.zero
            CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, &bounds, 1)
            if bounds.height < baseSize * 0.2, bounds.midY > 0 { ratio = bounds.midY / baseSize }
        }
        axisRatio = ratio
    }

    var minimumSize: CGFloat { baseSize * 0.5 }

    func layout(_ formula: MathFormula) -> MathBox {
        let style = Style(size: baseSize, display: formula.display, level: 0, variant: nil)
        let box = row(formula.root.children, style: style)
        return MathBox(width: box.width, ascent: box.ascent, descent: box.descent, items: box.items)
    }

    // MARK: - Разбор по элементам

    func layout(_ node: MathNode, style: Style) -> Box {
        switch node.name {
        case "mi", "mn", "mo", "mtext", "ms":
            return token(node, style: style)
        case "mrow", "math", "merror", "mpadded":
            return row(node.children, style: style)
        case "semantics":
            return node.children.first.map { layout($0, style: style) } ?? Box()
        case "maction":
            let selected = Int(node["selection"] ?? "") ?? 1
            let index = min(max(selected - 1, 0), max(node.children.count - 1, 0))
            return node.children.isEmpty ? Box() : layout(node.children[index], style: style)
        case "mphantom":
            var box = row(node.children, style: style)
            box.items = []
            return box
        case "mstyle":
            return row(node.children, style: styled(node, style))
        case "mspace":
            return space(node, style: style)
        case "none", "mprescripts":
            return Box()
        case "msup" where node.children.count == 2:
            return scripts(base: node.children[0], sub: nil, sup: node.children[1], style: style)
        case "msub" where node.children.count == 2:
            return scripts(base: node.children[0], sub: node.children[1], sup: nil, style: style)
        case "msubsup" where node.children.count == 3:
            return scripts(base: node.children[0], sub: node.children[1], sup: node.children[2], style: style)
        case "mover" where node.children.count == 2:
            return underOver(node, base: node.children[0], under: nil, over: node.children[1], style: style)
        case "munder" where node.children.count == 2:
            return underOver(node, base: node.children[0], under: node.children[1], over: nil, style: style)
        case "munderover" where node.children.count == 3:
            return underOver(node, base: node.children[0], under: node.children[1], over: node.children[2], style: style)
        case "mfrac" where node.children.count == 2:
            return fraction(node, style: style)
        case "msqrt":
            return radical(row(node.children, style: style), index: nil, style: style)
        case "mroot" where node.children.count == 2:
            let index = layout(node.children[1], style: style.script(2, minimum: minimumSize))
            return radical(layout(node.children[0], style: style), index: index, style: style)
        case "mfenced":
            return fenced(node, style: style)
        case "menclose":
            return enclose(node, style: style)
        case "mtable":
            return table(node, style: style)
        case "mtr", "mlabeledtr", "mtd":
            // Строка или ячейка вне таблицы — как группа.
            return row(node.children, style: style)
        case "msup", "msub", "msubsup", "mover", "munder", "munderover", "mfrac", "mroot":
            // Число детей не то — разметка битая: детей подряд, без структуры.
            return row(node.children, style: style)
        default:
            // Незнакомый элемент: линейная запись его содержимого, а не пустота.
            return text(MathNode.collapse(node.linearText), style: style, italic: false)
        }
    }

    // MARK: - Листья

    private func token(_ node: MathNode, style: Style) -> Box {
        var content = node.text
        switch node.name {
        case "mo":
            content = Self.operatorGlyph(content)
            return operatorBox(node, text: content, style: style)
        case "ms":
            content = (node["lquote"] ?? "\"") + content + (node["rquote"] ?? "\"")
        default:
            break
        }
        let variant = node["mathvariant"] ?? style.variant
            ?? (node.name == "mi" && content.count == 1 && content.first?.isLetter == true ? "italic" : "normal")
        var box = text(content, style: style, variant: variant)
        box.isSimple = content.count == 1
        box.isItalic = variant.contains("italic")
        if node.name == "mi", Self.limitNames.contains(content) { box.operatorClass = .limit }
        return box
    }

    /// Оператор: знак, класс для интервалов, большой знак в выключной формуле.
    private func operatorBox(_ node: MathNode, text content: String, style: Style) -> Box {
        let operatorClass = Self.operatorClass(content, node: node)
        if operatorClass == .largeOperator, node["largeop"] != "false" {
            let integral = Self.integrals.contains(content)
            let factor: CGFloat = style.display ? (integral ? 1.75 : 1.45) : (integral ? 1.2 : 1.05)
            var enlarged = style
            enlarged.size = style.size * factor
            var box = text(content, style: enlarged, variant: node["mathvariant"] ?? "normal")
            // Большой знак — по центру оси, как в TeX.
            let axis = axisHeight(style)
            let shift = axis - (box.ascent - box.descent) / 2
            var centered = Box(width: box.width)
            centered.place(box, dx: 0, dy: shift)
            box = centered
            box.operatorClass = .largeOperator
            box.isSimple = true
            return box
        }
        var box = text(content, style: style, variant: node["mathvariant"] ?? "normal")
        box.operatorClass = operatorClass
        box.isSimple = content.count == 1
        return box
    }

    /// Текст одной строкой шрифтом формул. Высота — по контурам глифов, а не по
    /// шрифту: иначе дробь из двух букв стояла бы на полстроки выше нужного.
    func text(_ content: String, style: Style, variant: String = "normal", italic: Bool? = nil) -> Box {
        guard !content.isEmpty else { return Box() }
        let mapped: String
        var bold = false
        var slanted = false
        if hasMathAlphabets {
            mapped = MathAlphabet.map(content, variant: variant)
            // Чего нет в математических алфавитах (кириллица), — начертанием шрифта.
            if mapped == content {
                bold = variant.contains("bold")
                slanted = variant.contains("italic")
            }
        } else {
            switch variant {
            case "double-struck", "script", "bold-script", "fraktur", "bold-fraktur", "sans-serif", "monospace",
                 "bold-sans-serif", "sans-serif-italic", "sans-serif-bold-italic":
                mapped = MathAlphabet.map(content, variant: variant)
            default:
                mapped = content
                bold = variant.contains("bold")
                slanted = variant.contains("italic")
            }
        }
        if let italic { slanted = italic }
        let font = fonts.mathFont(size: Double(style.size), bold: bold, italic: slanted)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: mapped, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        var box = Box(width: width.isFinite ? width : 0)
        if !bounds.isNull, !bounds.isEmpty {
            box.ascent = max(bounds.maxY, 0)
            box.descent = max(-bounds.minY, 0)
        }
        box.items = [.text(line, .zero)]
        return box
    }

    private func space(_ node: MathNode, style: Style) -> Box {
        var box = Box()
        box.width = Self.length(node["width"], em: style.size) ?? 0
        box.ascent = max(Self.length(node["height"], em: style.size) ?? 0, 0)
        box.descent = max(Self.length(node["depth"], em: style.size) ?? 0, 0)
        return box
    }

    // MARK: - Строка

    /// Дети подряд по базовой линии: интервалы вокруг операторов, растягиваемые
    /// скобки — по высоте остального содержимого строки.
    func row(_ children: [MathNode], style: Style) -> Box {
        var boxes: [Box?] = []
        var stretchy: [Int] = []
        for (index, child) in children.enumerated() {
            if child.name == "mo", Self.isStretchyFence(child) {
                stretchy.append(index)
                boxes.append(nil)
            } else {
                boxes.append(layout(child, style: style))
            }
        }
        if !stretchy.isEmpty {
            let axis = axisHeight(style)
            var half: CGFloat = 0
            for box in boxes.compactMap({ $0 }) {
                half = max(half, box.ascent - axis, box.descent + axis)
            }
            for index in stretchy {
                boxes[index] = fence(Self.operatorGlyph(children[index].text), halfHeight: half, style: style)
            }
        }
        return concatenate(boxes.compactMap { $0 }, nodes: children, style: style)
    }

    /// Склейка по базовой линии с интервалами TeX: отношения — 5/18 em, бинарные —
    /// 4/18, после запятой — 3/18. В индексах интервалов нет; унарный минус в начале
    /// строки — без интервала.
    private func concatenate(_ boxes: [Box], nodes: [MathNode], style: Style) -> Box {
        var result = Box()
        let em = style.size
        var x: CGFloat = 0
        for (index, box) in boxes.enumerated() {
            let node = index < nodes.count ? nodes[index] : nil
            var left: CGFloat = 0
            var right: CGFloat = 0
            if let operatorClass = box.operatorClass {
                let first = index == 0
                let last = index == boxes.count - 1
                switch operatorClass {
                case .relation where style.level == 0 && !first:
                    left = em * 5 / 18
                    right = last ? 0 : em * 5 / 18
                case .binary where style.level == 0 && !first && !last:
                    left = em * 4 / 18
                    right = em * 4 / 18
                case .punctuation where !last:
                    right = em * 3 / 18
                case .largeOperator, .limit:
                    right = last ? 0 : em * 3 / 18
                default:
                    break
                }
                if let node, node.name == "mo" {
                    if let value = Self.length(node["lspace"], em: em) { left = value }
                    if let value = Self.length(node["rspace"], em: em) { right = value }
                }
            }
            x += left
            result.place(box, dx: x, dy: 0)
            x += box.width + right
        }
        result.width = x
        if boxes.count == 1 {
            result.isSimple = boxes[0].isSimple
            result.isItalic = boxes[0].isItalic
            result.operatorClass = boxes[0].operatorClass
        }
        return result
    }

    // MARK: - Индексы

    private func scripts(base baseNode: MathNode, sub subNode: MathNode?, sup supNode: MathNode?, style: Style) -> Box {
        let base = layout(baseNode, style: style)
        let scriptStyle = style.script(minimum: minimumSize)
        let sub = subNode.map { layout($0, style: scriptStyle) }
        let sup = supNode.map { layout($0, style: scriptStyle) }
        return attachScripts(base: base, sub: sub, sup: sup, style: style)
    }

    private func attachScripts(base: Box, sub: Box?, sup: Box?, style: Style) -> Box {
        let em = style.size
        var supShift: CGFloat = 0
        var subShift: CGFloat = 0
        if let sup {
            supShift = max(base.isSimple ? em * 0.42 : base.ascent - em * 0.25, sup.descent + em * 0.12, em * 0.3)
        }
        if let sub {
            subShift = max(base.isSimple ? em * 0.2 : base.descent + em * 0.1, sub.ascent - em * 0.4, em * 0.15)
        }
        if let sub, let sup {
            // Между верхним и нижним индексом — зазор хотя бы в пятую часть кегля.
            let gap = (supShift - sup.descent) - (sub.ascent - subShift)
            if gap < em * 0.2 { subShift += em * 0.2 - gap }
        }
        var result = Box(width: base.width)
        result.place(base, dx: 0, dy: 0)
        let italicKern = base.isItalic ? em * 0.06 : 0
        var scriptWidth: CGFloat = 0
        if let sup {
            result.place(sup, dx: base.width + italicKern, dy: supShift)
            scriptWidth = max(scriptWidth, sup.width + italicKern)
        }
        if let sub {
            result.place(sub, dx: base.width, dy: -subShift)
            scriptWidth = max(scriptWidth, sub.width)
        }
        result.width = base.width + scriptWidth + em * 0.05
        result.operatorClass = base.operatorClass == .largeOperator || base.operatorClass == .limit ? base.operatorClass : nil
        return result
    }

    // MARK: - Над и под

    private func underOver(_ node: MathNode, base baseNode: MathNode, under underNode: MathNode?, over overNode: MathNode?, style: Style) -> Box {
        let overIsAccent = node["accent"].map { $0 == "true" }
            ?? overNode.map { $0.name == "mo" && Self.accents.contains(Self.operatorGlyph($0.text)) } ?? false
        let underIsAccent = node["accentunder"].map { $0 == "true" }
            ?? underNode.map { $0.name == "mo" && Self.accents.contains(Self.operatorGlyph($0.text)) } ?? false

        let base = layout(baseNode, style: style)
        let scriptStyle = style.script(minimum: minimumSize)
        // Предел у суммы в строке — индексом справа: так не раздувается строка
        // (movablelimits). В выключной формуле — над и под знаком.
        let movable = node["movablelimits"] != "false"
            && (base.operatorClass == .largeOperator || base.operatorClass == .limit)
        if !style.display, movable {
            let under = underNode.map { layout($0, style: scriptStyle) }
            let over = overNode.map { layout($0, style: scriptStyle) }
            return attachScripts(base: base, sub: under, sup: over, style: style)
        }

        var over = overNode.map { layout($0, style: overIsAccent ? style : scriptStyle) }
        var under = underNode.map { layout($0, style: underIsAccent ? style : scriptStyle) }
        if let overNode, overIsAccent, let stretched = stretchAccent(overNode, width: base.width, style: style) { over = stretched }
        if let underNode, underIsAccent, let stretched = stretchAccent(underNode, width: base.width, style: style) { under = stretched }

        let em = style.size
        let width = max(base.width, over?.width ?? 0, under?.width ?? 0)
        var result = Box(width: width)
        result.place(base, dx: (width - base.width) / 2, dy: 0)
        if let over {
            let gap = overIsAccent ? em * 0.05 : em * 0.12
            result.place(over, dx: (width - over.width) / 2, dy: base.ascent + gap + over.descent)
        }
        if let under {
            let gap = underIsAccent ? em * 0.05 : em * 0.12
            result.place(under, dx: (width - under.width) / 2, dy: -(base.descent + gap + under.ascent))
        }
        result.operatorClass = base.operatorClass == .largeOperator || base.operatorClass == .limit ? base.operatorClass : nil
        return result
    }

    /// Черта и стрелка над широким основанием — во всю его ширину.
    private func stretchAccent(_ node: MathNode, width: CGFloat, style: Style) -> Box? {
        guard node.name == "mo", width > 0 else { return nil }
        let glyph = Self.operatorGlyph(node.text)
        let thickness = ruleThickness(style)
        if Self.bars.contains(glyph) {
            var box = Box(width: width)
            box.items = [.rule(CGRect(x: 0, y: 0, width: width, height: thickness))]
            box.ascent = thickness
            return box
        }
        guard Self.horizontalStretch.contains(glyph) else { return nil }
        var box = text(glyph, style: style)
        guard box.width > 0, width > box.width * 1.1, case .text(let line, let position)? = box.items.first else { return nil }
        let factor = width / box.width
        box.items = [.scaledText(line, position, CGSize(width: factor, height: 1))]
        box.width = width
        return box
    }

    // MARK: - Дробь

    private func fraction(_ node: MathNode, style: Style) -> Box {
        // В выключной формуле числитель и знаменатель — в стиле строки, в строке — индексами.
        var inner = style
        if style.display {
            inner.display = false
        } else {
            inner = style.script(minimum: minimumSize)
        }
        let numerator = layout(node.children[0], style: inner)
        let denominator = layout(node.children[1], style: inner)
        let em = style.size
        let defaultThickness = ruleThickness(style)
        let thickness = Self.lineThickness(node["linethickness"], default: defaultThickness, em: em)
        let axis = axisHeight(style)
        let gap = style.display ? max(thickness * 3, em * 0.12) : max(thickness, em * 0.08)
        let numeratorShift = max(axis + thickness / 2 + gap + numerator.descent, style.display ? em * 0.68 : em * 0.4)
        let denominatorShift = max(thickness / 2 + gap + denominator.ascent - axis, style.display ? em * 0.68 : em * 0.35)

        let padding = em * 0.1
        let width = max(numerator.width, denominator.width) + padding * 2
        var result = Box(width: width)
        result.place(numerator, dx: (width - numerator.width) / 2, dy: numeratorShift)
        result.place(denominator, dx: (width - denominator.width) / 2, dy: -denominatorShift)
        if thickness > 0 {
            let rule = CGRect(x: padding / 2, y: axis - thickness / 2, width: width - padding, height: thickness)
            result.items.append(.rule(rule))
            result.ascent = max(result.ascent, rule.maxY)
        }
        // Дробь в строке отделена от соседей тонким интервалом.
        var spaced = Box(width: width + em * 0.12)
        spaced.place(result, dx: em * 0.06, dy: 0)
        return spaced
    }

    // MARK: - Корень

    private func radical(_ radicand: Box, index: Box?, style: Style) -> Box {
        let em = style.size
        let thickness = ruleThickness(style)
        let gap = style.display ? em * 0.16 : em * 0.1
        let top = max(radicand.ascent, em * 0.5) + gap + thickness / 2
        let bottom = -(max(radicand.descent, 0) + em * 0.08)
        let height = top - bottom
        let hook = min(em * 0.5, height * 0.5)
        let slant = em * 0.32 + min(height * 0.06, em * 0.4)
        let tick = em * 0.16
        let signWidth = tick + slant

        // Показатель корня — над «крючком»; если он шире, знак сдвигается вправо.
        var indexOffset: CGFloat = 0
        if let index { indexOffset = max(index.width - tick * 1.6, 0) }

        let x0 = indexOffset
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x0, y: bottom + hook * 0.5))
        path.addLine(to: CGPoint(x: x0 + tick * 0.6, y: bottom + hook * 0.62))
        path.addLine(to: CGPoint(x: x0 + tick, y: bottom))
        path.addLine(to: CGPoint(x: x0 + signWidth, y: top))
        let barEnd = x0 + signWidth + radicand.width + em * 0.08
        path.addLine(to: CGPoint(x: barEnd, y: top))

        var result = Box(width: barEnd + em * 0.06)
        result.items.append(.stroke(path, thickness))
        result.ascent = top + thickness / 2
        result.descent = -bottom + thickness / 2
        result.place(radicand, dx: x0 + signWidth + em * 0.04, dy: 0)
        if let index {
            result.place(index, dx: 0, dy: bottom + hook * 0.62 + thickness + index.descent + em * 0.05)
        }
        return result
    }

    // MARK: - Скобки

    private func fenced(_ node: MathNode, style: Style) -> Box {
        let open = node["open"] ?? "("
        let close = node["close"] ?? ")"
        let separators = Array((node["separators"] ?? ",").filter { !$0.isWhitespace })
        var children: [MathNode] = []
        if !open.isEmpty { children.append(MathNode(name: "mo", attributes: ["fence": "true"], text: open)) }
        for (index, child) in node.children.enumerated() {
            if index > 0, !separators.isEmpty {
                let separator = separators[min(index - 1, separators.count - 1)]
                children.append(MathNode(name: "mo", attributes: ["separator": "true"], text: String(separator)))
            }
            children.append(child)
        }
        if !close.isEmpty { children.append(MathNode(name: "mo", attributes: ["fence": "true"], text: close)) }
        return row(children, style: style)
    }

    /// Скобка нужной высоты: пока хватает глифа — глиф, выше — рисуем линиями,
    /// чтобы толщина штриха не росла вместе с высотой.
    private func fence(_ glyph: String, halfHeight: CGFloat, style: Style) -> Box {
        var natural = text(glyph, style: style)
        natural.operatorClass = .fence
        let axis = axisHeight(style)
        let em = style.size
        let needed = halfHeight * 2 + em * 0.1
        let naturalHeight = natural.ascent + natural.descent
        guard needed > max(naturalHeight * 1.15, em * 1.05) else { return natural }

        let top = axis + needed / 2
        let bottom = axis - needed / 2
        let width = min(em * 0.32 + needed * 0.04, em * 0.6)
        let stroke = max(ruleThickness(style) * 1.15, 0.6)
        guard let path = Self.fencePath(glyph, width: width, top: top, bottom: bottom) else {
            // Незнакомая растягиваемая: глиф, вытянутый по высоте.
            guard naturalHeight > 0, case .text(let line, _)? = natural.items.first else { return natural }
            let factor = needed / naturalHeight
            var box = Box(width: natural.width)
            box.items = [.scaledText(line, CGPoint(x: 0, y: bottom + natural.descent * factor), CGSize(width: 1, height: factor))]
            box.ascent = top
            box.descent = -bottom
            box.operatorClass = .fence
            return box
        }
        var box = Box(width: width + em * 0.08)
        box.items = [.stroke(path, stroke)]
        box.ascent = top + stroke / 2
        box.descent = -bottom + stroke / 2
        box.operatorClass = .fence
        return box.offsetX(em * 0.04)
    }

    static func fencePath(_ glyph: String, width: CGFloat, top: CGFloat, bottom: CGFloat) -> CGPath? {
        let height = top - bottom
        let middle = (top + bottom) / 2
        let path = CGMutablePath()
        let left = width * 0.15
        let right = width * 0.85
        var mirrored = false
        switch glyph {
        case "(", ")":
            path.move(to: CGPoint(x: right, y: top))
            path.addCurve(to: CGPoint(x: right, y: bottom),
                          control1: CGPoint(x: left - width * 0.1, y: top - height * 0.3),
                          control2: CGPoint(x: left - width * 0.1, y: bottom + height * 0.3))
            mirrored = glyph == ")"
        case "[", "]":
            path.move(to: CGPoint(x: right, y: top))
            path.addLine(to: CGPoint(x: left, y: top))
            path.addLine(to: CGPoint(x: left, y: bottom))
            path.addLine(to: CGPoint(x: right, y: bottom))
            mirrored = glyph == "]"
        case "{", "}":
            let mid = width * 0.5
            let curl = min(height * 0.08, width * 0.8)
            path.move(to: CGPoint(x: right, y: top))
            path.addQuadCurve(to: CGPoint(x: mid, y: top - curl), control: CGPoint(x: mid, y: top))
            path.addLine(to: CGPoint(x: mid, y: middle + curl))
            path.addQuadCurve(to: CGPoint(x: left - width * 0.1, y: middle), control: CGPoint(x: mid, y: middle))
            path.addQuadCurve(to: CGPoint(x: mid, y: middle - curl), control: CGPoint(x: mid, y: middle))
            path.addLine(to: CGPoint(x: mid, y: bottom + curl))
            path.addQuadCurve(to: CGPoint(x: right, y: bottom), control: CGPoint(x: mid, y: bottom))
            mirrored = glyph == "}"
        case "⟨", "〈", "⟩", "〉":
            path.move(to: CGPoint(x: right, y: top))
            path.addLine(to: CGPoint(x: left, y: middle))
            path.addLine(to: CGPoint(x: right, y: bottom))
            mirrored = glyph == "⟩" || glyph == "〉"
        case "⌈", "⌉":
            path.move(to: CGPoint(x: right, y: top))
            path.addLine(to: CGPoint(x: left, y: top))
            path.addLine(to: CGPoint(x: left, y: bottom))
            mirrored = glyph == "⌉"
        case "⌊", "⌋":
            path.move(to: CGPoint(x: left, y: top))
            path.addLine(to: CGPoint(x: left, y: bottom))
            path.addLine(to: CGPoint(x: right, y: bottom))
            mirrored = glyph == "⌋"
        case "|", "∣":
            path.move(to: CGPoint(x: width / 2, y: top))
            path.addLine(to: CGPoint(x: width / 2, y: bottom))
        case "‖", "∥":
            path.move(to: CGPoint(x: width * 0.3, y: top))
            path.addLine(to: CGPoint(x: width * 0.3, y: bottom))
            path.move(to: CGPoint(x: width * 0.7, y: top))
            path.addLine(to: CGPoint(x: width * 0.7, y: bottom))
        default:
            return nil
        }
        guard mirrored else { return path }
        var flip = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0)
        return path.copy(using: &flip)
    }

    // MARK: - Рамка и таблица

    private func enclose(_ node: MathNode, style: Style) -> Box {
        let notation = Set((node["notation"] ?? "longdiv").split(whereSeparator: \.isWhitespace).map(String.init))
        let content = row(node.children, style: style)
        if notation.contains("radical") { return radical(content, index: nil, style: style) }
        let em = style.size
        let padding = em * 0.12
        let thickness = ruleThickness(style)
        var result = Box(width: content.width + padding * 2)
        result.place(content, dx: padding, dy: 0)
        let frame = CGRect(x: thickness / 2, y: -content.descent - padding,
                           width: content.width + padding * 2 - thickness, height: content.ascent + content.descent + padding * 2)
        let path = CGMutablePath()
        var drawn = false
        if notation.contains("box") || notation.contains("roundedbox") || notation.contains("circle") {
            path.addRect(frame)
            drawn = true
        }
        if notation.contains("top") || notation.contains("actuarial") {
            path.move(to: CGPoint(x: frame.minX, y: frame.maxY)); path.addLine(to: CGPoint(x: frame.maxX, y: frame.maxY)); drawn = true
        }
        if notation.contains("bottom") {
            path.move(to: CGPoint(x: frame.minX, y: frame.minY)); path.addLine(to: CGPoint(x: frame.maxX, y: frame.minY)); drawn = true
        }
        if notation.contains("left") || notation.contains("longdiv") {
            path.move(to: CGPoint(x: frame.minX, y: frame.minY)); path.addLine(to: CGPoint(x: frame.minX, y: frame.maxY)); drawn = true
        }
        if notation.contains("longdiv") {
            path.move(to: CGPoint(x: frame.minX, y: frame.maxY)); path.addLine(to: CGPoint(x: frame.maxX, y: frame.maxY))
        }
        if notation.contains("right") || notation.contains("actuarial") {
            path.move(to: CGPoint(x: frame.maxX, y: frame.minY)); path.addLine(to: CGPoint(x: frame.maxX, y: frame.maxY)); drawn = true
        }
        if notation.contains("horizontalstrike") {
            let axis = axisHeight(style)
            path.move(to: CGPoint(x: frame.minX, y: axis)); path.addLine(to: CGPoint(x: frame.maxX, y: axis)); drawn = true
        }
        if notation.contains("updiagonalstrike") {
            path.move(to: CGPoint(x: frame.minX, y: frame.minY)); path.addLine(to: CGPoint(x: frame.maxX, y: frame.maxY)); drawn = true
        }
        if notation.contains("downdiagonalstrike") {
            path.move(to: CGPoint(x: frame.minX, y: frame.maxY)); path.addLine(to: CGPoint(x: frame.maxX, y: frame.minY)); drawn = true
        }
        guard drawn else { return content }
        result.items.append(.stroke(path, thickness))
        result.ascent = max(result.ascent, frame.maxY + thickness)
        result.descent = max(result.descent, -frame.minY + thickness)
        return result
    }

    /// Таблица простой сеткой: колонки по самой широкой ячейке, строки по самой
    /// высокой, середина — на оси. Матрица в скобках растягивает скобки строки.
    private func table(_ node: MathNode, style: Style) -> Box {
        var cellStyle = style
        cellStyle.display = false
        let rows: [[Box]] = node.children.map { row -> [Box] in
            switch row.name {
            case "mtr": return row.children.map { layout($0, style: cellStyle) }
            case "mlabeledtr": return row.children.dropFirst().map { layout($0, style: cellStyle) }
            default: return [layout(row, style: cellStyle)]
            }
        }
        guard !rows.isEmpty else { return Box() }
        let columns = rows.map(\.count).max() ?? 0
        guard columns > 0 else { return Box() }
        let em = style.size
        let columnGap = em * 0.8
        let rowGap = em * 0.3
        var widths = [CGFloat](repeating: 0, count: columns)
        for row in rows {
            for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.width) }
        }
        let heights = rows.map { row -> (ascent: CGFloat, descent: CGFloat) in
            (max(row.map(\.ascent).max() ?? 0, em * 0.6), max(row.map(\.descent).max() ?? 0, em * 0.2))
        }
        let total = heights.reduce(0) { $0 + $1.ascent + $1.descent } + rowGap * CGFloat(rows.count - 1)
        let alignments = (node["columnalign"] ?? "center").split(whereSeparator: \.isWhitespace).map(String.init)

        let axis = axisHeight(style)
        var y = axis + total / 2
        var result = Box(width: widths.reduce(0, +) + columnGap * CGFloat(columns - 1))
        for (rowIndex, row) in rows.enumerated() {
            y -= heights[rowIndex].ascent
            var x: CGFloat = 0
            for column in 0..<columns {
                if column < row.count {
                    let cell = row[column]
                    let alignment = alignments.isEmpty ? "center" : alignments[min(column, alignments.count - 1)]
                    let dx: CGFloat = switch alignment {
                    case "left": 0
                    case "right": widths[column] - cell.width
                    default: (widths[column] - cell.width) / 2
                    }
                    result.place(cell, dx: x + dx, dy: y)
                }
                x += widths[column] + columnGap
            }
            y -= heights[rowIndex].descent + rowGap
        }
        result.ascent = max(result.ascent, axis + total / 2)
        result.descent = max(result.descent, total / 2 - axis)
        var spaced = Box(width: result.width + em * 0.2)
        spaced.place(result, dx: em * 0.1, dy: 0)
        return spaced
    }

    // MARK: - Стиль

    private func styled(_ node: MathNode, _ style: Style) -> Style {
        var result = style
        if let display = node["displaystyle"] { result.display = display == "true" }
        if let level = node["scriptlevel"]?.trimmingCharacters(in: .whitespaces), !level.isEmpty {
            var target = result.level
            if level.hasPrefix("+"), let step = Int(level.dropFirst()) {
                target += step
            } else if level.hasPrefix("-"), let step = Int(level.dropFirst()) {
                target -= step
            } else if let absolute = Int(level) {
                target = absolute
            }
            target = min(max(target, 0), 6)
            result.size = max(baseSize * pow(0.71, CGFloat(target)), minimumSize)
            result.level = target
        }
        if let size = node["mathsize"], let scaled = Self.mathSize(size, current: result.size) {
            result.size = min(max(scaled, minimumSize), baseSize * 3)
        }
        if let variant = node["mathvariant"] { result.variant = variant }
        return result
    }

    func axisHeight(_ style: Style) -> CGFloat { style.size * axisRatio }

    func ruleThickness(_ style: Style) -> CGFloat { max(style.size * 0.06, 0.5) }

    // MARK: - Справочники

    static func operatorGlyph(_ text: String) -> String {
        switch text {
        case "-": "−"
        case "'": "′"
        case "''": "″"
        case "*": "∗"
        default: text
        }
    }

    static let relations: Set<String> = MathNode.spacedOperators.union([
        "≺", "≻", "⊥", "∥", "⊢", "⊨", "≃", "≐", "⇝", "↪", "∋", "∌", "⊄", "⊅", "≰", "≱", "≮", "≯", "⟹", "⟸", "⟺",
        "⟷", "↑", "↓", "≔", "⩽", "⩾",
    ])
    static let binaries: Set<String> = [
        "+", "−", "±", "∓", "×", "·", "⋅", "÷", "∗", "∘", "∙", "∪", "∩", "∧", "∨", "⊕", "⊗", "⊖", "⊙", "∖", "⊎", "⊓",
        "⊔", "⋆", "†", "‡", "⋄", "⊛", "⊘",
    ]
    static let largeOperators: Set<String> = [
        "∑", "∏", "∐", "⋂", "⋃", "⨁", "⨂", "⨀", "⨄", "⋀", "⋁", "∫", "∬", "∭", "∮", "∯", "∰", "⨌",
    ]
    static let integrals: Set<String> = ["∫", "∬", "∭", "∮", "∯", "∰", "⨌"]
    static let limitNames: Set<String> = ["lim", "max", "min", "sup", "inf", "limsup", "liminf", "det", "gcd", "Pr", "arg max", "arg min", "argmax", "argmin"]
    static let fences: Set<String> = ["(", ")", "[", "]", "{", "}", "|", "‖", "∣", "∥", "⟨", "⟩", "〈", "〉", "⌈", "⌉", "⌊", "⌋"]
    static let accents: Set<String> = [
        "^", "ˆ", "̂", "~", "˜", "̃", "¯", "‾", "̄", "→", "⃗", "←", "↔", "˙", "¨", "̇", "̈", "ˇ", "˘", "´", "`", "⏞", "⏟", "︷", "︸", "_",
    ]
    static let bars: Set<String> = ["¯", "‾", "̄", "_", "―", "─", "̅"]
    static let horizontalStretch: Set<String> = ["→", "←", "↔", "⟶", "⟵", "⟷", "⃗", "^", "ˆ", "~", "˜", "⏞", "⏟", "︷", "︸", "⇒", "⇐"]

    static func operatorClass(_ text: String, node: MathNode) -> OperatorClass {
        if node["fence"] == "true" || fences.contains(text) { return .fence }
        if largeOperators.contains(text) { return .largeOperator }
        if limitNames.contains(text) { return .limit }
        if relations.contains(text) { return .relation }
        if binaries.contains(text) { return node["form"] == "prefix" ? .other : .binary }
        if text == "," || text == ";" { return .punctuation }
        return .other
    }

    static func isStretchyFence(_ node: MathNode) -> Bool {
        guard node["stretchy"] != "false" else { return false }
        let glyph = operatorGlyph(node.text)
        return fences.contains(glyph) || (node["stretchy"] == "true" && node["fence"] == "true")
    }

    /// Длина MathML в точках: em, ex, px, pt, проценты не поддерживаются (nil),
    /// именованные интервалы (`thinmathspace`). Число без единиц — em.
    static func length(_ raw: String?, em: CGFloat) -> CGFloat? {
        guard var value = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { return nil }
        let named: [String: CGFloat] = [
            "veryverythinmathspace": 1, "verythinmathspace": 2, "thinmathspace": 3, "mediummathspace": 4,
            "thickmathspace": 5, "verythickmathspace": 6, "veryverythickmathspace": 7,
        ]
        var sign: CGFloat = 1
        if value.hasPrefix("negative") {
            sign = -1
            value.removeFirst("negative".count)
        }
        if let eighteenths = named[value] { return sign * em * eighteenths / 18 }
        let units: [(String, CGFloat)] = [("em", em), ("ex", em * 0.45), ("px", em / 16), ("pt", em / 12), ("mm", em * 0.236), ("in", em * 6)]
        for (unit, factor) in units where value.hasSuffix(unit) {
            guard let number = Double(value.dropLast(unit.count).trimmingCharacters(in: .whitespaces)) else { return nil }
            return sign * CGFloat(number) * factor
        }
        guard !value.hasSuffix("%"), let number = Double(value) else { return nil }
        return sign * CGFloat(number) * em
    }

    /// `linethickness`: thin, medium, thick, число — кратное обычной, длина с единицами.
    static func lineThickness(_ raw: String?, default thickness: CGFloat, em: CGFloat) -> CGFloat {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return thickness }
        switch raw {
        case "thin": return thickness / 2
        case "medium": return thickness
        case "thick": return thickness * 2
        default: break
        }
        if raw.hasSuffix("%"), let number = Double(raw.dropLast()) { return max(thickness * CGFloat(number) / 100, 0) }
        if let number = Double(raw) { return max(thickness * CGFloat(number), 0) }
        return max(min(length(raw, em: em) ?? thickness, em * 0.5), 0)
    }

    static func mathSize(_ raw: String, current: CGFloat) -> CGFloat? {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "small": return current * 0.71
        case "normal": return current
        case "big": return current * 1.41
        default:
            if raw.hasSuffix("%"), let number = Double(raw.dropLast()) { return current * CGFloat(number) / 100 }
            return length(raw, em: current)
        }
    }
}

extension MathLayout.Box {
    func offsetX(_ dx: CGFloat) -> MathLayout.Box {
        var box = MathLayout.Box(width: width)
        box.place(self, dx: dx, dy: 0)
        box.operatorClass = operatorClass
        box.isSimple = isSimple
        return box
    }
}

/// Математические алфавиты Unicode (U+1D400…): курсив, жирный, ажурный, готический…
/// У STIX Two Math курсив и жирный формул — именно эти знаки, а не начертания шрифта.
enum MathAlphabet {
    static func map(_ text: String, variant: String) -> String {
        guard variant != "normal" else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let mapped = map(scalar, variant: variant) { result.append(mapped) } else { result.append(scalar) }
        }
        return String(result)
    }

    /// Начала алфавитов: заглавные латинские, строчные, цифры, греческие заглавные и строчные.
    private static let starts: [String: (upper: UInt32, lower: UInt32, digits: UInt32?, greekUpper: UInt32?, greekLower: UInt32?)] = [
        "bold": (0x1D400, 0x1D41A, 0x1D7CE, 0x1D6A8, 0x1D6C2),
        "italic": (0x1D434, 0x1D44E, nil, 0x1D6E2, 0x1D6FC),
        "bold-italic": (0x1D468, 0x1D482, nil, 0x1D71C, 0x1D736),
        "script": (0x1D49C, 0x1D4B6, nil, nil, nil),
        "bold-script": (0x1D4D0, 0x1D4EA, nil, nil, nil),
        "fraktur": (0x1D504, 0x1D51E, nil, nil, nil),
        "double-struck": (0x1D538, 0x1D552, 0x1D7D8, nil, nil),
        "bold-fraktur": (0x1D56C, 0x1D586, nil, nil, nil),
        "sans-serif": (0x1D5A0, 0x1D5BA, 0x1D7E2, nil, nil),
        "bold-sans-serif": (0x1D5D4, 0x1D5EE, 0x1D7EC, 0x1D756, 0x1D770),
        "sans-serif-italic": (0x1D608, 0x1D622, nil, nil, nil),
        "sans-serif-bold-italic": (0x1D63C, 0x1D656, nil, 0x1D790, 0x1D7AA),
        "monospace": (0x1D670, 0x1D68A, 0x1D7F6, nil, nil),
    ]

    /// Дыры в алфавитах: эти буквы живут в блоке буквоподобных символов.
    private static let holes: [String: [Character: UInt32]] = [
        "italic": ["h": 0x210E],
        "script": ["B": 0x212C, "E": 0x2130, "F": 0x2131, "H": 0x210B, "I": 0x2110, "L": 0x2112, "M": 0x2133, "R": 0x211B,
                   "e": 0x212F, "g": 0x210A, "o": 0x2134],
        "fraktur": ["C": 0x212D, "H": 0x210C, "I": 0x2111, "R": 0x211C, "Z": 0x2128],
        "double-struck": ["C": 0x2102, "H": 0x210D, "N": 0x2115, "P": 0x2119, "Q": 0x211A, "R": 0x211D, "Z": 0x2124],
    ]

    static func map(_ scalar: Unicode.Scalar, variant: String) -> Unicode.Scalar? {
        guard let start = starts[variant] else { return nil }
        if let hole = holes[variant]?[Character(scalar)] { return Unicode.Scalar(hole) }
        let value = scalar.value
        switch value {
        case 0x41...0x5A: return Unicode.Scalar(start.upper + value - 0x41)
        case 0x61...0x7A: return Unicode.Scalar(start.lower + value - 0x61)
        case 0x30...0x39: return start.digits.flatMap { Unicode.Scalar($0 + value - 0x30) }
        case 0x391...0x3A9 where value != 0x3A2: return start.greekUpper.flatMap { Unicode.Scalar($0 + value - 0x391) }
        case 0x3B1...0x3C9: return start.greekLower.flatMap { Unicode.Scalar($0 + value - 0x3B1) }
        default: return nil
        }
    }
}
