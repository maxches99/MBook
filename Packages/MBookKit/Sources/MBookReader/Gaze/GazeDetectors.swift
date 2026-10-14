import Foundation

/// Строка текущего экрана в долях экрана (ADR-103): по ней ищем, на какой строке
/// взгляд, где «последние строки» и что подсветить при возвращении.
public struct GazeLine: Hashable, Sendable {
    public var top: Double
    public var bottom: Double
    public var left: Double
    public var right: Double
    /// Колонка разворота: 0 — левая.
    public var column: Int
    /// Диапазон строки в строке вёрстки главы.
    public var location: Int
    public var length: Int

    public init(top: Double, bottom: Double, left: Double, right: Double, column: Int = 0, location: Int = 0, length: Int = 0) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
        self.column = column
        self.location = location
        self.length = length
    }

    public var center: Double { (top + bottom) / 2 }
}

/// Экран книги для взгляда: строки сверху вниз, слева направо по колонкам.
public struct GazePage: Hashable, Sendable {
    /// Какая это страница: смена ключа — новая страница, детекторы начинают заново.
    public var key: Int
    public var lines: [GazeLine]

    public init(key: Int, lines: [GazeLine]) {
        self.key = key
        self.lines = lines
    }

    /// Насколько взгляд может промахнуться мимо текста и всё ещё считаться «на строке».
    static let slack = 0.08

    /// Строка, на которую смотрят: в ближайшей по горизонтали колонке — ближайшая по
    /// вертикали. nil — взгляд не на тексте.
    public func line(at point: GazePoint) -> Int? {
        guard !lines.isEmpty else { return nil }
        let columns = Dictionary(grouping: lines.indices, by: { lines[$0].column })
        let column = columns.min { a, b in
            horizontalDistance(point.x, a.value) < horizontalDistance(point.x, b.value)
        }
        guard let indices = column?.value, horizontalDistance(point.x, indices) <= Self.slack * 1.5 else { return nil }
        guard let first = indices.first, let last = indices.last,
              point.y >= lines[first].top - Self.slack, point.y <= lines[last].bottom + Self.slack else { return nil }
        return indices.min { abs(lines[$0].center - point.y) < abs(lines[$1].center - point.y) }
    }

    private func horizontalDistance(_ x: Double, _ indices: [Int]) -> Double {
        let left = indices.map { lines[$0].left }.min() ?? 0
        let right = indices.map { lines[$0].right }.max() ?? 1
        return x < left ? left - x : (x > right ? x - right : 0)
    }

    /// Последние строки экрана — две нижние в последней колонке: верх и края зоны.
    public var endZone: (top: Double, left: Double, right: Double)? {
        guard let column = lines.map(\.column).max() else { return nil }
        let tail = lines.filter { $0.column == column }
        guard let last = tail.last else { return nil }
        let start = tail.count >= 2 ? tail[tail.count - 2] : last
        return (start.top, tail.map(\.left).min() ?? 0, tail.map(\.right).max() ?? 1)
    }
}

// MARK: - На экране или нет

/// Смотрит ли читатель на экран — с гистерезисом по месту и по времени: короткий
/// взгляд за край (саккада, моргание, плохой кадр) не считается уходом.
public struct GazePresence: Sendable {
    public enum Transition: Equatable, Sendable {
        /// Ушёл: с какого момента взгляда на экране нет.
        case left(since: TimeInterval)
        /// Вернулся после отсутствия такой длины.
        case returned(awayFor: TimeInterval)
    }

    /// Пока смотрит — уход только дальше этого запаса за край экрана.
    public var exitMargin = 0.2
    /// Пока не смотрит — возврат только ближе этого запаса.
    public var enterMargin = 0.08
    /// Сколько секунд мимо экрана — уже уход.
    public var awayAfter: TimeInterval = 0.6
    /// Сколько секунд на экране — уже вернулся.
    public var backAfter: TimeInterval = 0.25

    public private(set) var isLooking = true
    private var offSince: TimeInterval?
    private var onSince: TimeInterval?
    /// Когда взгляд ушёл (начало отсутствия, а не момент, когда это поняли).
    private var awaySince: TimeInterval?

    public init() {}

    static func inside(_ point: GazePoint, margin: Double) -> Bool {
        point.x >= -margin && point.x <= 1 + margin && point.y >= -margin && point.y <= 1 + margin
    }

    /// Точка — уже отфильтрованная, в долях экрана; nil — лица нет или луч мимо.
    public mutating func update(point: GazePoint?, blink: Bool, time: TimeInterval) -> Transition? {
        // Моргание ничего не меняет: глаза закрыты на долю секунды, а не отведены.
        if blink { return nil }
        if isLooking {
            let off = point.map { !Self.inside($0, margin: exitMargin) } ?? true
            guard off else {
                offSince = nil
                return nil
            }
            let since = offSince ?? time
            offSince = since
            guard time - since >= awayAfter else { return nil }
            isLooking = false
            awaySince = since
            onSince = nil
            return .left(since: since)
        } else {
            let on = point.map { Self.inside($0, margin: enterMargin) } ?? false
            guard on else {
                onSince = nil
                return nil
            }
            let since = onSince ?? time
            onSince = since
            guard time - since >= backAfter else { return nil }
            isLooking = true
            offSince = nil
            let away = since - (awaySince ?? since)
            awaySince = nil
            return .returned(awayFor: away)
        }
    }

    public mutating func reset() {
        isLooking = true
        offSince = nil
        onSince = nil
        awaySince = nil
    }
}

// MARK: - Дошёл до конца страницы

/// «Дочитал страницу»: взгляд дошёл до двух последних строк и задержался там.
/// Защиты от ложного листания:
/// - взводится, только когда взгляд побывал выше зоны (прочитал хоть что-то сверху):
///   после листания глаза ещё внизу, и новая страница без этого сразу ушла бы дальше;
/// - не раньше `minPageTime` после показа страницы;
/// - зона с гистерезисом: вошёл по верху зоны, вышел — заметно выше;
/// - короткие выпадения (моргание, плохой кадр) задержку не сбрасывают;
/// - взгляд мимо экрана — не листаем; одно листание на страницу.
public struct PageEndDetector: Sendable {
    public var dwell: TimeInterval = 1.0
    public var minPageTime: TimeInterval = 2.0
    /// Выше зоны на столько — взгляд «читал сверху».
    public var armDistance = 0.12
    /// Сколько надо пробыть выше зоны, чтобы взвестись.
    public var armDwell: TimeInterval = 0.4
    /// Допуск над зоной при входе и запас при выходе.
    public var enterTolerance = 0.03
    public var exitHysteresis = 0.06
    /// Выпадение короче этого задержку не сбрасывает.
    public var dropout: TimeInterval = 0.3

    private var shownAt: TimeInterval?
    private var aboveSince: TimeInterval?
    public private(set) var isArmed = false
    private var inZone = false
    private var zoneSince: TimeInterval?
    private var lastInZone: TimeInterval?
    public private(set) var hasFired = false

    public init() {}

    public mutating func pageShown(at time: TimeInterval) {
        shownAt = time
        aboveSince = nil
        isArmed = false
        inZone = false
        zoneSince = nil
        lastInZone = nil
        hasFired = false
    }

    /// true — пора листать.
    public mutating func update(point: GazePoint?, looking: Bool, page: GazePage, time: TimeInterval) -> Bool {
        if shownAt == nil { shownAt = time }
        guard !hasFired, let zone = page.endZone else { return false }
        guard looking, let point else {
            dropOut(at: time)
            return false
        }
        // Взвод: побывал выше зоны.
        if point.y < zone.top - armDistance {
            let since = aboveSince ?? time
            aboveSince = since
            if time - since >= armDwell { isArmed = true }
        } else {
            aboveSince = nil
        }
        let horizontally = point.x >= zone.left - 0.12 && point.x <= zone.right + 0.12
        let threshold = inZone ? zone.top - enterTolerance - exitHysteresis : zone.top - enterTolerance
        // Ниже края экрана — тоже конец страницы (подвал), но не далеко за край.
        let nowInZone = horizontally && point.y >= threshold && point.y <= 1.25
        if nowInZone {
            if zoneSince == nil { zoneSince = time }
            inZone = true
            lastInZone = time
        } else {
            dropOut(at: time)
        }
        guard isArmed, inZone, let since = zoneSince, let shownAt, time - shownAt >= minPageTime,
              time - since >= dwell else { return false }
        hasFired = true
        return true
    }

    private mutating func dropOut(at time: TimeInterval) {
        guard let last = lastInZone, time - last <= dropout else {
            inZone = false
            zoneSince = nil
            return
        }
    }
}

// MARK: - На какой строке взгляд

/// Строка, на которой взгляд задержался (а не пролетел мимо): от неё считаются
/// возвраты к строке и «где остановился».
public struct StableLineTracker: Sendable {
    public var minDwell: TimeInterval = 0.35
    public private(set) var stable: Int?
    private var candidate: Int?
    private var candidateSince: TimeInterval?

    public init() {}

    /// Возвращает (откуда, куда), если устойчивая строка сменилась.
    public mutating func update(line: Int?, time: TimeInterval) -> (from: Int?, to: Int)? {
        guard let line else {
            candidate = nil
            candidateSince = nil
            return nil
        }
        if line == stable {
            candidate = nil
            candidateSince = nil
            return nil
        }
        if line != candidate {
            candidate = line
            candidateSince = time
        }
        guard let since = candidateSince, time - since >= minDwell else { return nil }
        let from = stable
        stable = line
        candidate = nil
        candidateSince = nil
        return (from, line)
    }

    public mutating func reset() {
        stable = nil
        candidate = nil
        candidateSince = nil
    }
}

// MARK: - Перечитывание

/// Взгляд возвращается к одной строке: прыжок назад минимум на две строки, и цель —
/// та же строка (±1: точности взгляда на соседнюю строку не хватает). Третий возврат
/// за полторы минуты — тихо предлагаем разобрать строку. Раз на строку и её соседей.
public struct RereadDetector: Sendable {
    public var returnsNeeded = 3
    public var window: TimeInterval = 90
    public var minJump = 2

    private var returns: [(line: Int, time: TimeInterval)] = []
    private var offered: [Int] = []

    public init() {}

    /// Устойчивая строка сменилась. Возвращает строку, которую пора предложить.
    public mutating func lineChanged(from: Int?, to: Int, time: TimeInterval) -> Int? {
        guard let from, to <= from - minJump else { return nil }
        returns.removeAll { time - $0.time > window }
        returns.append((to, time))
        let near = returns.filter { abs($0.line - to) <= 1 }
        guard near.count >= returnsNeeded, !offered.contains(where: { abs($0 - to) <= 1 }) else { return nil }
        // Строка — та, к которой возвращались чаще всего (при равенстве — последняя).
        let counts = Dictionary(grouping: near.map(\.line), by: { $0 }).mapValues(\.count)
        let best = counts.values.max() ?? 0
        let line = counts[to] == best ? to : (counts.filter { $0.value == best }.keys.min() ?? to)
        offered.append(line)
        return line
    }

    public mutating func reset() {
        returns = []
        offered = []
    }
}

// MARK: - Кегль по расстоянию

/// Постоянный угловой размер шрифта: видимый размер ~ кегль / расстояние, поэтому кегль
/// растёт пропорционально расстоянию до лица. Перевёрстка дорогая, поэтому:
/// - кегль меняется ступенями (×1,08, не больше трёх в каждую сторону) — ступени
///   повторяются, и кэш пагинации (несколько макетов на книгу) их помнит;
/// - мёртвая зона: новая ступень — только если идеал ушёл от текущей дальше чем на
///   0,5 + `deadZone` ступени, и держится там `hold` секунд;
/// - применяется при перелистывании (текст не прыгает под глазами), а если страницу
///   долго не листают — через `maxDelay`.
public struct FontDistanceScaler: Sendable {
    public static let ratio = 1.08
    public static let maxSteps = 3

    public var deadZone = 0.3
    public var hold: TimeInterval = 2.5
    public var maxDelay: TimeInterval = 10
    /// Сглаживание расстояния: постоянная времени, секунды.
    public var smoothing: TimeInterval = 1.0
    /// Без калибровки «удобное» расстояние — медиана первых секунд книги.
    public var learnFor: TimeInterval = 2.0

    public private(set) var reference: Double?
    public private(set) var smoothed: Double?
    /// Ступень, к которой пришли (ещё не применена, если отличается от `applied`).
    public private(set) var target = 0
    public private(set) var applied = 0
    private var lastTime: TimeInterval?
    private var candidate: Int?
    private var candidateSince: TimeInterval?
    private var targetSince: TimeInterval?
    private var learning: [Double] = []
    private var learningSince: TimeInterval?

    public init(reference: Double? = nil) {
        self.reference = reference
    }

    /// Разумные расстояния до лица; остальное — ошибка трекинга.
    static let range = 0.12...1.2

    /// Ступень, применённая сейчас (по таймауту), или nil.
    public mutating func update(distance: Double?, time: TimeInterval) -> Int? {
        guard let distance, Self.range.contains(distance) else { return nil }
        guard let reference else {
            learn(distance, time: time)
            return nil
        }
        if let previous = smoothed, let last = lastTime, time > last {
            let a = 1 - exp(-(time - last) / smoothing)
            smoothed = previous + a * (distance - previous)
        } else {
            smoothed = distance
        }
        lastTime = time
        guard let smoothed else { return nil }
        let ideal = min(max(log(smoothed / reference) / log(Self.ratio), -Double(Self.maxSteps) - 0.5), Double(Self.maxSteps) + 0.5)
        if abs(ideal - Double(target)) > 0.5 + deadZone {
            let next = min(max(Int(ideal.rounded()), -Self.maxSteps), Self.maxSteps)
            if next != candidate {
                candidate = next
                candidateSince = time
            }
            if let since = candidateSince, time - since >= hold, next != target {
                target = next
                targetSince = time
                candidate = nil
                candidateSince = nil
            }
        } else {
            candidate = nil
            candidateSince = nil
        }
        if target != applied, let since = targetSince, time - since >= maxDelay {
            applied = target
            return applied
        }
        return nil
    }

    /// Страницу перелистнули — удобный момент применить новую ступень.
    public mutating func pageTurned() -> Int? {
        guard target != applied else { return nil }
        applied = target
        return applied
    }

    private mutating func learn(_ distance: Double, time: TimeInterval) {
        let since = learningSince ?? time
        learningSince = since
        learning.append(distance)
        guard time - since >= learnFor, !learning.isEmpty else { return }
        reference = learning.sorted()[learning.count / 2]
        learning = []
    }

    /// Кегль ступени — с точностью до половины пункта: одинаковые ступени дают
    /// одинаковые макеты, и кэш пагинации их узнаёт.
    public static func fontSize(base: Double, step: Int) -> Double {
        guard step != 0 else { return base }
        return (base * pow(ratio, Double(step)) * 2).rounded() / 2
    }
}
