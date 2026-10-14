import Foundation

/// Общая подпоследовательность двух последовательностей хешей (ADR-111): абзацы
/// главы, слова абзаца. Сначала patience — элементы, встречающиеся ровно по разу
/// в обеих, служат опорами (наибольшая возрастающая подпоследовательность), между
/// опорами — Myers. Patience не путается в повторах вроде «— Да.» и пустых
/// реплик, Myers находит кратчайшую правку там, где опор нет.
///
/// Цена: общие начало и конец срезаются за линейное время; Myers — O((N+M)·D), где D
/// — число правок между соседними опорами, а не во всей главе. Промежуток, где правок
/// больше `maxEdits` (глава переписана целиком), не выравнивается — всё в нём
/// считается удалённым и вставленным; так худший случай ограничен.
public enum SequenceDiff {
    /// Сколько правок Myers ищет в одном промежутке: память — O(D²) целых.
    public static let maxEdits = 1200

    /// Пары индексов равных элементов, по возрастанию обоих.
    public static func matches(_ a: [UInt64], _ b: [UInt64]) -> [(Int, Int)] {
        var result: [(Int, Int)] = []
        result.reserveCapacity(min(a.count, b.count))
        diff(a, 0..<a.count, b, 0..<b.count, into: &result, depth: 0)
        return result
    }

    private static func diff(_ a: [UInt64], _ ra: Range<Int>, _ b: [UInt64], _ rb: Range<Int>,
                             into result: inout [(Int, Int)], depth: Int) {
        var lowA = ra.lowerBound, lowB = rb.lowerBound
        var highA = ra.upperBound, highB = rb.upperBound
        // Общее начало.
        while lowA < highA, lowB < highB, a[lowA] == b[lowB] {
            result.append((lowA, lowB))
            lowA += 1
            lowB += 1
        }
        // Общий конец — запоминаем, добавим после середины.
        var tail: [(Int, Int)] = []
        while highA > lowA, highB > lowB, a[highA - 1] == b[highB - 1] {
            highA -= 1
            highB -= 1
            tail.append((highA, highB))
        }
        if lowA < highA, lowB < highB {
            let anchors = depth < 8 ? uniqueAnchors(a, lowA..<highA, b, lowB..<highB) : []
            if anchors.isEmpty {
                myers(a, lowA..<highA, b, lowB..<highB, into: &result)
            } else {
                var prevA = lowA, prevB = lowB
                for (i, j) in anchors {
                    diff(a, prevA..<i, b, prevB..<j, into: &result, depth: depth + 1)
                    result.append((i, j))
                    prevA = i + 1
                    prevB = j + 1
                }
                diff(a, prevA..<highA, b, prevB..<highB, into: &result, depth: depth + 1)
            }
        }
        result.append(contentsOf: tail.reversed())
    }

    /// Опоры patience: элементы, единственные в обоих кусках, в порядке обоих.
    static func uniqueAnchors(_ a: [UInt64], _ ra: Range<Int>, _ b: [UInt64], _ rb: Range<Int>) -> [(Int, Int)] {
        var countA: [UInt64: Int] = [:]
        countA.reserveCapacity(ra.count)
        for i in ra { countA[a[i], default: 0] += 1 }
        var inB: [UInt64: Int] = [:]
        var countB: [UInt64: Int] = [:]
        for j in rb where countA[b[j]] == 1 {
            countB[b[j], default: 0] += 1
            inB[b[j]] = j
        }
        var pairs: [(Int, Int)] = []
        for i in ra where countA[a[i]] == 1 && countB[a[i]] == 1 {
            if let j = inB[a[i]] { pairs.append((i, j)) }
        }
        guard !pairs.isEmpty else { return [] }
        return longestIncreasing(pairs)
    }

    /// Наибольшая подпоследовательность пар, возрастающая по второму индексу
    /// (по первому пары уже упорядочены) — O(n log n).
    static func longestIncreasing(_ pairs: [(Int, Int)]) -> [(Int, Int)] {
        var tails: [Int] = [] // индекс пары, на которой кончается цепочка длины k+1
        var previous = [Int](repeating: -1, count: pairs.count)
        for (index, pair) in pairs.enumerated() {
            var low = 0, high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if pairs[tails[mid]].1 < pair.1 { low = mid + 1 } else { high = mid }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var chain: [(Int, Int)] = []
        var cursor = tails.last ?? -1
        while cursor >= 0 {
            chain.append(pairs[cursor])
            cursor = previous[cursor]
        }
        return chain.reversed()
    }

    /// Myers с запоминанием границ на каждом шаге и обратным проходом.
    static func myers(_ a: [UInt64], _ ra: Range<Int>, _ b: [UInt64], _ rb: Range<Int>, into result: inout [(Int, Int)]) {
        let n = ra.count, m = rb.count
        let limit = min(n + m, maxEdits)
        let offset = limit + 1
        var v = [Int32](repeating: 0, count: 2 * limit + 3)
        var trace: [[Int32]] = []
        var found = -1
        search: for d in 0...limit {
            // Сохраняем только нужную полосу k ∈ [-d, d].
            trace.append(Array(v[(offset - d)...(offset + d)]))
            var k = -d
            while k <= d {
                var x: Int
                if k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]) {
                    x = Int(v[offset + k + 1])
                } else {
                    x = Int(v[offset + k - 1]) + 1
                }
                var y = x - k
                while x < n, y < m, a[ra.lowerBound + x] == b[rb.lowerBound + y] {
                    x += 1
                    y += 1
                }
                v[offset + k] = Int32(x)
                if x >= n, y >= m {
                    found = d
                    break search
                }
                k += 2
            }
        }
        guard found >= 0 else { return } // правок слишком много — промежуток не выравниваем

        // Обратный проход: от (n, m) к (0, 0), собирая диагонали. trace[d] — границы
        // до шага d, полоса k ∈ [-d, d] лежит с индекса 0.
        var pairs: [(Int, Int)] = []
        var x = n, y = m
        var d = found
        while d > 0 {
            let band = trace[d]
            let k = x - y
            func at(_ k: Int) -> Int { Int(band[k + d]) }
            let prevK = (k == -d || (k != d && at(k - 1) < at(k + 1))) ? k + 1 : k - 1
            let prevX = at(prevK)
            let prevY = prevX - prevK
            while x > prevX, y > prevY {
                x -= 1
                y -= 1
                pairs.append((ra.lowerBound + x, rb.lowerBound + y))
            }
            x = prevX
            y = prevY
            d -= 1
        }
        while x > 0, y > 0 {
            x -= 1
            y -= 1
            pairs.append((ra.lowerBound + x, rb.lowerBound + y))
        }
        result.append(contentsOf: pairs.reversed())
    }
}
