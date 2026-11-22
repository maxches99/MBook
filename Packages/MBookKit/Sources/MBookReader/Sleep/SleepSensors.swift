import Foundation
#if os(iOS)
import AVFoundation
import CoreMotion
import HealthKit
#elseif os(macOS)
import CoreGraphics
#endif

/// Датчики на время прослушивания (ADR-096). iPhone: акселерометр раз в секунду
/// (сдвиг вектора — взяли телефон, повернулись) и кнопки громкости. Mac: сколько
/// секунд никто не трогал клавиатуру и мышь — во всей системе, не только в окне книги.
/// Акселерометр без разрешения и без сопроцессора движения; данные — только в памяти.
@MainActor
final class SleepSensors {
    private let onSignal: @MainActor (SleepSignal) -> Void
    private var task: Task<Void, Never>?
    #if os(iOS)
    private let motion = CMMotionManager()
    private var volume: NSKeyValueObservation?
    #endif

    /// Окно, за которое отдаём самый большой сдвиг, — 10 секунд.
    static let window = 10

    init(onSignal: @escaping @MainActor (SleepSignal) -> Void) {
        self.onSignal = onSignal
    }

    static var hasMotion: Bool {
        #if os(iOS)
        CMMotionManager().isAccelerometerAvailable
        #else
        false
        #endif
    }

    func start() {
        #if os(iOS)
        // Кнопки громкости — слушатель не спит. Своё затухание громкость системы не трогает.
        volume = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.onSignal(.interaction(Date())) }
        }
        guard motion.isAccelerometerAvailable else { return }
        // Замер берём раз в секунду — датчику хватает двух в секунду, а не пяти (ADR-122).
        motion.accelerometerUpdateInterval = 0.5
        motion.startAccelerometerUpdates()
        task = Task { [weak self] in
            var previous: CMAcceleration?
            var peak = 0.0
            var count = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                if let now = self.motion.accelerometerData?.acceleration {
                    if let previous {
                        let delta = ((now.x - previous.x) * (now.x - previous.x) + (now.y - previous.y) * (now.y - previous.y)
                            + (now.z - previous.z) * (now.z - previous.z)).squareRoot()
                        peak = max(peak, delta)
                    }
                    previous = now
                }
                count += 1
                if count >= Self.window {
                    self.onSignal(.phoneMotion(Date(), peak))
                    peak = 0
                    count = 0
                }
            }
        }
        #elseif os(macOS)
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Double(Self.window)))
                guard let self, !Task.isCancelled else { return }
                if let idle = Self.systemIdleSeconds() { self.onSignal(.interaction(Date().addingTimeInterval(-idle))) }
            }
        }
        #endif
    }

    func stop() {
        task?.cancel()
        task = nil
        #if os(iOS)
        motion.stopAccelerometerUpdates()
        volume?.invalidate()
        volume = nil
        #endif
    }

    #if os(macOS)
    /// Секунды с последнего нажатия клавиши, движения мыши или касания трекпада.
    static func systemIdleSeconds() -> TimeInterval? {
        guard let any = CGEventType(rawValue: ~0) else { return nil }
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        return seconds.isFinite ? seconds : nil
    }
    #endif
}

/// Сон из «Здоровья» (только iPhone, только чтение): отрезки сна за промежуток.
/// Ни одна запись не сохраняется и не уходит с устройства.
enum SleepHealthReader {
    static var isAvailable: Bool {
        #if os(iOS)
        // В тестах пакета и утилитах HealthKit не настроен.
        Bundle.main.bundleURL.pathExtension == "app" && HKHealthStore.isHealthDataAvailable()
        #else
        false
        #endif
    }

    /// Спросить разрешение на чтение сна. Отказ «Здоровье» не сообщает (чтение
    /// приватно) — тогда просто ничего не найдётся.
    static func requestAccess() async -> Bool {
        #if os(iOS)
        guard isAvailable else { return false }
        do {
            try await HKHealthStore().requestAuthorization(toShare: [], read: [HKCategoryType(.sleepAnalysis)])
            return true
        } catch {
            return false
        }
        #else
        false
        #endif
    }

    static func intervals(from start: Date, to end: Date) async -> [SleepHealthMath.Interval]? {
        #if os(iOS)
        guard isAvailable, end > start else { return nil }
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis),
                                         predicate: HKQuery.predicateForSamples(withStart: start, end: end))],
            sortDescriptors: [SortDescriptor(\.startDate)]
        )
        guard let samples = try? await descriptor.result(for: HKHealthStore()) else { return nil }
        let asleep = HKCategoryValueSleepAnalysis.allAsleepValues.map(\.rawValue)
        return samples.map { SleepHealthMath.Interval(start: $0.startDate, end: $0.endDate, isAsleep: asleep.contains($0.value)) }
        #else
        nil
        #endif
    }
}

extension SleepSettings {
    /// Включить «Здоровье»: спросить разрешение и сразу уточнить предложения.
    @MainActor
    public static func enableHealth() async -> Bool {
        guard await SleepHealthReader.requestAccess() else { return false }
        usesHealth = true
        await SleepCenter.shared.refineFromHealth()
        return true
    }

    public static var isHealthAvailable: Bool { SleepHealthReader.isAvailable }
}
