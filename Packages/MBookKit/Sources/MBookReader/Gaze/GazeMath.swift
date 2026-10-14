import Foundation

/// Точка на экране в долях: (0, 0) — левый верхний угол, (1, 1) — правый нижний,
/// в той ориентации, в которой сейчас интерфейс (ADR-103). За пределами 0…1 — мимо экрана.
public struct GazePoint: Hashable, Sendable, Codable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func distance(to other: GazePoint) -> Double {
        ((x - other.x) * (x - other.x) + (y - other.y) * (y - other.y)).squareRoot()
    }
}

/// Что за кадр отдаёт трекер: только числа, без картинки. Точка — пересечение луча
/// взгляда с плоскостью экрана в метрах, в системе устройства в портретной ориентации
/// (x — вправо, y — вверх, от камеры). Кадр камеры сюда не попадает никогда.
public struct GazeRawSample: Hashable, Sendable {
    public var time: TimeInterval
    /// Лицо в кадре и отслеживается.
    public var faceVisible: Bool
    /// Пересечение взгляда с плоскостью экрана, метры. nil — луч уходит мимо плоскости.
    public var plane: GazePoint?
    /// Расстояние от середины между глазами до камеры, метры.
    public var distance: Double?
    /// Насколько закрыты глаза (большее из двух, 0…1, `blendShapes` моргания).
    public var blink: Double

    public init(time: TimeInterval, faceVisible: Bool, plane: GazePoint?, distance: Double?, blink: Double = 0) {
        self.time = time
        self.faceVisible = faceVisible
        self.plane = plane
        self.distance = distance
        self.blink = blink
    }

    /// Моргание: точка взгляда в такие кадры прыгает, а сам взгляд не уходил.
    public var isBlink: Bool { blink > 0.55 }
}

/// Луч взгляда и плоскость экрана: в системе камеры экран — плоскость z = 0.
public enum GazeGeometry {
    /// Пересечение луча из `origin` через `target` с плоскостью z = 0.
    /// nil — луч параллелен плоскости или смотрит от неё.
    public static func intersect(origin: SIMD3<Double>, target: SIMD3<Double>) -> GazePoint? {
        let direction = target - origin
        guard abs(direction.z) > 1e-6 else { return nil }
        let t = -origin.z / direction.z
        guard t > 0 else { return nil }
        let hit = origin + direction * t
        return GazePoint(x: hit.x, y: hit.y)
    }
}

/// Ориентация интерфейса — как `UIInterfaceOrientation`, но без UIKit: калибровка
/// хранится в системе устройства «портрет», а взгляд нужен в системе экрана.
public enum GazeOrientation: String, Sendable, Codable, CaseIterable {
    case portrait, portraitUpsideDown
    /// Кнопка «Домой» (или её место) слева: камера справа.
    case landscapeLeft
    /// Камера слева.
    case landscapeRight

    /// Точка в долях экрана устройства «портрет» → в долях интерфейса.
    public func toInterface(_ point: GazePoint) -> GazePoint {
        switch self {
        case .portrait: point
        case .portraitUpsideDown: GazePoint(x: 1 - point.x, y: 1 - point.y)
        case .landscapeLeft: GazePoint(x: 1 - point.y, y: point.x)
        case .landscapeRight: GazePoint(x: point.y, y: 1 - point.x)
        }
    }

    /// Обратно: доли интерфейса → доли устройства «портрет».
    public func toDevice(_ point: GazePoint) -> GazePoint {
        switch self {
        case .portrait: point
        case .portraitUpsideDown: GazePoint(x: 1 - point.x, y: 1 - point.y)
        case .landscapeLeft: GazePoint(x: point.y, y: 1 - point.x)
        case .landscapeRight: GazePoint(x: 1 - point.y, y: point.x)
        }
    }
}

/// Калибровка: аффинное отображение «метры на плоскости экрана → доли экрана устройства
/// в портрете». Аффинное, а не просто масштаб: оно же поглощает смещение камеры от угла
/// экрана, зеркальность фронтальной камеры и постоянный перекос `lookAtPoint`.
public struct GazeCalibration: Hashable, Sendable, Codable {
    /// u = a·x + b·y + c, v = d·x + e·y + f.
    public var coefficients: [Double]
    /// Расстояние до лица во время калибровки, метры, — «удобное» для кегля из настроек.
    public var referenceDistance: Double
    /// Средняя ошибка на точках калибровки, доли экрана.
    public var residual: Double
    public var date: Date

    public init(coefficients: [Double], referenceDistance: Double, residual: Double, date: Date) {
        self.coefficients = coefficients
        self.referenceDistance = referenceDistance
        self.residual = residual
        self.date = date
    }

    /// Доли экрана устройства в портрете.
    public func devicePoint(_ plane: GazePoint) -> GazePoint {
        guard coefficients.count == 6 else { return plane }
        let c = coefficients
        return GazePoint(x: c[0] * plane.x + c[1] * plane.y + c[2], y: c[3] * plane.x + c[4] * plane.y + c[5])
    }

    public func screenPoint(_ plane: GazePoint, orientation: GazeOrientation) -> GazePoint {
        orientation.toInterface(devicePoint(plane))
    }

    /// Одна точка калибровки: куда смотрели (доли интерфейса) и что намерил трекер.
    public struct Pair: Hashable, Sendable {
        public var target: GazePoint
        public var plane: GazePoint

        public init(target: GazePoint, plane: GazePoint) {
            self.target = target
            self.plane = plane
        }
    }

    /// Хуже этой средней ошибки калибровку не принимаем: взгляд не попадёт и в полстраницы.
    public static let maxResidual = 0.12

    /// Наименьшие квадраты по точкам (нужно три не на одной прямой). nil — точек мало,
    /// они вырождены или ошибка больше допустимой.
    public static func fit(_ pairs: [Pair], orientation: GazeOrientation, distance: Double, date: Date = Date()) -> GazeCalibration? {
        guard pairs.count >= 3 else { return nil }
        let device = pairs.map { Pair(target: orientation.toDevice($0.target), plane: $0.plane) }
        // Нормальные уравнения: (XᵀX)·k = Xᵀu, X — строки (x, y, 1).
        var m = [[Double]](repeating: [0, 0, 0], count: 3)
        var bu = [0.0, 0, 0]
        var bv = [0.0, 0, 0]
        for pair in device {
            let row = [pair.plane.x, pair.plane.y, 1]
            for i in 0..<3 {
                for j in 0..<3 { m[i][j] += row[i] * row[j] }
                bu[i] += row[i] * pair.target.x
                bv[i] += row[i] * pair.target.y
            }
        }
        guard let ku = solve3(m, bu), let kv = solve3(m, bv) else { return nil }
        var calibration = GazeCalibration(coefficients: ku + kv, referenceDistance: distance, residual: 0, date: date)
        let error = device.map { calibration.devicePoint($0.plane).distance(to: $0.target) }.reduce(0, +) / Double(device.count)
        calibration.residual = error
        guard error <= maxResidual else { return nil }
        return calibration
    }

    /// Система 3×3 методом Крамера; nil — вырождена (точки на одной прямой).
    static func solve3(_ m: [[Double]], _ b: [Double]) -> [Double]? {
        func det(_ a: [[Double]]) -> Double {
            a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
                - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
        }
        let d = det(m)
        let scale = m.flatMap { $0 }.map(abs).max() ?? 0
        guard scale > 0, abs(d) > 1e-9 * pow(scale, 3) else { return nil }
        return (0..<3).map { column in
            var replaced = m
            for row in 0..<3 { replaced[row][column] = b[row] }
            return det(replaced) / d
        }
    }
}

/// Фильтр «One Euro» (Casiez и др., 2012): на медленном движении сглаживает сильно —
/// дрожь взгляда на строке не видна, — на быстром почти не запаздывает: скачок к
/// следующей строке или за край экрана доходит сразу.
public struct OneEuroFilter: Sendable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double
    private var value: Double?
    private var derivative = 0.0
    private var time: TimeInterval?

    public init(minCutoff: Double = 0.8, beta: Double = 0.4, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1 / (2 * Double.pi * cutoff)
        return 1 / (1 + tau / dt)
    }

    public mutating func filter(_ x: Double, at t: TimeInterval) -> Double {
        guard let previous = value, let last = time, t > last else {
            value = x
            time = t
            return x
        }
        let dt = min(t - last, 0.5)
        let rawDerivative = (x - previous) / dt
        let ad = Self.alpha(cutoff: derivativeCutoff, dt: dt)
        derivative = ad * rawDerivative + (1 - ad) * derivative
        let cutoff = minCutoff + beta * abs(derivative)
        let a = Self.alpha(cutoff: cutoff, dt: dt)
        let result = a * x + (1 - a) * previous
        value = result
        time = t
        return result
    }

    public mutating func reset() {
        value = nil
        time = nil
        derivative = 0
    }
}

/// Фильтр точки взгляда: оси сглаживаются порознь.
public struct GazeFilter: Sendable {
    // Доли экрана: скачок на строку — 0,03–0,05, скорость саккады — единицы в секунду.
    // С таким `beta` переход к другой строке догоняется за пару кадров, а дрожь на
    // месте (маленькая скорость) гасится низкой частотой среза.
    private var x = OneEuroFilter(minCutoff: 1.0, beta: 6)
    private var y = OneEuroFilter(minCutoff: 1.0, beta: 6)
    public private(set) var last: GazePoint?

    public init() {}

    public mutating func filter(_ point: GazePoint, at time: TimeInterval) -> GazePoint {
        let result = GazePoint(x: x.filter(point.x, at: time), y: y.filter(point.y, at: time))
        last = result
        return result
    }

    public mutating func reset() {
        x.reset()
        y.reset()
        last = nil
    }
}
