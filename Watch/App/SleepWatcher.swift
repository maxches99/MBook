import CoreMotion
import Foundation
import HealthKit
import MBookWatchLink
import Observation
import WatchKit

/// «Следить за сном» (ADR-096): пока на iPhone звучит книга, часы раз в минуту
/// шлют ему, двигалась ли рука и какой пульс. Решает iPhone. Сеанс осознанности
/// держит приложение живым при погасшем экране — до часа, дольше система не даёт;
/// кончился — iPhone решает по себе, как без часов. Ничего не сохраняется.
@MainActor
@Observable
final class SleepWatcher: NSObject {
    private(set) var isRunning = false
    /// Когда система закончит сеанс.
    private(set) var endsAt: Date?

    @ObservationIgnored private let send: @MainActor ([WatchSleepSample]) -> Void
    @ObservationIgnored private var session: WKExtendedRuntimeSession?
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private var meter = WristMotionMeter()
    @ObservationIgnored private var heartRates: [Double] = []
    @ObservationIgnored private var sampling: Task<Void, Never>?
    @ObservationIgnored private var heart: Task<Void, Never>?
    @ObservationIgnored private let health = HKHealthStore()

    init(send: @escaping @MainActor ([WatchSleepSample]) -> Void) {
        self.send = send
    }

    func toggle() { isRunning ? stop() : start() }

    func start() {
        guard !isRunning else { return }
        let session = WKExtendedRuntimeSession()
        session.delegate = self
        session.start()
        self.session = session
        isRunning = true
        endsAt = Date().addingTimeInterval(3600)
        startMotion()
        Task { await startHeartRate() }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        endsAt = nil
        sampling?.cancel()
        sampling = nil
        heart?.cancel()
        heart = nil
        motion.stopAccelerometerUpdates()
        meter = WristMotionMeter()
        heartRates = []
        if session?.state == .running { session?.invalidate() }
        session = nil
    }

    // MARK: - Рука

    /// Акселерометр 10 раз в секунду, минута — одна запись на iPhone.
    private func startMotion() {
        guard motion.isAccelerometerAvailable else { return }
        motion.accelerometerUpdateInterval = 0.1
        motion.startAccelerometerUpdates()
        sampling = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                if let data = self.motion.accelerometerData?.acceleration {
                    self.meter.add(x: data.x, y: data.y, z: data.z)
                }
                ticks += 1
                if ticks >= 600 {
                    ticks = 0
                    self.flushMinute()
                }
            }
        }
    }

    private func flushMinute() {
        guard let movement = meter.flush() else { return }
        let rate = heartRates.isEmpty ? nil : heartRates.reduce(0, +) / Double(heartRates.count)
        heartRates = []
        send([WatchSleepSample(at: Date(), movement: movement, heartRate: rate)])
    }

    // MARK: - Пульс

    /// Только чтение пульса, только с начала слежки. Не разрешили — без пульса, по руке.
    private func startHeartRate() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let type = HKQuantityType(.heartRate)
        try? await health.requestAuthorization(toShare: [], read: [type])
        guard isRunning else { return }
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: HKQuery.predicateForSamples(withStart: Date(), end: nil))],
            anchor: nil
        )
        let health = health
        heart = Task { [weak self] in
            let unit = HKUnit.count().unitDivided(by: .minute())
            do {
                for try await result in descriptor.results(for: health) {
                    let values = result.addedSamples.map { $0.quantity.doubleValue(for: unit) }
                    guard !Task.isCancelled else { return }
                    self?.heartRates.append(contentsOf: values)
                }
            } catch {}
        }
    }
}

extension SleepWatcher: WKExtendedRuntimeSessionDelegate {
    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        let end = extendedRuntimeSession.expirationDate
        Task { @MainActor in self.endsAt = end ?? self.endsAt }
    }

    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {}

    nonisolated func extendedRuntimeSession(_ extendedRuntimeSession: WKExtendedRuntimeSession,
                                            didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
                                            error: (any Error)?) {
        Task { @MainActor in self.stop() }
    }
}
