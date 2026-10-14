import Foundation
import MBookLibrary

/// Граница прочитанного с маршрутом (ADR-108): одни и те же вопросы — «прочитано ли
/// это место», «какие главы и в каком порядке» — для обычного порядка и для маршрута.
extension RecapLimit {
    /// Место прочитано: до границы в порядке книги или пройдено по маршруту.
    public func contains(spine: Int, offset: Int) -> Bool {
        if let route { return route.contains(spine: spine, offset: offset) }
        return (spine, offset) <= (spineIndex, self.offset)
    }

    /// Весь диапазон прочитан.
    public func contains(spine: Int, start: Int, end: Int) -> Bool {
        if let route { return route.contains(spine: spine, start: start, end: end) }
        return spine < spineIndex || (spine == spineIndex && end <= offset)
    }

    /// Главы, где есть прочитанное, в порядке чтения: по книге — с начала до места,
    /// по маршруту — как впервые прошли.
    public func chaptersInReadingOrder(count: Int) -> [Int] {
        guard count > 0 else { return [] }
        if let route { return route.spines.filter { $0 < count } }
        return Array(0...min(spineIndex, count - 1))
    }

    /// Главы от последней прочитанной назад: по маршруту — по последнему проходу.
    public func chaptersBackward() -> [Int] {
        if let route {
            var seen = Set<Int>()
            return route.spans.reversed().compactMap { seen.insert($0.spine).inserted ? $0.spine : nil }
        }
        return spineIndex >= 0 ? Array((0...spineIndex).reversed()) : []
    }

    /// Часть ключа готового пересказа: по маршруту прочитано другое, и пересказ,
    /// готовый для порядка книги, здесь не годится (и наоборот).
    var routeTag: String {
        guard let route else { return "" }
        return "route:" + route.spans.map { "\($0.spine).\($0.start)-\($0.end)" }.joined(separator: ",") + "|"
    }
}
