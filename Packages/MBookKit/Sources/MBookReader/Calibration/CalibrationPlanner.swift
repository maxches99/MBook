import Foundation

/// Следующий отрывок и итог подбора (ADR-106). Без состояния: всё выводится из уже
/// прочитанных отрывков, поэтому прерванная сессия продолжается с того же места, а
/// отброшенный отрывок (пауза, выброс) просто просится снова.
///
/// Подбор — покоординатный спуск по маленькой сетке: оси по очереди (кегль,
/// интерлиньяж, поля, гарнитура); на каждой — соседние уровни нынешнего лучшего,
/// а если лучший сдвинулся — и его соседи (линейный поиск в сторону выигрыша).
/// Сравнение идёт не по сырым секундам, а по модели над всеми отрывками
/// (`CalibrationFit`): она вычитает привыкание к концу сессии и не даёт одному
/// шумному отрывку решить за все.
public struct CalibrationPlanner: Sendable {
    public struct Step: Sendable, Equatable {
        public let variant: CalibrationVariant
        public let isWarmup: Bool
    }

    public var grid: CalibrationGrid
    /// Нынешние настройки читателя на сетке — с ними сравнивается всё остальное.
    public var start: CalibrationVariant
    /// Годных отрывков в подборе — потолок: ~30 секунд на отрывок с вопросами — 8 минут.
    public var maxValidTrials: Int
    /// Всего отрывков, с отброшенными: если читателя всё время отвлекают, сессия всё
    /// равно кончается.
    public var maxTrials: Int
    /// Выигрыш, ради которого стоит менять привычное: 3 % в итоге отрывка.
    public var minGain: Double
    /// Во сколько стандартных отклонений выигрыш должен быть отличим от нуля.
    public var confidence: Double
    /// Раз в сколько годных отрывков повторяется исходный вариант.
    public var controlEvery: Int

    public init(
        grid: CalibrationGrid, start: CalibrationVariant, maxValidTrials: Int = 16, maxTrials: Int = 18,
        minGain: Double = 0.03, confidence: Double = 1.25, controlEvery: Int = 7
    ) {
        self.grid = grid
        self.start = start
        self.maxValidTrials = maxValidTrials
        self.maxTrials = maxTrials
        self.minGain = minGain
        self.confidence = confidence
        self.controlEvery = controlEvery
    }

    // MARK: - Отбраковка

    /// Почему отрывок не идёт в подбор; nil — идёт. Сначала грубый проход
    /// (`CalibrationScoring.rejections`), потом — по модели: темп отрывка сравнивается
    /// с ожидаемым для его варианта по всем остальным отрывкам. Медиана всех отрывков
    /// здесь не годится: хороший вариант бывает вдвое быстрее исходного, и отвлечение
    /// на нём от медианы не отличить. Непроверенный уровень модель берёт от соседа —
    /// поэтому и отвлечение на единственном отрывке уровня заметно.
    public func rejections(_ trials: [CalibrationTrial]) -> [UUID: CalibrationRejection] {
        var result = CalibrationScoring.rejections(trials)
        let kept = trials.filter { result[$0.id] == nil }
        guard kept.count >= 4 else { return result }
        let positions = Dictionary(uniqueKeysWithValues: trials.enumerated().map { ($1.id, $0) })
        let values = CalibrationScoring.logSpeeds(kept)
        for index in kept.indices {
            var others = kept
            others.remove(at: index)
            var otherValues = values
            otherValues.remove(at: index)
            let fit = CalibrationFit(
                variants: others.map(\.variant), order: others.map { positions[$0.id] ?? 0 }, values: otherValues,
                grid: grid, reference: start
            )
            let residual = values[index] - fit.expected(kept[index].variant, order: positions[kept[index].id] ?? 0)
            if residual < -log(CalibrationScoring.slowOutlierRatio) || residual > log(CalibrationScoring.fastOutlierRatio) {
                result[kept[index].id] = .outlier
            }
        }
        return result
    }

    /// Отрывки, которые идут в подбор, по порядку.
    public func valid(_ trials: [CalibrationTrial]) -> [CalibrationTrial] {
        let rejected = rejections(trials)
        return trials.filter { rejected[$0.id] == nil }
    }

    // MARK: - Модели

    /// Модель итога отрывка: темп, ошибки, удобство.
    public func fit(_ trials: [CalibrationTrial]) -> CalibrationFit {
        let valid = valid(trials)
        return fit(valid, values: CalibrationScoring.utilities(valid), all: trials)
    }

    /// Модель одного темпа — для объяснений «на 12 % быстрее».
    public func speedFit(_ trials: [CalibrationTrial]) -> CalibrationFit {
        let valid = valid(trials)
        return fit(valid, values: CalibrationScoring.logSpeeds(valid), all: trials)
    }

    private func fit(_ valid: [CalibrationTrial], values: [Double], all: [CalibrationTrial]) -> CalibrationFit {
        let positions = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1.id, $0) })
        return CalibrationFit(
            variants: valid.map(\.variant), order: valid.map { positions[$0.id] ?? 0 }, values: values,
            grid: grid, reference: start
        )
    }

    // MARK: - Следующий отрывок

    /// Что показать дальше; nil — подбор закончен.
    public func next(after trials: [CalibrationTrial]) -> Step? {
        if trials.isEmpty { return Step(variant: start, isWarmup: true) }
        let valid = valid(trials)
        guard trials.count < maxTrials, valid.count < maxValidTrials else { return nil }
        // Исходный вариант — опора для всех сравнений.
        // И она же повторяется каждые `controlEvery` отрывков: подбор идёт к лучшему, и
        // поздние отрывки быстрее и от варианта, и от привыкания — без повторов исходного
        // эти две причины не различить.
        let controls = valid.filter { $0.variant == start }.count
        if controls < 1 + valid.count / controlEvery { return Step(variant: start, isWarmup: false) }

        let fit = fit(trials)
        var current = start
        for axis in CalibrationAxis.allCases where grid.count(axis) > 1 {
            let poor = CalibrationScoring.poorlyUnderstood(valid, axis: axis)
            let tested = Set(valid.map { $0.variant[axis] })
            var level = current[axis]
            while true {
                let neighbors = candidates(axis, around: level)
                // Проверенный сосед лучше — идти к нему (линейный поиск в сторону выигрыша).
                let better = neighbors
                    .filter { tested.contains($0) && !poor.contains($0) && fit.effect(axis, $0) > fit.effect(axis, level) }
                    .max { fit.effect(axis, $0) < fit.effect(axis, $1) }
                if let better {
                    level = better
                    continue
                }
                // Иначе — следующий непроверенный сосед: сначала шаг вверх, вниз — только
                // если вверх не стало лучше. Так на ось уходит два отрывка, а не три.
                if let untested = neighbors.first(where: { !tested.contains($0) }) {
                    return Step(variant: current.with(axis, untested), isWarmup: false)
                }
                break
            }
            current[axis] = level
        }
        // Итоговый набор целиком: проверить его, пока он не прочитан дважды — один
        // отрывок мог прийтись на удачную минуту.
        let result = recommendation(trials)
        if result != start, valid.filter({ $0.variant == result }).count < 2 {
            return Step(variant: result, isWarmup: false)
        }
        return nil
    }

    /// Уровни, которые надо проверить рядом с `level`: соседи по шкале, а у гарнитур —
    /// все (они не упорядочены).
    func candidates(_ axis: CalibrationAxis, around level: Int) -> [Int] {
        if !axis.isOrdinal { return Array(0..<grid.count(axis)) }
        return [level + 1, level - 1].filter { $0 >= 0 && $0 < grid.count(axis) }
    }

    // MARK: - Итог

    /// Лучший вариант по проверенным уровням. Ось меняется, только если выигрыш
    /// заметный (не меньше `minGain`) и отличим от шума: менять привычное ради
    /// случайности хуже, чем оставить как было.
    public func recommendation(_ trials: [CalibrationTrial]) -> CalibrationVariant {
        let valid = valid(trials)
        guard !valid.isEmpty else { return start }
        let fit = fit(trials)
        var result = start
        for axis in CalibrationAxis.allCases {
            let tested = Set(valid.map { $0.variant[axis] }).subtracting(CalibrationScoring.poorlyUnderstood(valid, axis: axis))
            guard let best = tested.max(by: { fit.effect(axis, $0) < fit.effect(axis, $1) }) else { continue }
            let gain = fit.effect(axis, best) - fit.effect(axis, start[axis])
            if best != start[axis], gain >= minGain, gain >= confidence * fit.deviation(axis, best) {
                result[axis] = best
            }
        }
        return result
    }

    /// Сколько примерно отрывков ещё впереди — для «осталось ~3 мин».
    public func remainingEstimate(after trials: [CalibrationTrial]) -> Int {
        guard next(after: trials) != nil else { return 0 }
        let valid = valid(trials)
        let tested = CalibrationAxis.allCases.reduce(0) { sum, axis in sum + Set(valid.map { $0.variant[axis] }).count }
        // Обычно — по два соседа на ось, гарнитуры все, и проверка итога.
        let planned = 1 + CalibrationAxis.allCases.reduce(0) { sum, axis in
            sum + (axis.isOrdinal ? min(grid.count(axis), 3) : grid.count(axis))
        } + 1
        let left = max(planned - tested, 1)
        return min(left, maxValidTrials - valid.count, maxTrials - trials.count)
    }
}
