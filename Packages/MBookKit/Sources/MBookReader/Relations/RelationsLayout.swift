import CoreGraphics
import Foundation

/// Простая силовая раскладка (Фрухтерман — Рейнгольд): узлы отталкиваются,
/// связи стягивают. Без случайности — старт по кругу в порядке имён, поэтому
/// граф одной и той же книги выглядит одинаково при каждом открытии.
/// Координаты — в единичном квадрате 0…1.
public enum RelationsLayout {
    public static func positions(
        nodes: [String], edges: [(from: String, to: String, weight: Int)], iterations: Int = 220
    ) -> [String: CGPoint] {
        let ids = nodes.sorted()
        guard !ids.isEmpty else { return [:] }
        if ids.count == 1 { return [ids[0]: CGPoint(x: 0.5, y: 0.5)] }
        let index = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        let count = ids.count
        var x = [Double](repeating: 0, count: count)
        var y = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let angle = 2 * Double.pi * Double(i) / Double(count)
            x[i] = 0.5 + 0.35 * cos(angle)
            y[i] = 0.5 + 0.35 * sin(angle)
        }
        let links = edges.compactMap { edge -> (Int, Int, Double)? in
            guard let a = index[edge.from], let b = index[edge.to], a != b else { return nil }
            return (a, b, 1 + log(Double(max(edge.weight, 1))))
        }
        let ideal = sqrt(1.0 / Double(count))
        var temperature = 0.1
        for _ in 0..<iterations {
            var dx = [Double](repeating: 0, count: count)
            var dy = [Double](repeating: 0, count: count)
            for i in 0..<count {
                for j in (i + 1)..<count {
                    var vx = x[i] - x[j]
                    var vy = y[i] - y[j]
                    var distance = (vx * vx + vy * vy).squareRoot()
                    if distance < 1e-4 {
                        // Совпали — растащить детерминированно.
                        vx = Double(i - j) * 1e-3
                        vy = 1e-3
                        distance = (vx * vx + vy * vy).squareRoot()
                    }
                    let push = ideal * ideal / distance
                    dx[i] += vx / distance * push
                    dy[i] += vy / distance * push
                    dx[j] -= vx / distance * push
                    dy[j] -= vy / distance * push
                }
            }
            for (a, b, strength) in links {
                let vx = x[a] - x[b]
                let vy = y[a] - y[b]
                let distance = max((vx * vx + vy * vy).squareRoot(), 1e-4)
                let pull = distance * distance / ideal * strength * 0.5
                dx[a] -= vx / distance * pull
                dy[a] -= vy / distance * pull
                dx[b] += vx / distance * pull
                dy[b] += vy / distance * pull
            }
            for i in 0..<count {
                // Слабая тяга к центру, чтобы несвязные куски не разлетались.
                dx[i] += (0.5 - x[i]) * 0.02
                dy[i] += (0.5 - y[i]) * 0.02
                let length = max((dx[i] * dx[i] + dy[i] * dy[i]).squareRoot(), 1e-9)
                let step = min(length, temperature)
                x[i] += dx[i] / length * step
                y[i] += dy[i] / length * step
            }
            temperature = max(temperature * 0.97, 0.002)
        }
        // Вписать в квадрат с полями: раскладка сама не знает границ.
        let minX = x.min() ?? 0, maxX = x.max() ?? 1, minY = y.min() ?? 0, maxY = y.max() ?? 1
        let spanX = max(maxX - minX, 1e-6), spanY = max(maxY - minY, 1e-6)
        var result: [String: CGPoint] = [:]
        for (id, i) in index {
            result[id] = CGPoint(x: 0.06 + 0.88 * (x[i] - minX) / spanX, y: 0.06 + 0.88 * (y[i] - minY) / spanY)
        }
        return result
    }
}
