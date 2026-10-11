import Foundation
import MBookDomain

/// Отметка «это место — страница N бумажной книги» (ADR-097): человек отсканировал
/// бумажную страницу, нашёл её в электронной копии и ввёл номер. По двум-трём
/// таким отметкам номер бумажной страницы оценивается для любого места книги.
public struct PaperPageCalibration: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Где в электронной книге: глава и смещение — для перехода, доля книги — для оценки.
    /// Оценка идёт по доле: она не зависит от нарезки на главы и одинакова на всех устройствах.
    public var spineIndex: Int
    public var characterOffset: Int
    public var progression: Double
    /// Номер страницы бумажного издания.
    public var page: Int
    public var createdAt: Date

    public init(id: UUID = UUID(), spineIndex: Int, characterOffset: Int, progression: Double, page: Int, createdAt: Date = Date()) {
        self.id = id
        self.spineIndex = spineIndex
        self.characterOffset = characterOffset
        self.progression = progression
        self.page = page
        self.createdAt = createdAt
    }
}

/// Бумажное издание книги: отметки страниц и снятые отметки — чтобы снятая на одном
/// устройстве не вернулась с другого. Сливается объединением, без «свежая правка побеждает»:
/// отметки, поставленные на двух устройствах порознь, обе остаются.
public struct PaperEdition: Codable, Hashable, Sendable {
    public var calibrations: [PaperPageCalibration]
    public var removed: Set<UUID>

    public init(calibrations: [PaperPageCalibration] = [], removed: Set<UUID> = []) {
        self.calibrations = calibrations
        self.removed = removed
    }

    public var isEmpty: Bool { calibrations.isEmpty }

    /// Отметки по порядку книги.
    public var ordered: [PaperPageCalibration] {
        calibrations.sorted { ($0.progression, $0.createdAt) < ($1.progression, $1.createdAt) }
    }

    /// Новая отметка. Отметка той же страницы или почти того же места (ближе 0,2 %
    /// книги) заменяется: человек отсканировал ту же страницу ещё раз.
    public mutating func add(_ calibration: PaperPageCalibration) {
        let replaced = calibrations.filter {
            $0.page == calibration.page || abs($0.progression - calibration.progression) < 0.002
        }
        for old in replaced { remove(old.id) }
        calibrations.append(calibration)
    }

    public mutating func remove(_ id: UUID) {
        guard calibrations.contains(where: { $0.id == id }) else { return }
        calibrations.removeAll { $0.id == id }
        removed.insert(id)
    }

    /// Слияние копий: объединение отметок по id без снятых где-либо.
    public static func merged(_ editions: [PaperEdition]) -> PaperEdition? {
        guard !editions.isEmpty else { return nil }
        let removed = editions.reduce(into: Set<UUID>()) { $0.formUnion($1.removed) }
        var byID: [UUID: PaperPageCalibration] = [:]
        for edition in editions {
            for calibration in edition.calibrations where !removed.contains(calibration.id) {
                // Один id — одна отметка; на всякий случай берётся более поздняя.
                if let existing = byID[calibration.id], existing.createdAt >= calibration.createdAt { continue }
                byID[calibration.id] = calibration
            }
        }
        return PaperEdition(calibrations: byID.values.sorted { $0.createdAt < $1.createdAt }, removed: removed)
    }

    /// Оценка бумажной страницы для доли книги; nil — отметок нет.
    public func estimate(at progression: Double) -> PaperPageEstimate? {
        PaperPageEstimator.estimate(progression: progression, points: calibrations.map { ($0.progression, $0.page) })
    }
}

/// Оценка номера бумажной страницы.
public struct PaperPageEstimate: Hashable, Sendable {
    public let page: Int
    /// Между двумя отметками — точнее; за крайней отметкой или по одной — грубее.
    public let isInterpolated: Bool

    /// «≈ стр. 143».
    public var text: String { String(localized: "≈ стр. \(page)") }
}

/// Номер бумажной страницы по отметкам: кусочно-линейно по доле текста.
/// Чистая функция — покрыта тестами.
///
/// - Одна отметка — прямая через неё и «долю 0 = страница 1»: передняя обложка
///   и титул электронной книги — как первые страницы бумажной.
/// - Две и больше — между соседними отметками по прямой, за крайними — продолжением
///   ближайшего отрезка (у отрезка из одной точки — общим наклоном).
/// - Отметки, нарушающие порядок (страница меньше, чем у отметки раньше по книге), —
///   ошибка ввода или скан не той страницы; такие отбрасываются, остаётся самая длинная
///   согласованная цепочка.
public enum PaperPageEstimator {
    /// Отметки ближе этой доли к началу не дают наклона: на титуле оценивать нечего.
    static let minimumSingleProgression = 0.01

    public static func estimate(progression: Double, points raw: [(progression: Double, page: Int)]) -> PaperPageEstimate? {
        let points = consistent(raw)
        guard let first = points.first else { return nil }
        let x = min(max(progression, 0), 1)
        if points.count == 1 {
            guard first.progression >= minimumSingleProgression else {
                // Отметка на самом начале: дальше по книге наклона не знаем.
                return abs(x - first.progression) < 0.0005 ? PaperPageEstimate(page: max(first.page, 1), isInterpolated: true) : nil
            }
            let slope = Double(first.page - 1) / first.progression
            return PaperPageEstimate(page: round(1 + slope * x), isInterpolated: false)
        }
        // Между отметками.
        for (left, right) in zip(points, points.dropFirst()) where x >= left.progression && x <= right.progression {
            let span = right.progression - left.progression
            let t = span > 0 ? (x - left.progression) / span : 0
            return PaperPageEstimate(page: round(Double(left.page) + t * Double(right.page - left.page)), isInterpolated: true)
        }
        // За крайними — продолжение крайнего отрезка.
        let last = points[points.count - 1]
        let (a, b) = x < first.progression ? (points[0], points[1]) : (points[points.count - 2], last)
        let slope = Double(b.page - a.page) / max(b.progression - a.progression, 1e-6)
        let anchor = x < first.progression ? first : last
        return PaperPageEstimate(page: round(Double(anchor.page) + slope * (x - anchor.progression)), isInterpolated: false)
    }

    private static func round(_ value: Double) -> Int {
        max(1, Int(value.rounded()))
    }

    /// Самая длинная цепочка, где и доля, и страница строго растут (O(n²) — отметок единицы).
    static func consistent(_ raw: [(progression: Double, page: Int)]) -> [(progression: Double, page: Int)] {
        let points = raw.filter { $0.page > 0 && $0.progression.isFinite }.sorted { ($0.progression, $0.page) < ($1.progression, $1.page) }
        guard points.count > 1 else { return points }
        var length = Array(repeating: 1, count: points.count)
        var previous = Array(repeating: -1, count: points.count)
        for i in points.indices {
            for j in 0..<i where points[j].progression < points[i].progression && points[j].page < points[i].page {
                // При равной длине — цепочка с более поздними точками (их чаще ставят исправляя).
                if length[j] + 1 >= length[i] {
                    length[i] = length[j] + 1
                    previous[i] = j
                }
            }
        }
        var end = 0
        for i in points.indices where length[i] >= length[end] { end = i }
        var chain: [(progression: Double, page: Int)] = []
        var cursor = end
        while cursor >= 0 {
            chain.append(points[cursor])
            cursor = previous[cursor]
        }
        return chain.reversed()
    }
}

// MARK: - Хранилище

extension LibraryStore {
    /// Отметить бумажную страницу (ADR-097). Возвращает издание после правки.
    @discardableResult
    public func addPaperCalibration(bookID: UUID, _ calibration: PaperPageCalibration) async -> PaperEdition? {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return nil }
        var edition = records[index].paperEdition ?? PaperEdition()
        edition.add(calibration)
        records[index].paperEdition = edition
        try? save()
        notifyChanged(bookID)
        return edition
    }

    @discardableResult
    public func removePaperCalibration(bookID: UUID, id: UUID) async -> PaperEdition? {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return nil }
        var edition = records[index].paperEdition ?? PaperEdition()
        edition.remove(id)
        records[index].paperEdition = edition
        try? save()
        notifyChanged(bookID)
        return edition
    }

    /// Отметки с других устройств — уже слитые с этими.
    public func applySyncedPaperEdition(bookID: UUID, _ edition: PaperEdition) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].paperEdition = edition
        try? save()
    }
}
