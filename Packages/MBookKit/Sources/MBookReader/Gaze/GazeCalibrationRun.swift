import Foundation
import Observation

/// Ход калибровки (ADR-103): точки по углам и в центре по очереди. На каждой точке
/// глазам дают долететь и успокоиться (`settle`), потом `collect` секунд собирают кадры;
/// точка — медиана по осям (моргания и выбросы её не сдвигают). Чистая логика.
public struct GazeCalibrationRun: Sendable {
    /// Точки в долях экрана: четыре угла с отступом и центр.
    public static let defaultTargets = [
        GazePoint(x: 0.1, y: 0.08), GazePoint(x: 0.9, y: 0.08),
        GazePoint(x: 0.9, y: 0.92), GazePoint(x: 0.1, y: 0.92),
        GazePoint(x: 0.5, y: 0.5),
    ]

    public let targets: [GazePoint]
    public var settle: TimeInterval = 0.9
    public var collect: TimeInterval = 1.1
    /// Меньше кадров на точке — точка не засчитана, её показывают ещё раз.
    public var minSamples = 8

    public private(set) var index = 0
    private var pointStarted: TimeInterval?
    private var samples: [GazePoint] = []
    private var distances: [Double] = []
    public private(set) var pairs: [GazeCalibration.Pair] = []
    private var retries = 0

    public init(targets: [GazePoint] = GazeCalibrationRun.defaultTargets) {
        self.targets = targets
    }

    public var current: GazePoint? { index < targets.count ? targets[index] : nil }
    public var isFinished: Bool { index >= targets.count }
    /// Доля пройденной текущей точки — для сжимающегося кружка.
    public func progress(at time: TimeInterval) -> Double {
        guard let pointStarted else { return 0 }
        return min(max((time - pointStarted) / (settle + collect), 0), 1)
    }

    /// Кадр трекера. true — точка закончилась (перейти к следующей или повторить).
    @discardableResult
    public mutating func add(_ sample: GazeRawSample) -> Bool {
        guard let target = current else { return false }
        let started = pointStarted ?? sample.time
        pointStarted = started
        let elapsed = sample.time - started
        if elapsed >= settle, sample.faceVisible, !sample.isBlink, let plane = sample.plane {
            samples.append(plane)
            if let distance = sample.distance { distances.append(distance) }
        }
        guard elapsed >= settle + collect else { return false }
        if samples.count >= minSamples {
            pairs.append(.init(target: target, plane: Self.median(samples)))
            index += 1
            retries = 0
        } else {
            retries += 1
            // Дважды не набрали кадров (лица не видно) — дальше без этой точки.
            if retries >= 2 {
                index += 1
                retries = 0
            }
        }
        samples = []
        pointStarted = nil
        return true
    }

    /// Итог: калибровка или nil (точек мало или они не сходятся).
    public func result(orientation: GazeOrientation, date: Date = Date()) -> GazeCalibration? {
        guard isFinished, pairs.count >= 4, !distances.isEmpty else { return nil }
        let distance = distances.sorted()[distances.count / 2]
        return GazeCalibration.fit(pairs, orientation: orientation, distance: distance, date: date)
    }

    static func median(_ points: [GazePoint]) -> GazePoint {
        let xs = points.map(\.x).sorted()
        let ys = points.map(\.y).sorted()
        return GazePoint(x: xs[xs.count / 2], y: ys[ys.count / 2])
    }
}

/// Калибровка на экране: свой трекер, ход калибровки и проверка на глаз — после неё
/// точка взгляда видна поверх экрана. Только iPhone и iPad с TrueDepth.
@MainActor
@Observable
public final class GazeCalibrationController {
    public enum Phase: Equatable, Sendable { case intro, running, check, failed }

    public private(set) var phase: Phase = .intro
    public private(set) var run = GazeCalibrationRun()
    /// Где на экране взгляд — на шаге проверки.
    public private(set) var point: GazePoint?
    public private(set) var faceVisible = false
    public private(set) var now: TimeInterval = 0
    public private(set) var result: GazeCalibration?
    @ObservationIgnored public var orientationProvider: (() -> GazeOrientation)?
    @ObservationIgnored private var filter = GazeFilter()
    #if os(iOS)
    @ObservationIgnored private var tracker: GazeTracker?
    #endif

    public init() {}

    public func start() {
        run = GazeCalibrationRun()
        result = nil
        phase = .running
        startTracker()
    }

    public func stop() {
        #if os(iOS)
        tracker?.stop()
        tracker = nil
        #endif
    }

    private func startTracker() {
        #if os(iOS)
        guard tracker == nil else { return }
        let tracker = GazeTracker(onSample: { [weak self] sample in
            Task { @MainActor in self?.receive(sample) }
        }, onFailure: { [weak self] in
            Task { @MainActor in self?.phase = .failed }
        })
        self.tracker = tracker
        tracker.start()
        #endif
    }

    private func receive(_ sample: GazeRawSample) {
        now = sample.time
        if faceVisible != sample.faceVisible { faceVisible = sample.faceVisible }
        switch phase {
        case .running:
            guard run.add(sample), run.isFinished else { return }
            if let calibration = run.result(orientation: orientationProvider?() ?? .portrait) {
                result = calibration
                filter.reset()
                phase = .check
            } else {
                phase = .failed
                stop()
            }
        case .check:
            guard let result, sample.faceVisible, !sample.isBlink, let plane = sample.plane else { return }
            point = filter.filter(result.screenPoint(plane, orientation: orientationProvider?() ?? .portrait), at: sample.time)
        default:
            break
        }
    }
}
