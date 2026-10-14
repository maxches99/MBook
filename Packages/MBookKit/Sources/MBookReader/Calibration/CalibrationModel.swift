import Foundation

/// Насколько удобно было читать — субъективная оценка после отрывка.
public enum CalibrationComfort: Int, Codable, CaseIterable, Sendable {
    case uncomfortable = -1
    case fine = 0
    case comfortable = 1

    public var title: String {
        switch self {
        case .uncomfortable: String(localized: "Неудобно")
        case .fine: String(localized: "Нормально")
        case .comfortable: String(localized: "Удобно")
        }
    }

    public var symbol: String {
        switch self {
        case .uncomfortable: "hand.thumbsdown"
        case .fine: "hand.raised"
        case .comfortable: "hand.thumbsup"
        }
    }
}

/// Один прочитанный отрывок.
public struct CalibrationTrial: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var variant: CalibrationVariant
    public var passageID: String
    /// Знаков в отрывке: темп — знаки в секунду, он не зависит от длины отрывка.
    public var characters: Int
    /// От появления отрывка до «Прочитал».
    public var seconds: Double
    /// Ответы на вопросы по порядку: верно ли. nil — вопросов не было (модель
    /// недоступна, а отрывок не встроенный).
    public var answers: [Bool]?
    public var comfort: CalibrationComfort?
    /// Чтение прервали: пауза, ушли из приложения, пришёл звонок. Такой отрывок
    /// не считается, вариант покажется ещё раз.
    public var interrupted: Bool
    /// Первый отрывок — разминка: глаз привыкает к экрану, темп ещё не свой.
    public var warmup: Bool
    public var date: Date

    public init(
        id: UUID = UUID(), variant: CalibrationVariant, passageID: String, characters: Int, seconds: Double,
        answers: [Bool]? = nil, comfort: CalibrationComfort? = nil, interrupted: Bool = false, warmup: Bool = false,
        date: Date = Date()
    ) {
        self.id = id
        self.variant = variant
        self.passageID = passageID
        self.characters = characters
        self.seconds = seconds
        self.answers = answers
        self.comfort = comfort
        self.interrupted = interrupted
        self.warmup = warmup
        self.date = date
    }

    /// Знаков в секунду.
    public var speed: Double { seconds > 0 ? Double(characters) / seconds : 0 }

    /// Доля верных ответов; nil — вопросов не было.
    public var accuracy: Double? {
        guard let answers, !answers.isEmpty else { return nil }
        return Double(answers.filter { $0 }.count) / Double(answers.count)
    }
}

/// Почему отрывок не идёт в подбор.
public enum CalibrationRejection: String, Codable, Sendable {
    case warmup
    case interrupted
    /// Быстрее 50 знаков в секунду — пролистал, а не прочитал; медленнее 1,5 — отошёл.
    case implausible
    /// Темп вдвое и больше в сторону от обычного своего — отвлёкся: шрифт так не меняет.
    case outlier
}

/// Как отрывок превращается в число, по которому сравниваются варианты.
public enum CalibrationScoring {
    /// Быстрее — пролистал.
    public static let maxSpeed = 50.0
    /// Медленнее — отвлёкся, хотя паузу не нажал.
    public static let minSpeed = 1.5
    /// Во сколько раз медленнее ожидаемого для своего варианта — отвлёкся. Ожидаемое —
    /// по модели над остальными отрывками (`CalibrationPlanner.rejections`): шрифт так
    /// темп не роняет, а сообщение или разговор — легко.
    public static let slowOutlierRatio = 1.7
    /// Во сколько раз быстрее ожидаемого — пробежал глазами.
    public static let fastOutlierRatio = 2.5
    /// Грубый первый проход — от медианы всех отрывков: так далеко не уводит никакой
    /// вариант вёрстки, и такие отрывки не должны портить модель второго прохода.
    public static let grossOutlierRatio = 3.0

    /// Штраф за ошибки в итоге отрывка: все ответы неверные — как читать на 15 %
    /// медленнее. Небольшой: два вопроса — шумная мера, одна случайная ошибка не должна
    /// перевешивать темп. Системную небрежность ловит порог `accuracyGate`.
    public static let errorPenalty = 0.15
    /// Уровень, на котором доля верных ответов хотя бы по четырём вопросам на столько
    /// ниже своей обычной, не выбирается, как бы быстро на нём ни читалось: быстро,
    /// но не поняв, — не быстрее.
    public static let accuracyGate = 0.25
    static let gateQuestions = 4

    /// Вес оценки «удобно»: подсказка при равном темпе, а не замена замеру.
    public static let comfortWeight = 0.05

    /// Первый проход отбраковки: разминка, прерванные, невозможный темп и грубые
    /// выбросы от медианы. Второй, по модели, — `CalibrationPlanner.rejections`.
    public static func rejections(_ trials: [CalibrationTrial]) -> [UUID: CalibrationRejection] {
        var result: [UUID: CalibrationRejection] = [:]
        var plausible: [CalibrationTrial] = []
        for trial in trials {
            if trial.warmup { result[trial.id] = .warmup }
            else if trial.interrupted { result[trial.id] = .interrupted }
            else if trial.speed > maxSpeed || trial.speed < minSpeed { result[trial.id] = .implausible }
            else { plausible.append(trial) }
        }
        guard let median = median(plausible.map(\.speed)) else { return result }
        for trial in plausible where trial.speed * grossOutlierRatio < median || trial.speed > median * grossOutlierRatio {
            result[trial.id] = .outlier
        }
        return result
    }

    /// Темп относительно своего обычного (медианы) в логарифме: +0,1 — на 10 % быстрее.
    public static func logSpeeds(_ trials: [CalibrationTrial]) -> [Double] {
        guard let median = median(trials.map(\.speed)) else { return [] }
        return trials.map { log($0.speed / median) }
    }

    /// Итог отрывка: темп, минус ошибки, плюс удобство.
    public static func utilities(_ trials: [CalibrationTrial]) -> [Double] {
        zip(trials, logSpeeds(trials)).map { trial, speed in
            let errors = trial.accuracy.map { 1 - $0 } ?? 0
            let comfort = Double(trial.comfort?.rawValue ?? 0)
            return speed - errorPenalty * errors + comfortWeight * comfort
        }
    }

    /// Уровни оси, где понимание заметно хуже своего обычного (`accuracyGate`).
    public static func poorlyUnderstood(_ trials: [CalibrationTrial], axis: CalibrationAxis) -> Set<Int> {
        let answered = trials.filter { $0.answers?.isEmpty == false }
        let total = answered.reduce(0) { $0 + ($1.answers?.count ?? 0) }
        guard total > 0 else { return [] }
        let baseline = Double(answered.reduce(0) { $0 + ($1.answers?.filter { $0 }.count ?? 0) }) / Double(total)
        var result: Set<Int> = []
        for (level, group) in Dictionary(grouping: answered, by: { $0.variant[axis] }) {
            let questions = group.reduce(0) { $0 + ($1.answers?.count ?? 0) }
            let correct = group.reduce(0) { $0 + ($1.answers?.filter { $0 }.count ?? 0) }
            guard questions >= gateQuestions else { continue }
            if Double(correct) / Double(questions) <= baseline - accuracyGate { result.insert(level) }
        }
        return result
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

/// Байесовская линейная модель над отрывками: итог = общий уровень + привыкание
/// (линейно по порядку отрывков) + сумма вкладов уровней по осям. Вклад исходного
/// уровня каждой оси — ноль, остальные меряются относительно него. Априорно вклады
/// малы, а у упорядоченных осей соседние уровни близки (случайное блуждание): один
/// шумный отрывок не перевешивает, а непроверенный уровень наследует соседний, а не
/// придумывает выигрыш. Апостериорное среднее — решение гребневой регрессии.
public struct CalibrationFit: Sendable {
    /// Вклад каждого уровня каждой оси; у исходного — 0.
    public let effects: [CalibrationAxis: [Double]]
    /// Апостериорное стандартное отклонение вклада (у исходного — 0).
    public let deviations: [CalibrationAxis: [Double]]
    /// Привыкание за всю сессию: насколько последний отрывок «легче» первого.
    public let trend: Double
    /// Оценка шума одного отрывка.
    public let noise: Double
    /// Общий уровень и шкала порядка — для `expected`.
    let intercept: Double
    let firstOrder: Double
    let orderSpan: Double

    /// Априорный шум отрывка — около 10 % темпа — и разброс вкладов.
    public static let priorNoise = 0.1
    static let stepDeviation = 0.5
    static let levelDeviation = 1.0
    static let trendDeviation = 0.2

    /// `values` — по отрывку на элемент `variants`; `order` — номер отрывка в сессии.
    public init(variants: [CalibrationVariant], order: [Int], values: [Double], grid: CalibrationGrid, reference: CalibrationVariant) {
        // Столбцы: 0 — общий уровень, 1 — привыкание, дальше — уровни осей кроме исходных.
        var columns: [CalibrationAxis: [Int: Int]] = [:]
        var width = 2
        for axis in CalibrationAxis.allCases {
            var map: [Int: Int] = [:]
            for level in 0..<grid.count(axis) where level != reference[axis] {
                map[level] = width
                width += 1
            }
            columns[axis] = map
        }
        let n = values.count
        let lastOrder = Double(max((order.max() ?? 0) - (order.min() ?? 0), 1))
        let firstOrder = Double(order.min() ?? 0)
        var xtx = Matrix(size: width)
        var xty = [Double](repeating: 0, count: width)
        for row in 0..<n {
            var features: [(Int, Double)] = [(0, 1), (1, (Double(order[row]) - firstOrder) / lastOrder)]
            for axis in CalibrationAxis.allCases {
                if let column = columns[axis]?[variants[row][axis]] { features.append((column, 1)) }
            }
            for (a, va) in features {
                xty[a] += va * values[row]
                for (b, vb) in features { xtx[a, b] += va * vb }
            }
        }
        // Априорное: точность = шум² / разброс².
        let noise2 = Self.priorNoise * Self.priorNoise
        var prior = Matrix(size: width)
        prior[0, 0] = 1e-6
        prior[1, 1] = noise2 / (Self.trendDeviation * Self.trendDeviation)
        for axis in CalibrationAxis.allCases {
            let map = columns[axis] ?? [:]
            for column in map.values { prior[column, column] += noise2 / (Self.levelDeviation * Self.levelDeviation) }
            guard axis.isOrdinal else { continue }
            let step = noise2 / (Self.stepDeviation * Self.stepDeviation)
            for level in 0..<max(grid.count(axis) - 1, 0) {
                // (e_a − e_b)(e_a − e_b)ᵀ; у исходного уровня столбца нет — он ноль.
                let a = map[level], b = map[level + 1]
                if let a { prior[a, a] += step }
                if let b { prior[b, b] += step }
                if let a, let b {
                    prior[a, b] -= step
                    prior[b, a] -= step
                }
            }
        }
        let precision = xtx + prior
        let covariance = precision.inverse() ?? Matrix(size: width)
        let beta = covariance * xty

        // Шум — по остаткам на число степеней свободы: параметров почти столько же,
        // сколько отрывков, и деление на число отрывков занизило бы шум в разы — любая
        // разница казалась бы надёжной. Число параметров — эффективное, след матрицы
        // (XᵀX + Λ)⁻¹XᵀX: априорное «съедает» часть. Априорный шум — в весе трёх отрывков.
        var residual2 = 0.0
        for row in 0..<n {
            var predicted = beta[0] + beta[1] * (Double(order[row]) - firstOrder) / lastOrder
            for axis in CalibrationAxis.allCases {
                if let column = columns[axis]?[variants[row][axis]] { predicted += beta[column] }
            }
            residual2 += pow(values[row] - predicted, 2)
        }
        var parameters = 0.0
        for a in 0..<width { for b in 0..<width { parameters += covariance[a, b] * xtx[b, a] } }
        let freedom = max(Double(n) - parameters, 0)
        let priorWeight = 3.0
        let noiseEstimate = sqrt((residual2 + priorWeight * noise2) / (freedom + priorWeight))
        noise = noiseEstimate
        trend = beta[1]
        intercept = beta[0]
        self.firstOrder = firstOrder
        orderSpan = lastOrder

        var effects: [CalibrationAxis: [Double]] = [:]
        var deviations: [CalibrationAxis: [Double]] = [:]
        // Ковариация в долях шума: (XᵀX + Λ)⁻¹ σ² с Λ, заданной через σ₀.
        let scale = noiseEstimate * noiseEstimate
        for axis in CalibrationAxis.allCases {
            let map = columns[axis] ?? [:]
            effects[axis] = (0..<grid.count(axis)).map { level in map[level].map { beta[$0] } ?? 0 }
            deviations[axis] = (0..<grid.count(axis)).map { level in
                map[level].map { sqrt(max(covariance[$0, $0], 0) * scale) } ?? 0
            }
        }
        self.effects = effects
        self.deviations = deviations
    }

    public func effect(_ axis: CalibrationAxis, _ level: Int) -> Double {
        effects[axis].flatMap { $0.indices.contains(level) ? $0[level] : nil } ?? 0
    }

    public func deviation(_ axis: CalibrationAxis, _ level: Int) -> Double {
        deviations[axis].flatMap { $0.indices.contains(level) ? $0[level] : nil } ?? 0
    }

    /// Ожидаемое значение отрывка этого варианта на месте `order` в сессии.
    public func expected(_ variant: CalibrationVariant, order: Int) -> Double {
        intercept + trend * (Double(order) - firstOrder) / orderSpan + predicted(variant)
    }

    /// Сумма вкладов варианта относительно исходного.
    public func predicted(_ variant: CalibrationVariant) -> Double {
        CalibrationAxis.allCases.reduce(0) { $0 + effect($1, variant[$1]) }
    }
}

/// Квадратная матрица для модели подбора: в ней два десятка столбцов, хватает Гаусса.
struct Matrix: Sendable {
    let size: Int
    private(set) var values: [Double]

    init(size: Int) {
        self.size = size
        values = [Double](repeating: 0, count: size * size)
    }

    subscript(row: Int, column: Int) -> Double {
        get { values[row * size + column] }
        set { values[row * size + column] = newValue }
    }

    static func + (lhs: Matrix, rhs: Matrix) -> Matrix {
        var result = lhs
        for index in result.values.indices { result.values[index] += rhs.values[index] }
        return result
    }

    static func * (lhs: Matrix, rhs: [Double]) -> [Double] {
        (0..<lhs.size).map { row in (0..<lhs.size).reduce(0) { $0 + lhs[row, $1] * rhs[$1] } }
    }

    /// Обратная по Гауссу — Жордану с выбором главного элемента; nil — вырождена.
    func inverse() -> Matrix? {
        var a = self
        var inverse = Matrix(size: size)
        for index in 0..<size { inverse[index, index] = 1 }
        for column in 0..<size {
            guard let pivot = (column..<size).max(by: { abs(a[$0, column]) < abs(a[$1, column]) }),
                  abs(a[pivot, column]) > 1e-12 else { return nil }
            if pivot != column {
                for k in 0..<size {
                    (a[pivot, k], a[column, k]) = (a[column, k], a[pivot, k])
                    (inverse[pivot, k], inverse[column, k]) = (inverse[column, k], inverse[pivot, k])
                }
            }
            let divisor = a[column, column]
            for k in 0..<size {
                a[column, k] /= divisor
                inverse[column, k] /= divisor
            }
            for row in 0..<size where row != column {
                let factor = a[row, column]
                guard factor != 0 else { continue }
                for k in 0..<size {
                    a[row, k] -= factor * a[column, k]
                    inverse[row, k] -= factor * inverse[column, k]
                }
            }
        }
        return inverse
    }
}
