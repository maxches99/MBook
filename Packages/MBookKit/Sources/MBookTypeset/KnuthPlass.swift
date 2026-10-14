import CoreGraphics
import Foundation

/// Разбиение абзаца на строки по Кнуту — Плассу (ADR-105): абзац — цепочка боксов,
/// клея и штрафов, строки выбираются сразу для всего абзаца так, чтобы сумма «плохостей»
/// была наименьшей. Чистая логика, без CoreText: ширины приходят готовыми.
///
/// Отличия от TeX. Растяжимость есть и у боксов: межбуквенный интервал и расширение
/// глифов (микротипографика) растягивают строку вместе с пробелами. Ширина строки
/// зависит не только от номера (красная строка, буквица), но и от места разрыва:
/// висячая пунктуация выносит за край знак в конце строки и кавычку в начале
/// следующей — поэтому у разрыва две добавки к ширине.
enum KnuthPlass {
    struct Item: Sendable, Equatable {
        enum Kind: Sendable { case box, glue, penalty }

        var kind: Kind
        var width: CGFloat
        var stretch: CGFloat = 0
        var shrink: CGFloat = 0
        /// Штраф разрыва; `-infinity` — разрыв обязателен, `infinity` — запрещён.
        var penalty: CGFloat = 0
        /// Разрыв с дефисом: два таких подряд и такой в предпоследней строке дороже.
        var flagged = false
        /// Добавка к ширине строки, которая кончается этим разрывом (вынос знака вправо).
        var hangBefore: CGFloat = 0
        /// Добавка к ширине строки, которая начинается после разрыва (кавычка влево).
        var hangAfter: CGFloat = 0

        static func box(_ width: CGFloat, stretch: CGFloat = 0, shrink: CGFloat = 0) -> Item {
            Item(kind: .box, width: width, stretch: stretch, shrink: shrink)
        }

        static func glue(_ width: CGFloat, stretch: CGFloat, shrink: CGFloat) -> Item {
            Item(kind: .glue, width: width, stretch: stretch, shrink: shrink)
        }

        static func penalty(_ width: CGFloat, _ penalty: CGFloat, flagged: Bool = false) -> Item {
            Item(kind: .penalty, width: width, penalty: penalty, flagged: flagged)
        }
    }

    struct Parameters: Sendable {
        /// Предельная «плохость» строки: 100·|r|³ при коэффициенте растяжения r.
        var tolerance: CGFloat = 200
        var linePenalty: CGFloat = 10
        /// Две строки подряд кончаются переносом.
        var doubleHyphenDemerits: CGFloat = 10_000
        /// Перенос в предпоследней строке: последняя строка — обрывок слова.
        var finalHyphenDemerits: CGFloat = 5_000
        /// Соседние строки из несмежных классов плотности (тесная рядом с разреженной).
        var adjacentDemerits: CGFloat = 10_000
        /// Разрывы с дефисом вообще не рассматривать (первый проход TeX).
        var allowHyphens = true

        static let infinity: CGFloat = 10_000
    }

    /// Строка решения: разрыв, которым она кончается, и коэффициент растяжения
    /// (> 0 — растянута, < 0 — сжата, в долях растяжимости).
    struct Line: Sendable, Equatable {
        let breakIndex: Int
        let ratio: CGFloat
        /// Ширина, на которую строку выключили (с добавками висячей пунктуации).
        let width: CGFloat
    }

    private final class Node {
        let position: Int
        let line: Int
        let fitness: Int
        let width: CGFloat
        let stretch: CGFloat
        let shrink: CGFloat
        let demerits: CGFloat
        let ratio: CGFloat
        let lineWidth: CGFloat
        let previous: Node?

        init(position: Int, line: Int, fitness: Int, width: CGFloat, stretch: CGFloat, shrink: CGFloat,
             demerits: CGFloat, ratio: CGFloat, lineWidth: CGFloat, previous: Node?) {
            self.position = position
            self.line = line
            self.fitness = fitness
            self.width = width
            self.stretch = stretch
            self.shrink = shrink
            self.demerits = demerits
            self.ratio = ratio
            self.lineWidth = lineWidth
            self.previous = previous
        }
    }

    static func badness(_ ratio: CGFloat) -> CGFloat {
        guard ratio.isFinite else { return Parameters.infinity }
        return min(100 * abs(ratio) * abs(ratio) * abs(ratio), Parameters.infinity)
    }

    /// Класс плотности строки, как в TeX: 0 — тесная, 1 — нормальная, 2 — свободная,
    /// 3 — очень свободная.
    static func fitness(_ ratio: CGFloat) -> Int {
        if ratio < -0.5 { return 0 }
        if ratio <= 0.5 { return 1 }
        if ratio <= 1 { return 2 }
        return 3
    }

    /// Оптимальные разрывы. `lineWidth(n)` — ширина строки номер n (с нуля) без висячей
    /// пунктуации; `firstHang` — вынос кавычки влево у первой строки абзаца.
    /// nil — с этим допуском абзац не разбить (слово шире строки или допуск мал).
    /// Последний элемент должен быть обязательным разрывом.
    static func breakLines(
        _ items: [Item], lineWidth: (Int) -> CGFloat, firstHang: CGFloat = 0, parameters: Parameters
    ) -> [Line]? {
        guard let last = items.last, last.kind == .penalty, last.penalty <= -Parameters.infinity else { return nil }
        var sumWidth: CGFloat = 0
        var sumStretch: CGFloat = 0
        var sumShrink: CGFloat = 0
        var active: [Node] = [Node(position: -1, line: 0, fitness: 1, width: 0, stretch: 0, shrink: 0,
                                   demerits: 0, ratio: 0, lineWidth: 0, previous: nil)]
        // Строки с особой шириной (красная строка, буквица) различаются номером; дальше
        // ширина одинакова, и узлы с разными номерами можно сравнивать между собой.
        var distinctLines = 1
        while distinctLines < 8, lineWidth(distinctLines) != lineWidth(distinctLines + 1) { distinctLines += 1 }
        distinctLines += 1

        func isBreak(_ index: Int) -> Bool {
            let item = items[index]
            switch item.kind {
            case .box: return false
            case .glue: return index > 0 && items[index - 1].kind == .box
            case .penalty:
                if item.penalty >= Parameters.infinity { return false }
                if item.flagged, !parameters.allowHyphens { return false }
                return true
            }
        }

        /// Суммы после разрыва: клей и штрафы сразу за ним выбрасываются до первого бокса.
        func totalsAfter(_ index: Int) -> (CGFloat, CGFloat, CGFloat) {
            var width = sumWidth
            var stretch = sumStretch
            var shrink = sumShrink
            var next = index
            while next < items.count {
                let item = items[next]
                if item.kind == .box { break }
                if item.kind == .penalty, item.penalty <= -Parameters.infinity, next > index { break }
                if item.kind == .glue {
                    width += item.width
                    stretch += item.stretch
                    shrink += item.shrink
                }
                next += 1
            }
            return (width, stretch, shrink)
        }

        for index in items.indices {
            let item = items[index]
            if isBreak(index) {
                // Кандидаты на новый узел: лучший на каждый класс плотности и «номер строки».
                var best: [Int: (demerits: CGFloat, node: Node, ratio: CGFloat, width: CGFloat)] = [:]
                var survivors: [Node] = []
                survivors.reserveCapacity(active.count)
                for node in active {
                    let startHang = node.position < 0 ? firstHang : items[node.position].hangAfter
                    let available = lineWidth(node.line) + startHang + item.hangBefore
                    var natural = sumWidth - node.width
                    if item.kind == .penalty { natural += item.width }
                    var ratio: CGFloat
                    if natural < available {
                        let stretch = sumStretch - node.stretch
                        ratio = stretch > 0 ? (available - natural) / stretch : Parameters.infinity
                    } else if natural > available {
                        let shrink = sumShrink - node.shrink
                        ratio = shrink > 0 ? (available - natural) / shrink : -Parameters.infinity
                    } else {
                        ratio = 0
                    }
                    let forced = item.kind == .penalty && item.penalty <= -Parameters.infinity
                    // Узел больше не нужен, если строка от него уже не сжимается до ширины
                    // (дальше будет только длиннее) или разрыв обязательный — через него
                    // строка перешагнуть не может.
                    if ratio >= -1, !forced { survivors.append(node) }
                    guard ratio >= -1, badness(ratio) <= parameters.tolerance else { continue }
                    var demerits: CGFloat
                    let base = parameters.linePenalty + badness(ratio)
                    if item.kind == .penalty, item.penalty >= 0 {
                        demerits = base * base + item.penalty * item.penalty
                    } else if item.kind == .penalty, item.penalty > -Parameters.infinity {
                        demerits = base * base - item.penalty * item.penalty
                    } else {
                        demerits = base * base
                    }
                    if item.flagged, node.position >= 0, items[node.position].flagged {
                        demerits += parameters.doubleHyphenDemerits
                    }
                    if forced, node.position >= 0, items[node.position].flagged {
                        demerits += parameters.finalHyphenDemerits
                    }
                    let fitness = Self.fitness(ratio)
                    if abs(fitness - node.fitness) > 1 { demerits += parameters.adjacentDemerits }
                    demerits += node.demerits
                    let key = fitness * 16 + min(node.line + 1, distinctLines)
                    if best[key] == nil || demerits < best[key]!.demerits {
                        best[key] = (demerits, node, ratio, available)
                    }
                }
                active = survivors
                if !best.isEmpty {
                    let (width, stretch, shrink) = totalsAfter(index)
                    for (key, candidate) in best.sorted(by: { $0.key < $1.key }) {
                        active.append(Node(
                            position: index, line: candidate.node.line + 1, fitness: key / 16,
                            width: width, stretch: stretch, shrink: shrink, demerits: candidate.demerits,
                            ratio: candidate.ratio, lineWidth: candidate.width, previous: candidate.node
                        ))
                    }
                }
                if active.isEmpty { return nil }
            }
            if item.kind == .box || item.kind == .glue {
                sumWidth += item.width
                sumStretch += item.stretch
                sumShrink += item.shrink
            }
        }

        let finals = active.filter { $0.position == items.count - 1 }
        guard var node = finals.min(by: { $0.demerits < $1.demerits }) else { return nil }
        var lines: [Line] = []
        while node.position >= 0, let previous = node.previous {
            lines.append(Line(breakIndex: node.position, ratio: node.ratio, width: node.lineWidth))
            node = previous
        }
        return lines.reversed()
    }
}
